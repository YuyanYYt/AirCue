package com.aircue.android.voice

import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.test.StandardTestDispatcher
import kotlinx.coroutines.test.advanceTimeBy
import kotlinx.coroutines.test.advanceUntilIdle
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.IOException
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicLong
import java.util.concurrent.atomic.AtomicReference

@OptIn(ExperimentalCoroutinesApi::class)
class VoiceBatch2BParityTest {

    @Test
    fun t2AsrPartialDoesNotFallBackToSessionStartedNanosAndResetsOnSpeechEnd() = runTest {
        val dispatcher = StandardTestDispatcher(testScheduler)
        val now = AtomicLong(1_000_000_000L)
        val recorded = mutableListOf<Pair<String, Long>>()
        val telemetry = object : VoiceTelemetrySink {
            override fun recordDurationNanos(stageName: String, durationNanos: Long, detail: String) {
                recorded.add(stageName to durationNanos)
            }
            override fun recordEvent(stageName: String, detail: String) = Unit
            override fun recordError(stageName: String, code: Int, message: String) = Unit
        }
        val packetFlow = MutableSharedFlow<SpeechPacket>()
        val gate = EchoGate(clock = { now.get() })
        val captureEngine = AudioCaptureEngine(
            sourceFactory = {
                object : AudioFrameSource {
                    override val activeRouteMode = AudioRouteMode.P2_SPEAKER_ECHO_GATE
                    override val attachedEffectsSummary = "none"
                    override fun start() = activeRouteMode
                    override fun read(buffer: ByteArray, offset: Int, maxLength: Int): Int = 0
                    override fun downgradeHardwareAecToP2() = Unit
                    override fun stop() = Unit
                    override fun release() = Unit
                }
            },
            echoGate = gate,
            clock = { now.get() },
            captureDispatcher = dispatcher,
        )
        val tts = EchoAwareTtsManager(
            engine = object : TtsEngine {
                override fun setListener(listener: TtsEngine.Listener?) = Unit
                override fun speak(utteranceId: String, text: String, flushQueue: Boolean, volume: Float) = true
                override fun stop() = Unit
                override fun shutdown() = Unit
            },
            echoGate = gate,
        )
        val controller = VoiceSessionController(
            captureEngine = captureEngine,
            asrClientFactory = {
                object : StreamingAsrClient {
                    override val statusCode: Int = 101
                    override val silentRotateMs: Long = 0L
                    override val events: Flow<SpeechPacket> = packetFlow
                    override suspend fun connect() = Unit
                    override suspend fun pushAudio(pcm16: ByteArray, last: Boolean) = Unit
                    override fun close() = Unit
                }
            },
            ttsManager = tts,
            isBusyOrQueuedProvider = { false },
            clock = { now.get() },
            telemetry = telemetry,
            dispatcher = dispatcher,
        )

        val events = mutableListOf<VoiceEvent>()
        val job = launch(dispatcher) { controller.events.collect { events.add(it) } }
        controller.start()
        runCurrent()

        // Simulate 145s idle silence before speaking with no onset.
        now.addAndGet(145_904_000_000L)
        packetFlow.emit(SpeechPacket("打开设置", sentenceId = 1L, sentenceEnded = true))
        runCurrent()

        assertTrue(
            "t2.asr_partial must NOT fall back to sessionStartedNanos, got $recorded",
            recorded.none { it.first == "t2.asr_partial" },
        )
        val fc = events.filterIsInstance<VoiceEvent.FinalClause>().single()
        assertEquals(now.get(), fc.onsetNanos)

        job.cancel()
        controller.shutdown()
    }

    @Test
    fun earlyClauseBlocksIrreversibleVerbsPoliteStopsAndPreservesLivePartialTail() {
        val blockedSamples = listOf(
            "支付一百元，然后打开微信",
            "付款给张三，然后打开设置",
            "转账五百，然后回到桌面",
            "删掉聊天记录，然后打开相册",
            "关闭浏览器，然后打开微信",
            "发消息给李四，然后搜索天气",
            "Please PAY now, then open camera",
            "Delete file, then open notes",
            "打开微信，请停下",
            "打开微信，帮我取消",
            "打开微信，请停下，算了",
        )
        for (sample in blockedSamples) {
            val c = TranscriptCursor()
            val p = SpeechPacket(sample, sentenceId = 1L)
            assertTrue("Expected no early dispatch for: $sample", c.update(p).clauses.isEmpty())
            assertTrue("Expected no early dispatch (2nd partial) for: $sample", c.update(p).clauses.isEmpty())
        }

        // Non-protected early dispatch preserves uncommitted trailing text in livePartial.
        val c = TranscriptCursor()
        val p = SpeechPacket("打开浏览器，然后搜索春天", sentenceId = 2L)
        assertTrue(c.update(p).clauses.isEmpty())
        val r2 = c.update(p)
        assertEquals(listOf("打开浏览器"), r2.clauses.map { it.text })
        assertEquals("然后搜索春天", r2.livePartial)
    }

