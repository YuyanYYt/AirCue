package com.aircue.android.voice

import android.annotation.SuppressLint
import android.content.Context
import android.media.AudioDeviceCallback
import android.media.AudioDeviceInfo
import android.media.AudioFormat
import android.media.AudioManager
import android.media.AudioRecord
import android.media.MediaRecorder
import android.media.audiofx.AcousticEchoCanceler
import android.media.audiofx.AutomaticGainControl
import android.media.audiofx.NoiseSuppressor
import android.os.Build
import android.os.Handler
import android.os.Looper
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicLong
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch

/**
 * Pure-JVM abstraction over Android `AudioRecord` + optional audio effects.
 */
interface AudioFrameSource {
    val activeRouteMode: AudioRouteMode
    val attachedEffectsSummary: String
    fun start(): AudioRouteMode
    fun read(buffer: ByteArray, offset: Int, maxLength: Int): Int
    fun downgradeHardwareAecToP2()
    fun setRouteChangeListener(listener: ((AudioRouteMode) -> Unit)?) {}
    fun stop()
    fun release()
}

/**
 * Android `AudioRecord` source defaulting to `VOICE_RECOGNITION` + `MODE_NORMAL` with
 * P0–P4 route resolution and unconditional `clearCommunicationDevice()` / `MODE_NORMAL` cleanup.
 */
