package com.aircue.android.voice

import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.test.StandardTestDispatcher
import kotlinx.coroutines.test.advanceTimeBy
import kotlinx.coroutines.test.advanceUntilIdle
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicLong
import java.util.concurrent.atomic.AtomicReference

@OptIn(ExperimentalCoroutinesApi::class)
class AudioBuffersVadAndEchoTest {

    @Test
    fun preRollRingBufferWrapsChronologicallyAndClearsSecurely() {
        val ring = PreRollRingBuffer(capacity = 6)
        ring.write(byteArrayOf(1, 2, 3, 4))
        ring.write(byteArrayOf(5, 6, 7, 8))
        assertEquals(6, ring.bufferedBytes)
        assertArrayEquals(byteArrayOf(3, 4, 5, 6, 7, 8), ring.drainCopy())
        assertEquals(0, ring.bufferedBytes)

        // Write larger than capacity keeps trailing capacity bytes.
        ring.write(byteArrayOf(10, 11, 12, 13, 14, 15, 16, 17))
        assertArrayEquals(byteArrayOf(12, 13, 14, 15, 16, 17), ring.drainCopy())

        ring.write(byteArrayOf(9, 9, 9))
        ring.clear()
        assertEquals(0, ring.bufferedBytes)
        assertEquals(0, ring.drainCopy().size)
    }

    @Test
    fun pcmRechunkerConverts32msTo40msPreservingAlignment() {
        val rechunker = PcmRechunker(outputChunkBytes = 1280)
        // 5 frames of 1024B = 5120B -> 4 exact chunks of 1280B (5120 / 1280 = 4, 0 leftover)
        val emitted = mutableListOf<ByteArray>()
        repeat(5) { frameIdx ->
            val buf = ByteArray(1024) { frameIdx.toByte() }
            emitted.addAll(rechunker.push(buf))
        }
        assertEquals(4, emitted.size)
        assertTrue(emitted.all { it.size == 1280 })
        assertNull(rechunker.flush())

        // Odd trailing byte dropped cleanly on flush without shifting sample boundary.
        assertTrue(rechunker.push(byteArrayOf(1, 2, 3)).isEmpty())
        assertArrayEquals(byteArrayOf(1, 2), rechunker.flush())
    }

    @Test
    fun zeroFrameHijackDetectorBacksOffAndCapsRetries() {
        val detector = ZeroFrameHijackDetector(
            zeroFrameThreshold = 3,
            backoffMs = listOf(500L, 1_500L),
            maxReopens = 2,
        )
        // Suppressed zeros must never trigger.
        repeat(10) {
            assertEquals(ZeroFrameHijackDetector.Action.None, detector.onFrame(true, suppressed = true, nowNanos = it * 1_000_000L))
        }
        // First reopen at frame 3.
        assertEquals(ZeroFrameHijackDetector.Action.None, detector.onFrame(true, suppressed = false, nowNanos = 100_000_000L))
        assertEquals(ZeroFrameHijackDetector.Action.None, detector.onFrame(true, suppressed = false, nowNanos = 132_000_000L))
        assertEquals(
            ZeroFrameHijackDetector.Action.RequestReopen(attempt = 1, backoffMs = 500L),
            detector.onFrame(true, suppressed = false, nowNanos = 164_000_000L),
        )
        // Second reopen gated until 500ms elapsed.
        assertEquals(ZeroFrameHijackDetector.Action.None, detector.onFrame(true, suppressed = false, nowNanos = 200_000_000L))
        assertEquals(ZeroFrameHijackDetector.Action.None, detector.onFrame(true, suppressed = false, nowNanos = 232_000_000L))
        assertEquals(ZeroFrameHijackDetector.Action.None, detector.onFrame(true, suppressed = false, nowNanos = 264_000_000L))
        assertEquals(
            ZeroFrameHijackDetector.Action.RequestReopen(attempt = 2, backoffMs = 1_500L),
            detector.onFrame(true, suppressed = false, nowNanos = 700_000_000L),
        )
        // Exhausted reported once.
        repeat(2) { detector.onFrame(true, suppressed = false, nowNanos = 3_000_000_000L + it) }
        assertEquals(
            ZeroFrameHijackDetector.Action.Exhausted(attempts = 2),
            detector.onFrame(true, suppressed = false, nowNanos = 3_100_000_000L),
        )
        assertEquals(
            ZeroFrameHijackDetector.Action.None,
            detector.onFrame(true, suppressed = false, nowNanos = 3_200_000_000L),
        )
    }