    @Test
    fun transcriptCursorAllowsBackwardTimestampRevisionOnFinalizedUtterance() {
        val cursor = TranscriptCursor()
        assertTrue(
            cursor.update(
                SpeechPacket("打开微信", sentenceId = 1200L, sentenceEnded = false, sentenceIdIsTimestamp = true),
            ).clauses.isEmpty(),
        )
        // Server revises start_time backward by 500ms (>350ms) when finalizing.
        val finalized = cursor.update(
            SpeechPacket("打开微信", sentenceId = 700L, sentenceEnded = true, sentenceIdIsTimestamp = true),
        )
        assertEquals(listOf("打开微信"), finalized.clauses.map { it.text })

        // Backward >350ms partial jitter (sentenceEnded = false) stays rejected.
        val c2 = TranscriptCursor()
        c2.update(SpeechPacket("你好", sentenceId = 1200L, sentenceEnded = false, sentenceIdIsTimestamp = true))
        val badPartial = c2.update(
            SpeechPacket("误判内容", sentenceId = 700L, sentenceEnded = false, sentenceIdIsTimestamp = true),
        )
        assertTrue(badPartial.clauses.isEmpty())
    }

    @Test
    fun ttsBargeInCallbackAndDictationProtectionWorkInController() = runTest {
        val dispatcher = StandardTestDispatcher(testScheduler)
        val now = AtomicLong(1_000_000_000L)
        val gate = EchoGate(clock = { now.get() })
        val dictation = AtomicBoolean(false)
        val ttsBargeIns = AtomicInteger(0)
        val packetFlow = MutableSharedFlow<SpeechPacket>()
        val tts = EchoAwareTtsManager(
            engine = object : TtsEngine {
                override fun setListener(listener: TtsEngine.Listener?) = Unit
                override fun speak(utteranceId: String, text: String, flushQueue: Boolean, volume: Float) = true
                override fun stop() = Unit
                override fun shutdown() = Unit
            },
            echoGate = gate,
        )
        val captureEngine = AudioCaptureEngine(
            sourceFactory = {
                object : AudioFrameSource {
                    override val activeRouteMode = AudioRouteMode.P2_SPEAKER_ECHO_GATE
                    override val attachedEffectsSummary = "none"
                    override fun start() = activeRouteMode
                    override fun read(buffer: ByteArray, offset: Int, maxLength: Int): Int = 0
                    override fun downgradeHardwareAecToP2() = Unit
                    override fun stop() = Unit
                    override fun release() = Unit
                }
            },
            echoGate = gate,
            clock = { now.get() },
            captureDispatcher = dispatcher,
        )
        val controller = VoiceSessionController(
            captureEngine = captureEngine,
            asrClientFactory = {
                object : StreamingAsrClient {
                    override val statusCode: Int = 101
                    override val silentRotateMs: Long = 0L
                    override val events: Flow<SpeechPacket> = packetFlow
                    override suspend fun connect() = Unit
                    override suspend fun pushAudio(pcm16: ByteArray, last: Boolean) = Unit
                    override fun close() = Unit
                }
            },
            ttsManager = tts,
            isBusyOrQueuedProvider = { false },
            isDictationProtectedProvider = { dictation.get() },
            clock = { now.get() },
            dispatcher = dispatcher,
            onTtsBargeIn = { ttsBargeIns.incrementAndGet() },
        )

        val events = mutableListOf<VoiceEvent>()
        val job = launch(dispatcher) { controller.events.collect { events.add(it) } }
        controller.start()
        runCurrent()

        tts.speak("好的，正在为你播报一段很长的内容")
        packetFlow.emit(SpeechPacket("别读了", sentenceId = 1L, sentenceEnded = false))
        runCurrent()
        assertEquals(1, ttsBargeIns.get())
        assertFalse(tts.isSpeaking)

        // Dictation-protected mode must NOT strip or swallow text matching recent TTS.
        dictation.set(true)
        tts.speak("好的，正在为你打开设置", flushQueue = true)
        packetFlow.emit(SpeechPacket("好的，正在为你打开设置", sentenceId = 2L, sentenceEnded = true))
        runCurrent()
        assertEquals(listOf("好的，正在为你打开设置"), events.filterIsInstance<VoiceEvent.FinalClause>().map { it.text })

        job.cancel()
        controller.shutdown()
    }