class AndroidAudioRecordSource(
    context: Context,
    private val config: VoiceConfig = VoiceConfig(),
    private val hardwareAecWhitelistEnabled: Boolean = config.enableHardwareAecExperimental,
    private val preferPureTextSilentFeedback: Boolean = false,
    private val onRouteChanged: ((AudioRouteMode) -> Unit)? = null,
) : AudioFrameSource {
    private val audioManager = context.applicationContext.getSystemService(Context.AUDIO_SERVICE) as AudioManager
    private val mainHandler = Handler(Looper.getMainLooper())
    private val stateLock = Any()
    private var recorder: AudioRecord? = null
    private var aec: AcousticEchoCanceler? = null
    private var ns: NoiseSuppressor? = null
    private var agc: AutomaticGainControl? = null
    private var changedAudioMode = false
    private var changedCommunicationDevice = false
    private var deviceCallbackRegistered = false
    @Volatile private var routeChangeListener: ((AudioRouteMode) -> Unit)? = onRouteChanged
    @Volatile private var currentMode: AudioRouteMode = AudioRouteMode.P2_SPEAKER_ECHO_GATE
    @Volatile private var effectsLabel: String = "none"

    private val audioDeviceCallback = object : AudioDeviceCallback() {
        override fun onAudioDevicesAdded(addedDevices: Array<out AudioDeviceInfo>?) = refreshRouteLocked()
        override fun onAudioDevicesRemoved(removedDevices: Array<out AudioDeviceInfo>?) = refreshRouteLocked()
    }

    override val activeRouteMode: AudioRouteMode get() = currentMode
    override val attachedEffectsSummary: String get() = effectsLabel

    override fun setRouteChangeListener(listener: ((AudioRouteMode) -> Unit)?) {
        routeChangeListener = listener ?: onRouteChanged
    }

    private fun refreshRouteLocked() {
        val next = resolveRouteMode()
        val changed = synchronized(stateLock) {
            if (!deviceCallbackRegistered || next == currentMode) {
                false
            } else {
                currentMode = next
                true
            }
        }
        if (changed) {
            routeChangeListener?.invoke(next)
        }
    }

    fun resolveRouteMode(): AudioRouteMode {
        if (preferPureTextSilentFeedback) return AudioRouteMode.P0_DIRECT_PASSTHROUGH
        val outputs = runCatching { audioManager.getDevices(AudioManager.GET_DEVICES_OUTPUTS) }.getOrDefault(emptyArray())
        val hasDirectHeadset = outputs.any { d ->
            d.type == AudioDeviceInfo.TYPE_WIRED_HEADSET ||
                d.type == AudioDeviceInfo.TYPE_WIRED_HEADPHONES ||
                d.type == AudioDeviceInfo.TYPE_USB_HEADSET ||
                d.type == AudioDeviceInfo.TYPE_HEARING_AID ||
                d.type == AudioDeviceInfo.TYPE_BLUETOOTH_SCO ||
                (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S && d.type == AudioDeviceInfo.TYPE_BLE_HEADSET)
        }
        if (hasDirectHeadset) return AudioRouteMode.P0_DIRECT_PASSTHROUGH
        val hasA2dp = outputs.any { it.type == AudioDeviceInfo.TYPE_BLUETOOTH_A2DP }
        if (hasA2dp) return AudioRouteMode.P1_A2DP_BUILTIN_MIC_GATE
        if (hardwareAecWhitelistEnabled && runCatching { AcousticEchoCanceler.isAvailable() }.getOrDefault(false)) {
            return AudioRouteMode.P4_HARDWARE_AEC_EXPERIMENTAL
        }
        return AudioRouteMode.P2_SPEAKER_ECHO_GATE
    }

    @SuppressLint("MissingPermission")
    override fun start(): AudioRouteMode = synchronized(stateLock) {
        releaseLocked()
        val desiredMode = resolveRouteMode()
        currentMode = desiredMode
        val useVoiceComm = desiredMode == AudioRouteMode.P4_HARDWARE_AEC_EXPERIMENTAL
        val audioSource = if (useVoiceComm) {
            MediaRecorder.AudioSource.VOICE_COMMUNICATION
        } else {
            MediaRecorder.AudioSource.VOICE_RECOGNITION
        }

        try {
            if (useVoiceComm) {
                runCatching {
                    audioManager.mode = AudioManager.MODE_IN_COMMUNICATION
                    changedAudioMode = true
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                        val speaker = audioManager.availableCommunicationDevices
                            .firstOrNull { it.type == AudioDeviceInfo.TYPE_BUILTIN_SPEAKER }
                        if (speaker != null && audioManager.setCommunicationDevice(speaker)) {
                            changedCommunicationDevice = true
                        }
                    }
                }
            }

            val minBuf = AudioRecord.getMinBufferSize(
                config.sampleRateHz,
                AudioFormat.CHANNEL_IN_MONO,
                AudioFormat.ENCODING_PCM_16BIT,
            )
            val bufferBytes = maxOf(
                if (minBuf > 0) minBuf * 2 else config.minAudioRecordBufferBytes,
                config.minAudioRecordBufferBytes,
            )
            val ar = AudioRecord(
                audioSource,
                config.sampleRateHz,
                AudioFormat.CHANNEL_IN_MONO,
                AudioFormat.ENCODING_PCM_16BIT,
                bufferBytes,
            )
            if (ar.state != AudioRecord.STATE_INITIALIZED) {
                runCatching { ar.release() }
                throw IllegalStateException("AudioRecord 初始化失败（请检查麦克风权限）。")
            }
            recorder = ar

            if (useVoiceComm) {
                attachEffectsSafely(ar.audioSessionId)
            } else {
                attachSessionAecSafely(ar.audioSessionId)
            }
            ar.startRecording()
            if (ar.recordingState != AudioRecord.RECORDSTATE_RECORDING) {
                throw IllegalStateException("AudioRecord 启动录音失败。")
            }
            if (!deviceCallbackRegistered) {
                runCatching {
                    audioManager.registerAudioDeviceCallback(audioDeviceCallback, mainHandler)
                    deviceCallbackRegistered = true
                }
            }
            currentMode
        } catch (t: Throwable) {
            releaseLocked()
            throw t
        }
    }

    private fun attachSessionAecSafely(sessionId: Int) {
        var attached = false
        runCatching {
            if (AcousticEchoCanceler.isAvailable()) {
                aec = AcousticEchoCanceler.create(sessionId)?.also {
                    it.enabled = true
                    attached = it.enabled
                }
            }
        }
        effectsLabel = if (attached) "AEC(session)" else "none"
    }

    private fun attachEffectsSafely(sessionId: Int) {
        val attached = mutableListOf<String>()
        runCatching {
            if (AcousticEchoCanceler.isAvailable()) {
                aec = AcousticEchoCanceler.create(sessionId)?.also {
                    it.enabled = true
                    if (it.enabled) attached.add("AEC")
                }
            }
        }
        runCatching {
            if (NoiseSuppressor.isAvailable()) {
                ns = NoiseSuppressor.create(sessionId)?.also {
                    it.enabled = true
                    if (it.enabled) attached.add("NS")
                }
            }
        }
        runCatching {
            if (AutomaticGainControl.isAvailable()) {
                agc = AutomaticGainControl.create(sessionId)?.also {
                    it.enabled = true
                    if (it.enabled) attached.add("AGC")
                }
            }
        }
        effectsLabel = if (attached.isEmpty()) "none(fallback)" else attached.joinToString("+")
    }

    override fun downgradeHardwareAecToP2() {
        synchronized(stateLock) {
            releaseEffects()
            restoreAudioMode()
            currentMode = AudioRouteMode.P2_SPEAKER_ECHO_GATE
            effectsLabel = "downgraded_p2"
        }
    }

    override fun read(buffer: ByteArray, offset: Int, maxLength: Int): Int {
        val ar = synchronized(stateLock) { recorder } ?: return -1
        return ar.read(buffer, offset, maxLength)
    }

    override fun stop() {
        synchronized(stateLock) {
            unregisterDeviceCallbackLocked()
            runCatching { recorder?.stop() }
            restoreAudioMode()
        }
    }

    override fun release() {
        synchronized(stateLock) {
            releaseLocked()
        }
    }

    private fun releaseLocked() {
        unregisterDeviceCallbackLocked()
        releaseEffects()
        runCatching { recorder?.stop() }
        runCatching { recorder?.release() }
        recorder = null
        restoreAudioMode()
    }

    private fun unregisterDeviceCallbackLocked() {
        if (deviceCallbackRegistered) {
            deviceCallbackRegistered = false
            runCatching { audioManager.unregisterAudioDeviceCallback(audioDeviceCallback) }
        }
    }

    private fun releaseEffects() {
        runCatching { aec?.release() }; aec = null
        runCatching { ns?.release() }; ns = null
        runCatching { agc?.release() }; agc = null
    }

    private fun restoreAudioMode() {
        if (changedCommunicationDevice && Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            runCatching { audioManager.clearCommunicationDevice() }
        }
        changedCommunicationDevice = false
        if (changedAudioMode) {
            runCatching { audioManager.mode = AudioManager.MODE_NORMAL }
        }
        changedAudioMode = false
    }
}