    @Test
    fun localAcousticVadPreservesFirstCandidateOnsetAndFiltersSingleClick() {
        val vad = LocalAcousticVAD(LocalAcousticVAD.Config(onsetConsecutiveFrames = 3))
        // Single transient impulse click rejected.
        assertEquals(LocalAcousticVAD.Event.None, vad.processMetrics(0.10, uptimeNanos = 100_000_000L))
        assertEquals(LocalAcousticVAD.Event.None, vad.processMetrics(0.004, uptimeNanos = 132_000_000L))

        // 3 consecutive voiced frames -> onset timestamp equals FIRST candidate frame (200ms).
        assertEquals(LocalAcousticVAD.Event.None, vad.processMetrics(0.08, uptimeNanos = 200_000_000L))
        assertEquals(LocalAcousticVAD.Event.None, vad.processMetrics(0.08, uptimeNanos = 232_000_000L))
        assertEquals(
            LocalAcousticVAD.Event.SpeechStarted(200_000_000L),
            vad.processMetrics(0.08, uptimeNanos = 264_000_000L),
        )

        // Silence prefetch at 160ms, speech end at 300ms.
        assertEquals(LocalAcousticVAD.Event.None, vad.processMetrics(0.002, uptimeNanos = 300_000_000L))
        assertEquals(
            LocalAcousticVAD.Event.SilencePrefetch(470_000_000L),
            vad.processMetrics(0.002, uptimeNanos = 470_000_000L),
        )
        assertEquals(
            LocalAcousticVAD.Event.SpeechEnded(610_000_000L),
            vad.processMetrics(0.002, uptimeNanos = 610_000_000L),
        )

        // Non-finite inputs safe.
        assertEquals(LocalAcousticVAD.Event.None, vad.processMetrics(Double.NaN, uptimeNanos = 700_000_000L))
    }

    @Test
    fun echoGateTtsRedactsSecretsAndLeakMonitorDowngrades() {
        val now = AtomicLong(1_000_000_000L)
        val gate = EchoGate(clock = { now.get() }, enabled = true, tailCooldownMs = 240L)
        val spoken = mutableListOf<String>()
        val fakeEngine = object : TtsEngine {
            private var listener: TtsEngine.Listener? = null
            override fun setListener(listener: TtsEngine.Listener?) { this.listener = listener }
            override fun speak(utteranceId: String, text: String, flushQueue: Boolean, volume: Float): Boolean {
                spoken.add(text)
                listener?.onStart(utteranceId)
                listener?.onDone(utteranceId)
                return true
            }
            override fun stop() = Unit
            override fun shutdown() = Unit
        }
        val tts = EchoAwareTtsManager(fakeEngine, gate, sanitizer = DefaultVoiceTextSanitizer)
        // Fullwidth secret key must be redacted before speaking.
        tts.speak("密钥是ｓｋ－１２３４５６７８９０ａｂｃｄｅｆ")
        assertTrue(spoken.isNotEmpty())
        assertFalse(spoken.last().contains("1234567890"))
        assertTrue(spoken.last().contains("[REDACTED]"))

        // Tail cooldown holds for 240ms.
        assertTrue(gate.shouldSuppressMicInput())
        now.addAndGet(250_000_000L)
        assertFalse(gate.shouldSuppressMicInput())

        // P0 disables gating completely.
        tts.updateRouteMode(AudioRouteMode.P0_DIRECT_PASSTHROUGH)
        gate.setSpeaking(true)
        assertFalse(gate.shouldSuppressMicInput())

        // P4 leak monitor trips on 6 consecutive high-RMS frames while speaking.
        val leak = EchoLeakMonitor(rmsLeakThreshold = 0.04, consecutiveLeakFrames = 6)
        repeat(5) { assertFalse(leak.observe(ttsSpeaking = true, micRms = 0.09)) }
        assertTrue(leak.observe(ttsSpeaking = true, micRms = 0.09))
    }

