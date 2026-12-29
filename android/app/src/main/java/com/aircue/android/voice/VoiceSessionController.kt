package com.aircue.android.voice

import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicLong
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.SharedFlow
import kotlinx.coroutines.flow.asSharedFlow
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch

/**
 * Full-duplex voice session coordinator wiring together:
 * - [AudioCaptureEngine] (sole `AudioRecord` owner)
 * - [StreamingAsrClient] (reconnect backoff `[400, 900, 1800]ms`, max 3; silent rotation)
 * - [VoiceTranscriptProcessor] (synchronized `TranscriptCursor` + Partial barge-in)
 * - [EchoAwareTtsManager] (single TTS instance + `EchoGate` + barge-in duck/stop)
 *
 * `cancel()` **always bumps [generation] first** before cancelling coroutines or closing sockets,
 * preventing stale callbacks from contaminating a fresh session.
 */
class VoiceSessionController(
    private val captureEngine: AudioCaptureEngine,
    private val asrClientFactory: () -> StreamingAsrClient,
    val ttsManager: EchoAwareTtsManager,
    private val isBusyOrQueuedProvider: () -> Boolean,
    private val isDictationProtectedProvider: () -> Boolean = { false },
    private val onEmergencyStopSync: (stopPhrase: String, token: Long, onsetNanos: Long) -> Unit = { _, _, _ -> },
    private val clock: VoiceNanoClock,
    private val sanitizer: VoiceTextSanitizer = DefaultVoiceTextSanitizer,
    private val telemetry: VoiceTelemetrySink = NoOpVoiceTelemetrySink,
    private val config: VoiceConfig = VoiceConfig(),
    dispatcher: CoroutineDispatcher = Dispatchers.Default,
    private val usesSystemSpeechRecognizer: () -> Boolean = { false },
    private val onFatalStopRequested: ((reason: String) -> Unit)? = null,
    private val onRouteChanged: ((AudioRouteMode) -> Unit)? = null,
    private val onTtsBargeIn: (() -> Unit)? = null,
) {
    private val scope = CoroutineScope(SupervisorJob() + dispatcher)
    private val generation = AtomicLong(0L)
    private val clientGeneration = AtomicLong(0L)
    private val recording = AtomicBoolean(false)
    private val finishing = AtomicBoolean(false)
    private val hardMuted = AtomicBoolean(false)
    private val externalHardMuted = AtomicBoolean(false)
    private val sessionWithoutCapture = AtomicBoolean(false)
    private val sessionExternalRealtime = AtomicBoolean(false)
    private val asrConnected = AtomicBoolean(false)
    private val overflowReconnectTriggered = AtomicBoolean(false)
    private val droppedChunks = AtomicLong(0L)
    private val consecutiveDroppedChunks = AtomicLong(0L)
    private val cleanSendStreak = AtomicLong(0L)
    private val reconnectAttempts = AtomicLong(0L)
    private val didHear = AtomicBoolean(false)
    private val lastOnsetNanos = AtomicLong(0L)
    private val sessionStartedNanos = AtomicLong(0L)
    private val lastWordNanos = AtomicLong(0L)

    private val _events = MutableSharedFlow<VoiceEvent>(extraBufferCapacity = 64)
    val events: SharedFlow<VoiceEvent> = _events.asSharedFlow()

    val transcriptProcessor = VoiceTranscriptProcessor(
        cursor = TranscriptCursor(sanitizer),
        sanitizer = sanitizer,
        shouldHandlePartialStop = { _, _, _ ->
            (isBusyOrQueuedProvider() || ttsManager.isSpeaking) && !isDictationProtectedProvider()
        },
        onEmergencyStop = { stopPhrase, token, onsetNanos ->
            ttsManager.stopSpeaking(bargeIn = true)
            onEmergencyStopSync(stopPhrase, token, onsetNanos)
        },
        shouldHandleTtsOnlyStop = { _, _ ->
            ttsManager.isSpeaking && !isDictationProtectedProvider()
        },
        onTtsOnlyStop = { _, _ ->
            ttsManager.stopSpeaking(bargeIn = true)
            onTtsBargeIn?.invoke()
        },
    )

    private val lock = Any()
    private var activeClient: StreamingAsrClient? = null
    private var audioQueue: Channel<ByteArray>? = null
    private var pendingFinalTail: ByteArray? = null
    private var sendJob: Job? = null
    private var receiveJob: Job? = null
    private var rotateJob: Job? = null
    private var reconnectJob: Job? = null
    private var finishDeadlineJob: Job? = null
    private var finishCallback: (() -> Unit)? = null

    val isRecording: Boolean get() = recording.get()
    val isFinishing: Boolean get() = finishing.get()
    val currentGeneration: Long get() = generation.get()
    val droppedAudioChunks: Long get() = droppedChunks.get()

    /**
     * Starts full-duplex listening. Pass [useExternalRealtimeConsumer] = `true` when Mode 1/2
     * routes mic PCM16 straight to `RealtimeWebSocketClient.pushAudioChunk` instead of ASR.
     */
    fun start(useExternalRealtimeConsumer: Boolean = false) {
        startInternal(preserveReconnectAttempts = false, useExternalRealtimeConsumer = useExternalRealtimeConsumer)
    }

    /**
     * Applies an external privacy/hard-mute transition (e.g. lockscreen, password field, sensitive app).
     * When no [AudioCaptureEngine] drives the active session (system `SpeechRecognizer` mode),
     * `muted = true` immediately tears down the recognizer client and `muted = false` reconnects it
     * while [isRecording] remains true.
     */
    fun setExternalHardMuted(
        muted: Boolean,
        reason: SuppressionReason = SuppressionReason.HARD_MUTE_SENSITIVE_APP,
    ) {
        val wasMuted = externalHardMuted.getAndSet(muted)
        hardMuted.set(muted)
        val gen = generation.get()
        if (wasMuted != muted) {
            telemetry.recordEvent(
                "t1.audio_guard",
                if (muted) "external_hard_mute_${reason.name}" else "external_hard_unmute",
            )
        }
        if (muted) {
            val pendingReconnect = synchronized(lock) {
                val r = reconnectJob
                reconnectJob = null
                r
            }
            pendingReconnect?.cancel()
        }
        val isNoCaptureSession = synchronized(lock) {
            sessionWithoutCapture.get() ||
                usesSystemSpeechRecognizer() ||
                activeClient is AndroidSpeechRecognizerAdapter
        }
        if (!isNoCaptureSession) return
        if (muted) {
            disconnectAsrForHardMute(gen)
        } else if (recording.get() && !finishing.get() && !sessionExternalRealtime.get()) {
            val freshPair = synchronized(lock) {
                if (generation.get() != gen || !recording.get() || finishing.get() || hardMuted.get() || activeClient != null) {
                    null
                } else {
                    val cGen = clientGeneration.incrementAndGet()
                    val freshQueue = createAudioQueue(gen, cGen)
                    audioQueue = freshQueue
                    cGen to freshQueue
                }
            }
            if (freshPair != null) {
                connectAsr(gen, freshPair.first, freshPair.second)
            }
        }
    }

    private fun createAudioQueue(gen: Long, cGen: Long): Channel<ByteArray> =
        // Drop oldest buffered frames during slow TLS+WS handshakes instead of killing the session.
        Channel(
            capacity = config.maxBackpressureChunks,
            onBufferOverflow = kotlinx.coroutines.channels.BufferOverflow.DROP_OLDEST,
            onUndeliveredElement = { _ -> onAudioChunkDropped(gen, cGen) },
        )

    private fun onAudioChunkDropped(gen: Long, cGen: Long) {
        if (generation.get() != gen || clientGeneration.get() != cGen) return
        if (!recording.get() || finishing.get() || hardMuted.get()) return
        droppedChunks.incrementAndGet()
        cleanSendStreak.set(0L)
        if (!asrConnected.get()) {
            // Grace period during TLS+WS handshake: keep real-time tail fresh without alarming.
            return
        }
        val drops = consecutiveDroppedChunks.incrementAndGet()
        if (drops >= BACKPRESSURE_DROP_RECONNECT_THRESHOLD &&
            overflowReconnectTriggered.compareAndSet(false, true)
        ) {
            telemetry.recordEvent("t2.asr_partial", "audio_backpressure_drop_$drops")
            scope.launch {
                handleConnectionEnded(
                    gen = gen,
                    cGen = cGen,
                    error = java.io.IOException("音频发送队列连续丢帧（${drops} 帧），尝试重连。"),
                    statusCode = 0,
                )
            }
        }
    }

    private fun startInternal(preserveReconnectAttempts: Boolean, useExternalRealtimeConsumer: Boolean) {
        val priorAttempts = if (preserveReconnectAttempts) reconnectAttempts.get() else 0L
        cancelInternal(stopTts = false)
        reconnectAttempts.set(priorAttempts)
        val gen = generation.get()
        recording.set(true)
        finishing.set(false)
        val extMuted = externalHardMuted.get()
        hardMuted.set(extMuted)
        didHear.set(false)
        asrConnected.set(false)
        overflowReconnectTriggered.set(false)
        droppedChunks.set(0L)
        consecutiveDroppedChunks.set(0L)
        cleanSendStreak.set(0L)
        sessionExternalRealtime.set(useExternalRealtimeConsumer)
        sessionWithoutCapture.set(false)
        val now = clock.nowNanos()
        sessionStartedNanos.set(now)
        lastOnsetNanos.set(0L)
        lastWordNanos.set(now)

        var createdSystemRecognizer = false
        if (!useExternalRealtimeConsumer && !extMuted) {
            val cGen = clientGeneration.incrementAndGet()
            val queue = createAudioQueue(gen, cGen)
            synchronized(lock) { audioQueue = queue }
            createdSystemRecognizer = connectAsr(gen, cGen, queue)
            if (generation.get() != gen || !recording.get()) return
        } else {
            captureEngine.setAllowFullDuplexWithEchoFilter(useExternalRealtimeConsumer)
            synchronized(lock) { audioQueue = null }
        }

        if (usesSystemSpeechRecognizer() || createdSystemRecognizer) {
            sessionWithoutCapture.set(true)
            return
        }

        captureEngine.start(
            object : AudioCaptureEngine.Callbacks {
                override fun onAudioChunk(pcm16Chunk: ByteArray) {
                    if (generation.get() != gen || !recording.get()) return
                    val q = synchronized(lock) { audioQueue } ?: return
                    val sent = q.trySend(pcm16Chunk)
                    if (sent.isFailure && !q.isClosedForSend) {
                        handleFailure(gen, "网络跟不上语速，已停止，避免漏听指令。", code = -1, recoverable = false)
                    }
                }

                override fun onSpeechActivity(active: Boolean, onsetNanos: Long) {
                    if (generation.get() != gen) return
                    if (active) {
                        lastOnsetNanos.set(onsetNanos)
                    } else {
                        lastOnsetNanos.set(0L)
                    }
                    _events.tryEmit(VoiceEvent.SpeechActivity(active, onsetNanos))
                }

                override fun onSilencePrefetch(timestampNanos: Long) {
                    if (generation.get() != gen) return
                    _events.tryEmit(VoiceEvent.SilencePrefetch(timestampNanos))
                }

                override fun onHardMuteChanged(hardMutedNow: Boolean, reason: SuppressionReason) {
                    if (generation.get() != gen) return
                    hardMuted.set(hardMutedNow)
                    if (hardMutedNow) {
                        // Zero billed silence frames during lockscreen/password/HARD_BLOCK app!
                        disconnectAsrForHardMute(gen)
                    } else if (recording.get() && !useExternalRealtimeConsumer) {
                        val freshPair = synchronized(lock) {
                            if (generation.get() != gen || activeClient != null) {
                                null
                            } else {
                                val cGen = clientGeneration.incrementAndGet()
                                val freshQueue = createAudioQueue(gen, cGen)
                                audioQueue = freshQueue
                                cGen to freshQueue
                            }
                        }
                        if (freshPair != null) {
                            connectAsr(gen, freshPair.first, freshPair.second)
                        }
                    }
                }

                override fun onBackpressureOverflow() {
                    if (generation.get() != gen) return
                    handleFailure(gen, "音频发送队列已满，已停止采集。", code = -2, recoverable = false)
                }

                override fun onMicPreempted(event: VoiceEvent.MicPreempted) {
                    if (generation.get() != gen) return
                    _events.tryEmit(event)
                    if (event.exhausted) {
                        val safeMsg = sanitizer.redactSensitive(event.message)
                        telemetry.recordError("t2.asr_partial", -4, safeMsg)
                        cancelInternal(stopTts = false)
                        onFatalStopRequested?.invoke(safeMsg)
                    }
                }

                override fun onRouteChanged(mode: AudioRouteMode) {
                    if (generation.get() != gen) return
                    ttsManager.updateRouteMode(mode)
                    onRouteChanged?.invoke(mode)
                }

                override fun onCaptureError(message: String) {
                    if (generation.get() != gen) return
                    handleFailure(gen, message, code = -3, recoverable = false)
                }
            },
        )
    }

    private fun connectAsr(gen: Long, cGen: Long, queue: Channel<ByteArray>): Boolean {
        val client = try {
            asrClientFactory()
        } catch (t: Throwable) {
            handleFailure(gen, t.message ?: "语音连接配置无效。", code = 0, recoverable = false)
            return false
        }
        val isSystemRecognizer = client is AndroidSpeechRecognizerAdapter
        captureEngine.setAllowFullDuplexWithEchoFilter(client !is CustomHttpVadAsrClient)
        synchronized(lock) {
            if (generation.get() != gen || clientGeneration.get() != cGen) {
                client.close()
                return false
            }
            asrConnected.set(false)
            consecutiveDroppedChunks.set(0L)
            cleanSendStreak.set(0L)
            overflowReconnectTriggered.set(false)
            activeClient = client
            sendJob = scope.launch {
                try {
                    client.connect()
                    if (generation.get() != gen || clientGeneration.get() != cGen) {
                        client.close()
                        return@launch
                    }
                    asrConnected.set(true)
                    consecutiveDroppedChunks.set(0L)
                    cleanSendStreak.set(0L)
                    startReceiver(gen, cGen, client)
                    startSilentRotator(gen, cGen, client.silentRotateMs)
                    for (chunk in queue) {
                        if (generation.get() != gen || clientGeneration.get() != cGen) break
                        val dropMark = droppedChunks.get()
                        client.pushAudio(chunk, last = false)
                        if (droppedChunks.get() == dropMark) {
                            if (cleanSendStreak.incrementAndGet() >= BACKPRESSURE_CLEAR_STREAK) {
                                consecutiveDroppedChunks.set(0L)
                                cleanSendStreak.set(0L)
                            }
                        } else {
                            cleanSendStreak.set(0L)
                        }
                    }
                    if (generation.get() == gen && clientGeneration.get() == cGen && finishing.get()) {
                        val tail = synchronized(lock) {
                            val t = pendingFinalTail
                            pendingFinalTail = null
                            t
                        } ?: ByteArray(0)
                        client.pushAudio(tail, last = true)
                    }
                } catch (ce: CancellationException) {
                    throw ce
                } catch (t: Throwable) {
                    handleConnectionEnded(gen, cGen, t, client.statusCode)
                }
            }
        }
        return isSystemRecognizer
    }

    private fun startReceiver(gen: Long, cGen: Long, client: StreamingAsrClient) {
        val job = scope.launch {
            var sawTerminal = false
            try {
                client.events.collect { packet ->
                    if (generation.get() != gen || clientGeneration.get() != cGen) return@collect
                    consumePacket(gen, packet)
                    if (packet.last) {
                        sawTerminal = true
                        if (finishing.get()) {
                            completeUtterance(gen)
                        } else if (!hardMuted.get()) {
                            renew(gen)
                        }
                    }
                }
                if (!sawTerminal && generation.get() == gen && clientGeneration.get() == cGen && !hardMuted.get()) {
                    if (finishing.get()) {
                        completeUtterance(gen)
                    } else if (recording.get()) {
                        handleConnectionEnded(gen, cGen, java.io.IOException("语音连接已关闭。"), client.statusCode)
                    }
                }
            } catch (ce: CancellationException) {
                throw ce
            } catch (t: Throwable) {
                handleConnectionEnded(gen, cGen, t, client.statusCode)
            }
        }
        synchronized(lock) { receiveJob = job }
    }

    private fun startSilentRotator(gen: Long, cGen: Long, rotateAfterMs: Long) {
        if (rotateAfterMs <= 0L) return
        val job = scope.launch {
            delay(rotateAfterMs)
            while (isActive && generation.get() == gen && clientGeneration.get() == cGen && recording.get() && !finishing.get()) {
                val now = clock.nowNanos()
                val silentMs = (now - captureEngine.lastVoiceEnergyNanos) / 1_000_000L
                val noWordMs = (now - lastWordNanos.get()) / 1_000_000L
                if (silentMs > 1_800L && noWordMs > 1_400L) {
                    renew(gen)
                    return@launch
                }
                delay(1_000L)
            }
        }
        synchronized(lock) { rotateJob = job }
    }

    private fun consumePacket(gen: Long, packet: SpeechPacket) {
        if (generation.get() != gen) return
        val now = clock.nowNanos()
        packet.speechActivity?.let { active ->
            if (active) {
                lastOnsetNanos.set(now)
            } else {
                lastOnsetNanos.set(0L)
            }
            _events.tryEmit(VoiceEvent.SpeechActivity(active, now))
        }
        if (packet.text.isEmpty() && packet.parts.isEmpty()) return
        val onsetForTelemetry = lastOnsetNanos.get()
        if (didHear.compareAndSet(false, true)) {
            reconnectAttempts.set(0L)
            if (onsetForTelemetry > 0L && now >= onsetForTelemetry) {
                telemetry.recordDurationNanos("t2.asr_partial", now - onsetForTelemetry)
            }
        }
        lastWordNanos.set(now)

        val onset = onsetForTelemetry.takeIf { it > 0L } ?: now
        val result = transcriptProcessor.process(
            packet = packet,
            settled = packet.settled,
            onsetNanos = onset,
            timestampNanos = now,
        )
        result.partialStop?.let { stopEvent ->
            _events.tryEmit(stopEvent)
        }
        val dictationProtected = isDictationProtectedProvider()
        for (clause in result.clauses) {
            if (generation.get() != gen) return
            if (clause.text.isBlank()) continue
            val stripped = if (dictationProtected) clause.text else ttsManager.stripLeadingSelfEcho(clause.text)
            if (stripped.isBlank()) continue
            if (SpeechBargeIn.isTtsOnlyStop(stripped, partial = false, dictationProtected = dictationProtected) &&
                ttsManager.isSpeaking
            ) {
                ttsManager.stopSpeaking(bargeIn = true)
                onTtsBargeIn?.invoke()
                continue
            }
            if (SpeechBargeIn.isStop(stripped, partial = false, dictationProtected = dictationProtected) &&
                (isBusyOrQueuedProvider() || ttsManager.isSpeaking)
            ) {
                ttsManager.stopSpeaking(bargeIn = true)
                onEmergencyStopSync(stripped, 0L, onset)
                continue
            }
            if (!dictationProtected && ttsManager.isLikelySelfEcho(stripped)) continue
            if (!dictationProtected && stripped != clause.text && UnicodeCodePointUtils.normalized(stripped).length < 2) continue
            _events.tryEmit(
                VoiceEvent.FinalClause(
                    text = stripped,
                    continuation = clause.continuation,
                    onsetNanos = onset,
                    endNanos = now,
                ),
            )
        }
        result.livePartial?.let { lp ->
            val stripped = if (dictationProtected) lp.tail else ttsManager.stripLeadingSelfEcho(lp.tail)
            if (stripped.isBlank()) return@let
            if (SpeechBargeIn.isTtsOnlyStop(stripped, partial = true, dictationProtected = dictationProtected) &&
                ttsManager.isSpeaking
            ) {
                ttsManager.stopSpeaking(bargeIn = true)
                onTtsBargeIn?.invoke()
                return@let
            }
            if (!dictationProtected && ttsManager.isLikelySelfEcho(stripped)) return@let
            if (!dictationProtected && stripped != lp.tail && UnicodeCodePointUtils.normalized(stripped).length < 2) return@let
            _events.tryEmit(if (stripped == lp.tail) lp else lp.copy(tail = stripped))
        }
    }

    private fun disconnectAsrForHardMute(gen: Long) {
        val oldClient: StreamingAsrClient?
        val oldSend: Job?
        val oldRecv: Job?
        val oldRotate: Job?
        val oldReconnect: Job?
        val oldQueue: Channel<ByteArray>?
        synchronized(lock) {
            if (generation.get() != gen) return
            // Bump clientGeneration so stale callbacks from this retired socket can never tear down a fresh reconnect.
            clientGeneration.incrementAndGet()
            asrConnected.set(false)
            consecutiveDroppedChunks.set(0L)
            cleanSendStreak.set(0L)
            overflowReconnectTriggered.set(false)
            oldClient = activeClient; activeClient = null
            oldSend = sendJob; sendJob = null
            oldRecv = receiveJob; receiveJob = null
            oldRotate = rotateJob; rotateJob = null
            oldReconnect = reconnectJob; reconnectJob = null
            oldQueue = audioQueue; audioQueue = null
            pendingFinalTail = null
        }
        oldReconnect?.cancel()
        oldQueue?.close()
        oldSend?.cancel()
        oldRecv?.cancel()
        oldRotate?.cancel()
        oldClient?.close()
        transcriptProcessor.reset()
    }

    private fun handleConnectionEnded(gen: Long, cGen: Long, error: Throwable, statusCode: Int) {
        if (generation.get() != gen || clientGeneration.get() != cGen) return
        if (hardMuted.get()) return
        if (finishing.get()) {
            completeUtterance(gen)
            return
        }
        val aliveSec = (clock.nowNanos() - sessionStartedNanos.get()) / 1_000_000_000L
        if (aliveSec > 10L) reconnectAttempts.set(0L)

        val isProtocolOrAuthError = error is AsrProtocolException ||
            statusCode in 400..499 ||
            error is javax.net.ssl.SSLException
        val attempts = reconnectAttempts.get().toInt()
        if (!isProtocolOrAuthError && attempts < config.maxReconnectAttempts) {
            val nextAttempt = attempts + 1
            val delayMs = config.reconnectBackoffMs.getOrElse(attempts) { config.reconnectBackoffMs.lastOrNull() ?: 900L }
            telemetry.recordEvent("t2.asr_partial", "reconnect_attempt_$nextAttempt")
            cancelInternal(stopTts = false)
            reconnectAttempts.set(nextAttempt.toLong())
            val pendingGen = generation.get()
            synchronized(lock) {
                reconnectJob = scope.launch {
                    delay(delayMs)
                    if (generation.get() == pendingGen) {
                        startInternal(preserveReconnectAttempts = true, useExternalRealtimeConsumer = false)
                    }
                }
            }
            return
        }
        val safeMsg = UnicodeCodePointUtils.takeCodePoints(
            sanitizer.redactSensitive(error.message ?: "语音连接中断（$statusCode）。"),
            200,
        )
        handleFailure(gen, safeMsg, statusCode, recoverable = false)
    }

    private fun handleFailure(gen: Long, message: String, code: Int, recoverable: Boolean) {
        if (generation.get() != gen) return
        val safeMsg = sanitizer.redactSensitive(message)
        telemetry.recordError("t2.asr_partial", code, safeMsg)
        cancelInternal(stopTts = false)
        _events.tryEmit(VoiceEvent.ConnectionError(recoverable = recoverable, code = code, message = safeMsg))
        if (!recoverable) {
            onFatalStopRequested?.invoke(safeMsg)
        }
    }

    private fun renew(gen: Long) {
        if (!recording.get() || generation.get() != gen) return
        startInternal(preserveReconnectAttempts = false, useExternalRealtimeConsumer = false)
    }

    /**
     * Graceful push-to-talk release: stops capture, flushes final PCM chunk, and drains any
     * pending transcript within [VoiceConfig.finishTimeoutMs] (default 2s).
     */
    fun finishUtterance(onComplete: () -> Unit) {
        if (!finishing.compareAndSet(false, true)) return
        if (!recording.get()) {
            finishing.set(false)
            onComplete()
            return
        }
        val gen = generation.get()
        val tail = captureEngine.stopAndFlushTail()
        val oldRotate: Job?
        val q: Channel<ByteArray>?
        synchronized(lock) {
            finishCallback = onComplete
            oldRotate = rotateJob
            rotateJob = null
            pendingFinalTail = tail
            q = audioQueue
        }
        oldRotate?.cancel()
        recording.set(false)
        q?.close()
        val deadline = scope.launch {
            delay(config.finishTimeoutMs)
            completeUtterance(gen)
        }
        synchronized(lock) { finishDeadlineJob = deadline }
    }

    private fun completeUtterance(gen: Long) {
        if (generation.get() != gen) return
        val cb = synchronized(lock) {
            val c = finishCallback ?: return
            finishCallback = null
            c
        }
        val tail = transcriptProcessor.finishPending()
        if (!tail.isNullOrBlank()) {
            val dictationProtected = isDictationProtectedProvider()
            val stripped = if (dictationProtected) tail else ttsManager.stripLeadingSelfEcho(tail)
            if (stripped.isNotBlank()) {
                if (SpeechBargeIn.isTtsOnlyStop(stripped, partial = false, dictationProtected = dictationProtected) &&
                    ttsManager.isSpeaking
                ) {
                    ttsManager.stopSpeaking(bargeIn = true)
                    onTtsBargeIn?.invoke()
                } else if (SpeechBargeIn.isStop(stripped, partial = false, dictationProtected = dictationProtected) &&
                    (isBusyOrQueuedProvider() || ttsManager.isSpeaking)
                ) {
                    val now = clock.nowNanos()
                    val onset = lastOnsetNanos.get().takeIf { it > 0L } ?: now
                    ttsManager.stopSpeaking(bargeIn = true)
                    onEmergencyStopSync(stripped, 0L, onset)
                } else if ((dictationProtected || !ttsManager.isLikelySelfEcho(stripped)) &&
                    (dictationProtected || stripped == tail || UnicodeCodePointUtils.normalized(stripped).length >= 2)
                ) {
                    val now = clock.nowNanos()
                    val onset = lastOnsetNanos.get().takeIf { it > 0L } ?: now
                    _events.tryEmit(VoiceEvent.FinalClause(stripped, continuation = false, onsetNanos = onset, endNanos = now))
                }
            }
        }
        if (generation.get() != gen) return
        cancelInternal(stopTts = false)
        cb()
    }

    fun cancel() {
        cancelInternal(stopTts = true)
    }

    fun shutdown() {
        cancelInternal(stopTts = true)
        ttsManager.shutdown()
        scope.cancel()
    }

    private fun cancelInternal(stopTts: Boolean) {
        // CRITICAL: bump generation FIRST so no stale coroutine/callback can write into a new session.
        generation.incrementAndGet()
        clientGeneration.incrementAndGet()
        recording.set(false)
        finishing.set(false)
        hardMuted.set(false)
        sessionWithoutCapture.set(false)
        sessionExternalRealtime.set(false)
        asrConnected.set(false)
        overflowReconnectTriggered.set(false)
        consecutiveDroppedChunks.set(0L)
        cleanSendStreak.set(0L)
        reconnectAttempts.set(0L)
        lastOnsetNanos.set(0L)

        val oldClient: StreamingAsrClient?
        val oldSend: Job?
        val oldRecv: Job?
        val oldRotate: Job?
        val oldReconnect: Job?
        val oldFinish: Job?
        val oldQueue: Channel<ByteArray>?
        synchronized(lock) {
            oldClient = activeClient; activeClient = null
            oldSend = sendJob; sendJob = null
            oldRecv = receiveJob; receiveJob = null
            oldRotate = rotateJob; rotateJob = null
            oldReconnect = reconnectJob; reconnectJob = null
            oldFinish = finishDeadlineJob; finishDeadlineJob = null
            oldQueue = audioQueue; audioQueue = null
            pendingFinalTail = null
            finishCallback = null
        }
        oldReconnect?.cancel()
        oldFinish?.cancel()
        oldRotate?.cancel()
        oldQueue?.close()
        oldSend?.cancel()
        oldRecv?.cancel()
        captureEngine.stop()
        oldClient?.close()
        transcriptProcessor.reset()
        if (stopTts) {
            ttsManager.stopSpeaking(bargeIn = true)
        }
        ttsManager.echoGate.reset()
    }

    companion object {
        const val BACKPRESSURE_DROP_RECONNECT_THRESHOLD = 15L
        const val BACKPRESSURE_CLEAR_STREAK = 10L
    }
}