/**
 * Sole owner of microphone capture (`AudioRecord`) across ALL modes (ASR + Mode 1/2 Realtime WS).
 *
 * Guarantees RFC-v2 §4.3 invariants:
 * - Zero UI calls & zero blocking disk IO on the capture thread.
 * - `32ms` capture frames -> `LocalAcousticVAD` (first-candidate monotonic onset) -> `384ms`
 *   zero-allocation pre-roll flush on onset -> `32→40ms` rechunker -> bounded `64×40ms` queue.
 * - `HARD_MUTE`: clears pre-roll, resets VAD/rechunker, closes stuck `speechActivity`, stops sending
 *   and signals disconnect (ZERO billed silence frames).
 * - `SOFT_MUTE_KEEPALIVE`: injects all-zero silence chunks so WS stays warm during brief suppression.
 * - `120` consecutive unsuppressed all-zero frames trigger bounded backoff reopen + `MicPreempted`.
 */
class AudioCaptureEngine(
    private val sourceFactory: () -> AudioFrameSource,
    private val echoGate: EchoGate,
    private val suppressionSource: SuppressionSource = SuppressionSource { SuppressionReason.NONE },
    private val clock: VoiceNanoClock,
    private val config: VoiceConfig = VoiceConfig(),
    private val vad: LocalAcousticVAD = LocalAcousticVAD(
        LocalAcousticVAD.Config(onsetConsecutiveFrames = 3),
    ),
    private val echoLeakMonitor: EchoLeakMonitor = EchoLeakMonitor(),
    private val telemetry: VoiceTelemetrySink = NoOpVoiceTelemetrySink,
    private val gateStreamByVad: Boolean = false,
    private val captureDispatcher: CoroutineDispatcher = Dispatchers.IO,
    private val allowFullDuplexWithEchoFilter: Boolean = false,
) {
    interface Callbacks {
        fun onAudioChunk(pcm16Chunk: ByteArray)
        fun onSpeechActivity(active: Boolean, onsetNanos: Long)
        fun onSilencePrefetch(timestampNanos: Long)
        fun onHardMuteChanged(hardMuted: Boolean, reason: SuppressionReason)
        fun onBackpressureOverflow()
        fun onMicPreempted(event: VoiceEvent.MicPreempted)
        fun onRouteChanged(mode: AudioRouteMode)
        fun onCaptureError(message: String)
        fun onAudioLevel(level: Double) {}
    }

    private val preRoll = PreRollRingBuffer(config.preRollBytes)
    private val rechunker = PcmRechunker(config.wsChunkBytes)
    private val chunkStateLock = Any()
    private val hijackDetector = ZeroFrameHijackDetector(
        zeroFrameThreshold = config.zeroFrameHijackThreshold,
        backoffMs = config.zeroFrameReopenBackoffMs,
        maxReopens = config.maxZeroFrameReopens,
    )
    private val running = AtomicBoolean(false)
    private val generation = AtomicLong(0L)
    private val scopeLock = Any()
    private var scope: CoroutineScope? = null
    private var captureJob: Job? = null
    private var previousCaptureJob: Job? = null
    @Volatile private var activeSource: AudioFrameSource? = null
    @Volatile private var speechOpen = false
    @Volatile private var lastHardMute = false
    @Volatile private var lastAudioNanos = 0L
    @Volatile private var externalConsumer: ((ByteArray) -> Unit)? = null
    @Volatile private var fullDuplexEchoFilterActive: Boolean = allowFullDuplexWithEchoFilter

    val isRunning: Boolean get() = running.get()
    val lastVoiceEnergyNanos: Long get() = lastAudioNanos
    val isSpeechOpen: Boolean get() = speechOpen
    val currentRouteMode: AudioRouteMode get() = activeSource?.activeRouteMode ?: AudioRouteMode.P2_SPEAKER_ECHO_GATE

    /**
     * Enables full-duplex capture during TTS playback when streaming ASR pairs with text-level
     * self-echo filtering (keeps HARD_MUTE_* and SOFT_MUTE_TYPING strictly enforced).
     */
    fun setAllowFullDuplexWithEchoFilter(enabled: Boolean) {
        fullDuplexEchoFilterActive = enabled
    }

    /**
     * Routes the sole microphone PCM16 stream to an external consumer (e.g. Mode 1/2
     * `RealtimeWebSocketClient.pushAudioChunk`) so two `AudioRecord` instances are never opened.
     */
    fun setExternalAudioConsumer(consumer: ((ByteArray) -> Unit)?) {
        externalConsumer = consumer
    }

    fun start(callbacks: Callbacks) {
        if (!running.compareAndSet(false, true)) return
        val gen = generation.incrementAndGet()
        preRoll.clear()
        synchronized(chunkStateLock) { rechunker.reset() }
        vad.reset()
        hijackDetector.reset()
        echoLeakMonitor.reset()
        speechOpen = false
        lastHardMute = false
        lastAudioNanos = clock.nowNanos()

        val newScope = CoroutineScope(SupervisorJob() + captureDispatcher)
        synchronized(scopeLock) {
            val priorJob = previousCaptureJob
            scope = newScope
            val job = newScope.launch {
                // Guarantee previous AudioRecord has fully stopped & released before opening a new one.
                if (priorJob != null && priorJob.isActive) {
                    runCatching { priorJob.join() }
                }
                if (running.get() && generation.get() == gen) {
                    runCaptureLoop(gen, callbacks)
                }
            }
            captureJob = job
            previousCaptureJob = job
        }
    }

    private suspend fun runCaptureLoop(gen: Long, callbacks: Callbacks) {
        val frameBuf = ByteArray(config.captureFrameBytes)
        val silenceFrame = ByteArray(config.captureFrameBytes)
        val floatScratch = FloatArray(config.captureFrameSamples)
        var source: AudioFrameSource? = null
        try {
            // Respect initial HARD_MUTE without ever lighting up the Android mic privacy indicator.
            val initReason = suppressionSource.evaluate(false)
            if (initReason.isHardMute) {
                handleHardMute(clock.nowNanos(), initReason, callbacks)
                waitUntilHardMuteClears(gen)
                if (!running.get() || generation.get() != gen) return
                lastHardMute = false
                callbacks.onHardMuteChanged(false, SuppressionReason.NONE)
            }

            source = sourceFactory().also { src ->
                src.setRouteChangeListener { nextMode ->
                    if (running.get() && generation.get() == gen && activeSource === src) {
                        callbacks.onRouteChanged(nextMode)
                    }
                }
            }
            activeSource = source
            val routeMode = source.start()
            callbacks.onRouteChanged(routeMode)
            var currentRoute = routeMode

            while (running.get() && generation.get() == gen && kotlin.coroutines.coroutineContext.isActive) {
                val frameStart = clock.nowNanos()
                val preReadReason = suppressionSource.evaluate(speechOpen)
                if (preReadReason.isHardMute) {
                    // Release hardware AudioRecord immediately so Android 12+ green mic indicator turns OFF.
                    handleHardMute(frameStart, preReadReason, callbacks)
                    runCatching { source?.stop() }
                    runCatching { source?.release() }
                    activeSource = null
                    source = null
                    waitUntilHardMuteClears(gen)
                    if (!running.get() || generation.get() != gen) break
                    lastHardMute = false
                    callbacks.onHardMuteChanged(false, SuppressionReason.NONE)
                    source = sourceFactory().also { src ->
                        src.setRouteChangeListener { nextMode ->
                            if (running.get() && generation.get() == gen && activeSource === src) {
                                callbacks.onRouteChanged(nextMode)
                            }
                        }
                    }
                    activeSource = source
                    currentRoute = source.start()
                    callbacks.onRouteChanged(currentRoute)
                    continue
                }

                val active = source ?: break
                val readBytes = active.read(frameBuf, 0, frameBuf.size)
                if (!running.get() || generation.get() != gen) break
                if (readBytes < 0) {
                    throw IllegalStateException("音频采集读取失败（错误码 $readBytes）。")
                }
                if (readBytes == 0) {
                    // Avoid 100% CPU busy-loop when HAL or fake source temporarily returns 0 bytes.
                    delay(5L)
                    continue
                }
                val nowNanos = clock.nowNanos()
                val reason = suppressionSource.evaluate(speechOpen)
                val echoSuppressed = echoGate.shouldSuppressMicInput()

                if (reason.isHardMute) {
                    handleHardMute(nowNanos, reason, callbacks)
                    runCatching { source?.stop() }
                    runCatching { source?.release() }
                    activeSource = null
                    source = null
                    waitUntilHardMuteClears(gen)
                    if (!running.get() || generation.get() != gen) break
                    lastHardMute = false
                    callbacks.onHardMuteChanged(false, SuppressionReason.NONE)
                    source = sourceFactory().also { src ->
                        src.setRouteChangeListener { nextMode ->
                            if (running.get() && generation.get() == gen && activeSource === src) {
                                callbacks.onRouteChanged(nextMode)
                            }
                        }
                    }
                    activeSource = source
                    currentRoute = source.start()
                    callbacks.onRouteChanged(currentRoute)
                    continue
                }
                if (lastHardMute) {
                    lastHardMute = false
                    callbacks.onHardMuteChanged(false, SuppressionReason.NONE)
                }

                val echoFilterActive = fullDuplexEchoFilterActive
                val effectiveEchoSuppressed = !echoFilterActive && echoSuppressed
                val effectiveSoftMute = reason.isSoftMute &&
                    !(echoFilterActive && reason == SuppressionReason.SOFT_MUTE_ECHO_GATE)
                if (effectiveEchoSuppressed || effectiveSoftMute) {
                    vad.reset()
                    hijackDetector.onFrame(isAllZero = false, suppressed = true, nowNanos = nowNanos)
                    if (speechOpen) {
                        speechOpen = false
                        callbacks.onSpeechActivity(false, nowNanos)
                    }
                    // Brief soft-mute keeps streaming WS warm with all-zero frames.
                    val outLen = minOf(readBytes and 1.inv(), silenceFrame.size)
                    if (outLen > 0) {
                        emitRechunked(gen, silenceFrame, outLen, callbacks)
                    }
                    callbacks.onAudioLevel(0.0)
                    continue
                }

                // Detect P4 hardware AEC silent bypass during active TTS playback.
                val rms = Pcm16Utils.computeRms(frameBuf, 0, readBytes)
                if (currentRoute == AudioRouteMode.P4_HARDWARE_AEC_EXPERIMENTAL &&
                    echoLeakMonitor.observe(echoGate.isSpeaking, rms)
                ) {
                    active.downgradeHardwareAecToP2()
                    currentRoute = AudioRouteMode.P2_SPEAKER_ECHO_GATE
                    callbacks.onRouteChanged(currentRoute)
                }

                // Detect silent mic hijacking (120 consecutive unsuppressed zero frames).
                val allZero = Pcm16Utils.isAllZero(frameBuf, 0, readBytes)
                when (val hijack = hijackDetector.onFrame(allZero, suppressed = false, nowNanos = nowNanos, rms = rms)) {
                    ZeroFrameHijackDetector.Action.None -> Unit
                    is ZeroFrameHijackDetector.Action.RequestReopen -> {
                        val ev = VoiceEvent.MicPreempted(
                            attempt = hijack.attempt,
                            exhausted = false,
                            message = "检测到麦克风被静音或抢占，${hijack.backoffMs}ms 后尝试第 ${hijack.attempt} 次重开。",
                        )
                        callbacks.onMicPreempted(ev)
                        runCatching { source?.stop() }
                        runCatching { source?.release() }
                        activeSource = null
                        source = null
                        var reopened: AudioFrameSource? = null
                        var reopenRoute: AudioRouteMode = currentRoute
                        var attemptNumber = hijack.attempt
                        var waitMs = hijack.backoffMs
                        val maxTotalAttempts = maxOf(hijack.attempt, config.maxZeroFrameReopens)
                        while (running.get() && generation.get() == gen && attemptNumber <= maxTotalAttempts) {
                            delay(waitMs)
                            if (!running.get() || generation.get() != gen) break
                            // Re-check HARD_MUTE after backoff so we never reopen mic during lockscreen/sensitive apps.
                            val postBackoffReason = suppressionSource.evaluate(false)
                            if (postBackoffReason.isHardMute) {
                                handleHardMute(clock.nowNanos(), postBackoffReason, callbacks)
                                waitUntilHardMuteClears(gen)
                                if (!running.get() || generation.get() != gen) break
                                lastHardMute = false
                                callbacks.onHardMuteChanged(false, SuppressionReason.NONE)
                            }
                            val candidate = sourceFactory().also { src ->
                                src.setRouteChangeListener { nextMode ->
                                    if (running.get() && generation.get() == gen && activeSource === src) {
                                        callbacks.onRouteChanged(nextMode)
                                    }
                                }
                            }
                            try {
                                activeSource = candidate
                                reopenRoute = candidate.start()
                                reopened = candidate
                                break
                            } catch (ce: CancellationException) {
                                runCatching { candidate.stop() }
                                runCatching { candidate.release() }
                                if (activeSource === candidate) activeSource = null
                                throw ce
                            } catch (_: Throwable) {
                                runCatching { candidate.stop() }
                                runCatching { candidate.release() }
                                if (activeSource === candidate) activeSource = null
                                if (attemptNumber >= maxTotalAttempts) break
                                val nextIdx = attemptNumber
                                waitMs = config.zeroFrameReopenBackoffMs.getOrElse(nextIdx) {
                                    config.zeroFrameReopenBackoffMs.lastOrNull() ?: 1_000L
                                }
                                attemptNumber++
                                callbacks.onMicPreempted(
                                    VoiceEvent.MicPreempted(
                                        attempt = attemptNumber,
                                        exhausted = false,
                                        message = "麦克风重开失败，${waitMs}ms 后尝试第 $attemptNumber 次重开。",
                                    ),
                                )
                            }
                        }
                        if (!running.get() || generation.get() != gen) break
                        if (reopened == null) {
                            callbacks.onMicPreempted(
                                VoiceEvent.MicPreempted(
                                    attempt = attemptNumber,
                                    exhausted = true,
                                    message = "麦克风持续无法重开（可能正在通话或被其他应用占用）。",
                                ),
                            )
                            break
                        }
                        source = reopened
                        currentRoute = reopenRoute
                        callbacks.onRouteChanged(currentRoute)
                        continue
                    }
                    is ZeroFrameHijackDetector.Action.Exhausted -> {
                        runCatching { source?.stop() }
                        runCatching { source?.release() }
                        activeSource = null
                        source = null
                        callbacks.onMicPreempted(
                            VoiceEvent.MicPreempted(
                                attempt = hijack.attempts,
                                exhausted = true,
                                message = "麦克风持续全零（可能正在通话或被其他应用占用）。",
                            ),
                        )
                        break
                    }
                }

                val vadEvent = vad.processPcm16(
                    pcm16 = frameBuf,
                    scratch = floatScratch,
                    sampleRateHz = config.sampleRateHz.toDouble(),
                    uptimeNanos = nowNanos,
                    offset = 0,
                    length = readBytes,
                )
                when (vadEvent) {
                    LocalAcousticVAD.Event.None -> Unit
                    is LocalAcousticVAD.Event.SpeechStarted -> {
                        speechOpen = true
                        if (gateStreamByVad) {
                            // Only flush pre-roll when upstream was gated during silence;
                            // continuous full-duplex WS already received those frames once.
                            val preRollBytes = preRoll.drainCopy()
                            if (preRollBytes.isNotEmpty()) {
                                emitRechunked(gen, preRollBytes, preRollBytes.size, callbacks)
                            }
                        } else {
                            preRoll.clear()
                        }
                        val confirmNanos = (nowNanos - vadEvent.onsetNanos).coerceAtLeast(0L)
                        telemetry.recordDurationNanos("t2.vad_confirm", confirmNanos, "vad_onset_confirmed")
                        callbacks.onSpeechActivity(true, vadEvent.onsetNanos)
                    }
                    is LocalAcousticVAD.Event.SilencePrefetch -> {
                        callbacks.onSilencePrefetch(vadEvent.timestampNanos)
                    }
                    is LocalAcousticVAD.Event.SpeechEnded -> {
                        speechOpen = false
                        callbacks.onSpeechActivity(false, vadEvent.timestampNanos)
                    }
                }

                if (gateStreamByVad) {
                    if (speechOpen) {
                        emitRechunked(gen, frameBuf, readBytes, callbacks)
                    } else {
                        preRoll.write(frameBuf, 0, readBytes)
                    }
                } else {
                    emitRechunked(gen, frameBuf, readBytes, callbacks)
                }

                val level = minOf(1.0, rms * 10.0)
                if (level > 0.055) lastAudioNanos = nowNanos
                callbacks.onAudioLevel(level)
                telemetry.recordDurationNanos("t0.mic_frame", (nowNanos - frameStart).coerceAtLeast(0L))
            }
        } catch (ce: CancellationException) {
            throw ce
        } catch (t: Throwable) {
            if (running.get() && generation.get() == gen) {
                callbacks.onCaptureError(t.message ?: "音频采集异常。")
            }
        } finally {
            runCatching { source?.stop() }
            runCatching { source?.release() }
            if (activeSource === source) activeSource = null
            preRoll.clear()
            synchronized(chunkStateLock) { rechunker.reset() }
            if (speechOpen) {
                speechOpen = false
                callbacks.onSpeechActivity(false, clock.nowNanos())
            }
            if (generation.get() == gen) {
                running.set(false)
            }
        }
    }

    private fun handleHardMute(nowNanos: Long, reason: SuppressionReason, callbacks: Callbacks) {
        preRoll.clear()
        synchronized(chunkStateLock) { rechunker.reset() }
        vad.reset()
        hijackDetector.reset()
        echoLeakMonitor.reset()
        val wasSpeechOpen = speechOpen
        speechOpen = false
        if (!lastHardMute || wasSpeechOpen) {
            lastHardMute = true
            callbacks.onAudioLevel(0.0)
            if (wasSpeechOpen) {
                callbacks.onSpeechActivity(false, nowNanos)
            }
            callbacks.onHardMuteChanged(true, reason)
        }
    }

    private fun emitRechunked(gen: Long, bytes: ByteArray, length: Int, callbacks: Callbacks) {
        val chunks = synchronized(chunkStateLock) {
            if (!running.get() || generation.get() != gen) emptyList() else rechunker.push(bytes, 0, length)
        }
        val ext = externalConsumer
        for (chunk in chunks) {
            if (ext != null) {
                ext(chunk)
            } else {
                callbacks.onAudioChunk(chunk)
            }
        }
    }

    private suspend fun waitUntilHardMuteClears(gen: Long) {
        while (running.get() && generation.get() == gen && suppressionSource.evaluate(false).isHardMute) {
            delay(150L)
        }
    }

    fun flushTail(): ByteArray? = synchronized(chunkStateLock) { rechunker.flush() }

    /**
     * Stops capture and atomically extracts any remaining `< wsChunkBytes` sample-aligned PCM16 tail
     * **before** resetting the rechunker, preventing push-to-talk tail clipping and tail-frame races.
     */
    fun stopAndFlushTail(): ByteArray? {
        generation.incrementAndGet()
        running.set(false)
        val tail = synchronized(chunkStateLock) { rechunker.flush() }
        finishStop()
        return tail
    }

    fun stop() {
        generation.incrementAndGet()
        running.set(false)
        finishStop()
    }

    private fun finishStop() {
        val activeScope: CoroutineScope?
        synchronized(scopeLock) {
            activeScope = scope
            scope = null
            captureJob = null
        }
        runCatching { activeSource?.stop() }
        activeScope?.cancel()
        preRoll.clear()
        synchronized(chunkStateLock) { rechunker.reset() }
        vad.reset()
        hijackDetector.reset()
        echoLeakMonitor.reset()
        speechOpen = false
        lastHardMute = false
    }
}