    @Test
    fun captureEngineHardMuteReleasesMicAndResumesWithoutDoublePreRoll() = runTest {
        val dispatcher = StandardTestDispatcher(testScheduler)
        val now = AtomicLong(0L)
        val reason = AtomicReference(SuppressionReason.NONE)
        val emittedChunks = mutableListOf<ByteArray>()
        val hardMuteStates = mutableListOf<Boolean>()
        val speechEvents = mutableListOf<Boolean>()
        val sourceStarts = AtomicInteger(0)
        val sourceStops = AtomicInteger(0)
        val sourceReleases = AtomicInteger(0)

        val toneFrame = ByteArray(1024).also {
            for (i in 0 until 512) {
                val sample = if (i % 8 < 4) 12000 else -12000
                it[i * 2] = (sample and 0xFF).toByte()
                it[i * 2 + 1] = ((sample ushr 8) and 0xFF).toByte()
            }
        }
        val engine = AudioCaptureEngine(
            sourceFactory = {
                val instanceId = sourceStarts.incrementAndGet()
                val localReads = AtomicInteger(0)
                object : AudioFrameSource {
                    override val activeRouteMode = AudioRouteMode.P2_SPEAKER_ECHO_GATE
                    override val attachedEffectsSummary = "none"
                    override fun start() = activeRouteMode
                    override fun read(buffer: ByteArray, offset: Int, maxLength: Int): Int {
                        val idx = localReads.getAndIncrement()
                        now.addAndGet(32_000_000L)
                        return if (instanceId == 1) {
                            when (idx) {
                                0, 1, 2, 3, 4 -> {
                                    System.arraycopy(toneFrame, 0, buffer, offset, toneFrame.size)
                                    toneFrame.size
                                }
                                5 -> {
                                    reason.set(SuppressionReason.HARD_MUTE_LOCKSCREEN)
                                    System.arraycopy(toneFrame, 0, buffer, offset, toneFrame.size)
                                    toneFrame.size
                                }
                                else -> -1
                            }
                        } else {
                            if (idx == 0) {
                                System.arraycopy(toneFrame, 0, buffer, offset, toneFrame.size)
                                toneFrame.size
                            } else {
                                -1
                            }
                        }
                    }
                    override fun downgradeHardwareAecToP2() = Unit
                    override fun stop() { sourceStops.incrementAndGet() }
                    override fun release() { sourceReleases.incrementAndGet() }
                }
            },
            echoGate = EchoGate(clock = { now.get() }),
            suppressionSource = { reason.get() },
            clock = { now.get() },
            gateStreamByVad = false,
            captureDispatcher = dispatcher,
        )
        engine.start(object : AudioCaptureEngine.Callbacks {
            override fun onAudioChunk(pcm16Chunk: ByteArray) { emittedChunks.add(pcm16Chunk) }
            override fun onSpeechActivity(active: Boolean, onsetNanos: Long) { speechEvents.add(active) }
            override fun onSilencePrefetch(timestampNanos: Long) = Unit
            override fun onHardMuteChanged(hardMuted: Boolean, reason: SuppressionReason) { hardMuteStates.add(hardMuted) }
            override fun onBackpressureOverflow() = Unit
            override fun onMicPreempted(event: VoiceEvent.MicPreempted) = Unit
            override fun onRouteChanged(mode: AudioRouteMode) = Unit
            override fun onCaptureError(message: String) = Unit
        })

        // Advance into HARD_MUTE polling: source #1 must be stopped & released immediately (mic dot OFF).
        advanceTimeBy(100L)
        runCurrent()
        assertEquals(1, sourceStarts.get())
        assertTrue(sourceStops.get() >= 1)
        assertTrue(sourceReleases.get() >= 1)
        assertTrue(hardMuteStates.contains(true))
        assertEquals(listOf(true, false), speechEvents)

        // Transition out of HARD_MUTE to SOFT_MUTE_ECHO_GATE: engine reopens source #2.
        reason.set(SuppressionReason.SOFT_MUTE_ECHO_GATE)
        advanceTimeBy(200L)
        runCurrent()
        advanceUntilIdle()

        assertEquals(2, sourceStarts.get())
        assertTrue(hardMuteStates.contains(false))
        // Source #1 emitted 5 tone frames (5120B -> 4 chunks of 1280B; rechunker reset on HARD_MUTE).
        assertEquals(4, emittedChunks.size)
        engine.stop()
    }