    @Test
    fun courtesyStopPhrasesChineseShorthandAndShortCommandEchoImmunity() {
        val courtesyStops = listOf(
            "帮我停下", "帮我停一下", "请停一下", "请停下",
            "帮我取消", "请取消", "麻烦停一下", "麻烦停下",
        )
        for (phrase in courtesyStops) {
            assertTrue("Expected live stop for $phrase", SpeechBargeIn.isStop(phrase, partial = true))
        }

        assertEquals("25000", EchoAwareTtsManager.convertChineseNumeralRun("两万五"))
        assertEquals("3500", EchoAwareTtsManager.convertChineseNumeralRun("三千五"))
        assertEquals("250", EchoAwareTtsManager.convertChineseNumeralRun("两百五"))
        assertEquals("1200", EchoAwareTtsManager.convertChineseNumeralRun("一千二"))
        assertEquals("120000000", EchoAwareTtsManager.convertChineseNumeralRun("一亿二"))
        assertEquals("105", EchoAwareTtsManager.convertChineseNumeralRun("一百零五"))
        assertEquals("10005", EchoAwareTtsManager.convertChineseNumeralRun("一万零五"))
        assertEquals("15", EchoAwareTtsManager.convertChineseNumeralRun("十五"))
        assertEquals("千万", EchoAwareTtsManager.convertChineseNumeralRun("千万"))
        assertEquals("万一", EchoAwareTtsManager.convertChineseNumeralRun("万一"))
        assertEquals("一下", EchoAwareTtsManager.convertChineseNumeralRun("一下"))
        assertEquals("一起", EchoAwareTtsManager.convertChineseNumeralRun("一起"))
        assertEquals("十分", EchoAwareTtsManager.convertChineseNumeralRun("十分"))

        val gate = EchoGate(clock = { 1_000_000_000L })
        val tts = EchoAwareTtsManager(
            engine = object : TtsEngine {
                override fun setListener(listener: TtsEngine.Listener?) = Unit
                override fun speak(utteranceId: String, text: String, flushQueue: Boolean, volume: Float) = true
                override fun stop() = Unit
                override fun shutdown() = Unit
            },
            echoGate = gate,
        )
        tts.speak("好的，已为您打开微信")
        assertFalse(tts.isLikelySelfEcho("打开微信"))
        assertEquals("打开微信", tts.stripLeadingSelfEcho("打开微信"))
    }

    @Test
    fun systemRecognizerFlushesPendingOnEmptyFinalAndClassifiesNetworkErrorsRetryable() = runTest {
        val dispatcher = StandardTestDispatcher(testScheduler)
        var listenerRef: SystemRecognizerBackend.Listener? = null
        val backend = object : SystemRecognizerBackend {
            override fun isAvailable(): Boolean = true
            override fun start(listener: SystemRecognizerBackend.Listener, preferOffline: Boolean, hotwords: List<String>) {
                listenerRef = listener
            }
            override fun stop() = Unit
            override fun cancel() = Unit
            override fun destroy() = Unit
        }
        val adapter = AndroidSpeechRecognizerAdapter(
            backend = backend,
            mainRunner = { it() },
            config = VoiceConfig(speechRecognizerRestartDebounceMs = 300L, speechRecognizerSettleMs = 900L),
            timerDispatcher = dispatcher,
        )
        val packets = mutableListOf<SpeechPacket>()
        val caught = AtomicReference<Throwable?>(null)
        val job = launch(dispatcher) {
            try {
                adapter.events.collect { packets.add(it) }
            } catch (t: Throwable) {
                caught.set(t)
            }
        }
        adapter.connect()
        runCurrent()
        listenerRef!!.onPartial("打开日历")
        listenerRef!!.onFinal("")
        runCurrent()
        val flushed = packets.last()
        assertEquals("打开日历", flushed.text)
        assertTrue(flushed.sentenceEnded)
        assertTrue(flushed.settled)

        // Advance past restart debounce and emit transient network error -> IOException (NOT AsrProtocolException).
        advanceTimeBy(350L)
        runCurrent()
        listenerRef!!.onError(AndroidSpeechRecognizerAdapter.ERROR_NETWORK)
        runCurrent()
        assertNotNull(caught.get())
        assertTrue(caught.get() is IOException)
        assertFalse(caught.get() is AsrProtocolException)
        job.cancel()
        adapter.close()
    }

    @Test
    fun zeroFrameDetectorRequiresMeaningfulConsecutiveFramesAndCaptureRetriesReopen() = runTest {
        val detector = ZeroFrameHijackDetector(
            zeroFrameThreshold = 2,
            backoffMs = listOf(100L),
            maxReopens = 3,
            nonZeroResetThreshold = 2,
        )
        assertEquals(ZeroFrameHijackDetector.Action.None, detector.onFrame(false, suppressed = false, nowNanos = 1L, rms = 0.00001))
        assertEquals(
            ZeroFrameHijackDetector.Action.RequestReopen(attempt = 1, backoffMs = 100L),
            detector.onFrame(false, suppressed = false, nowNanos = 2L, rms = 0.00001),
        )
        // Single meaningful frame does not reset reopenAttempts; 2 consecutive meaningful frames do.
        detector.onFrame(false, suppressed = false, nowNanos = 200_000_000L, rms = 0.1)
        assertEquals(ZeroFrameHijackDetector.Action.None, detector.onFrame(true, suppressed = false, nowNanos = 232_000_000L, rms = 0.0))
        assertEquals(
            ZeroFrameHijackDetector.Action.RequestReopen(attempt = 2, backoffMs = 100L),
            detector.onFrame(true, suppressed = false, nowNanos = 264_000_000L, rms = 0.0),
        )

        // CaptureEngine retries source.start() on RequestReopen up to maxZeroFrameReopens instead of aborting on attempt 1.
        val dispatcher = StandardTestDispatcher(testScheduler)
        val now = AtomicLong(0L)
        val starts = AtomicInteger(0)
        val preemptEvents = mutableListOf<VoiceEvent.MicPreempted>()
        val errors = mutableListOf<String>()
        val engine = AudioCaptureEngine(
            sourceFactory = {
                val id = starts.incrementAndGet()
                val reads = AtomicInteger(0)
                object : AudioFrameSource {
                    override val activeRouteMode = AudioRouteMode.P2_SPEAKER_ECHO_GATE
                    override val attachedEffectsSummary = "none"
                    override fun start(): AudioRouteMode {
                        if (id == 2) throw IllegalStateException("transient reopen error")
                        return activeRouteMode
                    }
                    override fun read(buffer: ByteArray, offset: Int, maxLength: Int): Int {
                        now.addAndGet(32_000_000L)
                        return if (id == 1 && reads.getAndIncrement() < 2) {
                            buffer.fill(0, offset, offset + 1024)
                            1024
                        } else {
                            -1
                        }
                    }
                    override fun downgradeHardwareAecToP2() = Unit
                    override fun stop() = Unit
                    override fun release() = Unit
                }
            },
            echoGate = EchoGate(clock = { now.get() }),
            config = VoiceConfig(zeroFrameHijackThreshold = 2, zeroFrameReopenBackoffMs = listOf(50L, 50L, 50L), maxZeroFrameReopens = 3),
            clock = { now.get() },
            captureDispatcher = dispatcher,
        )
        engine.start(object : AudioCaptureEngine.Callbacks {
            override fun onAudioChunk(pcm16Chunk: ByteArray) = Unit
            override fun onSpeechActivity(active: Boolean, onsetNanos: Long) = Unit
            override fun onSilencePrefetch(timestampNanos: Long) = Unit
            override fun onHardMuteChanged(hardMuted: Boolean, reason: SuppressionReason) = Unit
            override fun onBackpressureOverflow() = Unit
            override fun onMicPreempted(event: VoiceEvent.MicPreempted) { preemptEvents.add(event) }
            override fun onRouteChanged(mode: AudioRouteMode) = Unit
            override fun onCaptureError(message: String) { errors.add(message) }
        })
        advanceUntilIdle()
        assertEquals(3, starts.get())
        assertTrue("Expected retry attempt 2 before succeeding on source #3, got $preemptEvents", preemptEvents.any { it.attempt == 2 && !it.exhausted })
        engine.stop()
    }
}