    @Test
    fun captureEngineSerializesStopStartRechecksHardMuteAfterBackoffAndFlushesTail() = runTest {
        val dispatcher = StandardTestDispatcher(testScheduler)
        val now = AtomicLong(0L)
        val reason = AtomicReference(SuppressionReason.NONE)
        val activeInstances = AtomicInteger(0)
        val maxConcurrentInstances = AtomicInteger(0)
        val starts = AtomicInteger(0)
        val emitted = mutableListOf<ByteArray>()

        val sampleFrame = ByteArray(1024) { (it % 127).toByte() }
        val engine = AudioCaptureEngine(
            sourceFactory = {
                val id = starts.incrementAndGet()
                val reads = AtomicInteger(0)
                object : AudioFrameSource {
                    private var open = false
                    override val activeRouteMode = AudioRouteMode.P2_SPEAKER_ECHO_GATE
                    override val attachedEffectsSummary = "none"
                    override fun start(): AudioRouteMode {
                        open = true
                        val cur = activeInstances.incrementAndGet()
                        maxConcurrentInstances.accumulateAndGet(cur, ::maxOf)
                        return activeRouteMode
                    }
                    override fun read(buffer: ByteArray, offset: Int, maxLength: Int): Int {
                        now.addAndGet(32_000_000L)
                        val idx = reads.getAndIncrement()
                        return when (id) {
                            1 -> if (idx < 2) {
                                buffer.fill(0, offset, offset + 1024)
                                1024
                            } else {
                                0
                            }
                            2 -> if (idx == 0) {
                                System.arraycopy(sampleFrame, 0, buffer, offset, sampleFrame.size)
                                sampleFrame.size
                            } else {
                                0
                            }
                            else -> if (idx == 0) {
                                System.arraycopy(sampleFrame, 0, buffer, offset, sampleFrame.size)
                                sampleFrame.size
                            } else {
                                -1
                            }
                        }
                    }
                    override fun downgradeHardwareAecToP2() = Unit
                    override fun stop() = Unit
                    override fun release() {
                        if (open) {
                            open = false
                            activeInstances.decrementAndGet()
                        }
                    }
                }
            },
            echoGate = EchoGate(clock = { now.get() }),
            suppressionSource = { reason.get() },
            config = VoiceConfig(zeroFrameHijackThreshold = 2, zeroFrameReopenBackoffMs = listOf(100L), maxZeroFrameReopens = 1),
            clock = { now.get() },
            captureDispatcher = dispatcher,
        )
        val cb = object : AudioCaptureEngine.Callbacks {
            override fun onAudioChunk(pcm16Chunk: ByteArray) { emitted.add(pcm16Chunk) }
            override fun onSpeechActivity(active: Boolean, onsetNanos: Long) = Unit
            override fun onSilencePrefetch(timestampNanos: Long) = Unit
            override fun onHardMuteChanged(hardMuted: Boolean, reason: SuppressionReason) = Unit
            override fun onBackpressureOverflow() = Unit
            override fun onMicPreempted(event: VoiceEvent.MicPreempted) = Unit
            override fun onRouteChanged(mode: AudioRouteMode) = Unit
            override fun onCaptureError(message: String) = Unit
        }

        engine.start(cb)
        // Enter hijack backoff after 2 zero frames, flip HARD_MUTE during backoff.
        runCurrent()
        reason.set(SuppressionReason.HARD_MUTE_LOCKSCREEN)
        advanceTimeBy(150L)
        runCurrent()
        assertEquals(1, starts.get())
        assertEquals(0, activeInstances.get())

        // Clearing HARD_MUTE allows reopen; stopAndFlushTail returns sub-chunk 1024B tail cleanly.
        reason.set(SuppressionReason.NONE)
        advanceTimeBy(200L)
        runCurrent()
        assertEquals(2, starts.get())
        val tail = engine.stopAndFlushTail()
        assertEquals(1024, tail?.size)

        // Rapid restart must never overlap two active AudioFrameSource instances.
        engine.start(cb)
        advanceUntilIdle()
        assertEquals(1, maxConcurrentInstances.get())
        assertEquals(0, activeInstances.get())
        engine.stop()
    }

    @Test
    fun echoAwareTtsReleasesGateWhenEngineRejectsSpeak() {
        val gate = EchoGate(clock = { 1_000_000_000L }, enabled = true, tailCooldownMs = 240L)
        val rejectingEngine = object : TtsEngine {
            override fun setListener(listener: TtsEngine.Listener?) = Unit
            override fun speak(utteranceId: String, text: String, flushQueue: Boolean, volume: Float) = false
            override fun stop() = Unit
            override fun shutdown() = Unit
        }
        val tts = EchoAwareTtsManager(rejectingEngine, gate, sanitizer = DefaultVoiceTextSanitizer)
        tts.speak("你好")
        assertFalse(tts.isSpeaking)
        assertFalse(gate.shouldSuppressMicInput())
    }

    @Test
    fun ttsMuteStopsImmediatelyAndSuppressesSpeechWithoutEchoSuppression() {
        val gate = EchoGate(clock = { 1_000_000_000L }, enabled = true, tailCooldownMs = 240L)
        var speaks = 0
        var stops = 0
        val engine = object : TtsEngine {
            override fun setListener(listener: TtsEngine.Listener?) = Unit
            override fun speak(utteranceId: String, text: String, flushQueue: Boolean, volume: Float): Boolean {
                speaks++
                return true
            }
            override fun stop() { stops++ }
            override fun shutdown() = Unit
        }
        val tts = EchoAwareTtsManager(engine, gate, sanitizer = DefaultVoiceTextSanitizer)
        tts.speak("正在打开")
        assertEquals(1, speaks)
        assertTrue(tts.isSpeaking)

        tts.setMuted(true)
        assertEquals(1, stops)
        assertFalse(tts.isSpeaking)

        tts.speak("静音时不应播报")
        tts.appendDelta("你好。")
        tts.flush()
        assertEquals(1, speaks)

        tts.setMuted(false)
        tts.speak("恢复播报")
        assertEquals(2, speaks)
    }
}
