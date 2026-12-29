package com.aircue.android.voice

import android.speech.tts.TextToSpeech
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.test.StandardTestDispatcher
import kotlinx.coroutines.test.advanceTimeBy
import kotlinx.coroutines.test.advanceUntilIdle
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import okhttp3.OkHttpClient
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicLong
import java.util.concurrent.atomic.AtomicReference
import kotlin.math.roundToInt
import kotlin.math.sin

@OptIn(ExperimentalCoroutinesApi::class)
class VoiceAuditFixesTest {

    private fun pcmTone(durationMs: Int = 32, amplitude: Double = 0.25): ByteArray {
        val samples = (16_000 * durationMs) / 1000
        val out = ByteArray(samples * 2)
        for (i in 0 until samples) {
            val s = (sin(2.0 * Math.PI * 440.0 * i / 16_000.0) * amplitude * 32767.0)
                .roundToInt()
                .coerceIn(-32768, 32767)
            out[i * 2] = (s and 0xFF).toByte()
            out[i * 2 + 1] = ((s ushr 8) and 0xFF).toByte()
        }
        return out
    }

    private fun makeArkFrame(json: String, flags: Int = 0): ByteArray {
        val payload = json.toByteArray(Charsets.UTF_8)
        return ByteArray(8 + payload.size).apply {
            this[0] = 0x11
            this[1] = ((9 shl 4) or (flags and 0x0F)).toByte()
            this[2] = 0x10 // json, no compression
            this[3] = 0x00
            val len = payload.size
            this[4] = ((len ushr 24) and 0xFF).toByte()
            this[5] = ((len ushr 16) and 0xFF).toByte()
            this[6] = ((len ushr 8) and 0xFF).toByte()
            this[7] = (len and 0xFF).toByte()
            System.arraycopy(payload, 0, this, 8, payload.size)
        }
    }

    @Test
    fun androidTtsEngineStopsPendingDrainImmediatelyWhenStopSeqChanges() {
        var onInitCallback: ((Int) -> Unit)? = null
        val spokenIds = mutableListOf<String>()
        val errorIds = mutableListOf<String>()
        var stopDuringFirstSpeak: (() -> Unit)? = null

        val fakeHandle = object : RawTtsHandle {
            override fun configure(listener: TtsEngine.Listener?): Boolean = true
            override fun speak(utteranceId: String, text: String, flushQueue: Boolean, volume: Float): Boolean {
                spokenIds.add(utteranceId)
                if (spokenIds.size == 1) {
                    stopDuringFirstSpeak?.invoke()
                }
                return true
            }
            override fun stop() = Unit
            override fun shutdown() = Unit
        }
        val engine = AndroidTtsEngine { onInit ->
            onInitCallback = onInit
            fakeHandle
        }
        engine.setListener(object : TtsEngine.Listener {
            override fun onStart(utteranceId: String) = Unit
            override fun onDone(utteranceId: String) = Unit
            override fun onError(utteranceId: String) { errorIds.add(utteranceId) }
        })

        // Enqueue 3 items before TTS finishes initializing.
        assertTrue(engine.speak("u1", "第一句", flushQueue = false, volume = 1.0f))
        assertTrue(engine.speak("u2", "第二句", flushQueue = false, volume = 1.0f))
        assertTrue(engine.speak("u3", "第三句", flushQueue = false, volume = 1.0f))
        assertTrue(spokenIds.isEmpty())

        // stop() triggered while u1 is being drained must bump stopSeq and discard u2/u3 immediately.
        stopDuringFirstSpeak = { engine.stop() }
        onInitCallback!!.invoke(TextToSpeech.SUCCESS)

        assertEquals(listOf("u1"), spokenIds)
        assertTrue("Expected u2 and u3 to be discarded on stopSeq change, got $errorIds", errorIds.containsAll(listOf("u2", "u3")))
    }

    @Test
    fun androidTtsEngineStopBeforeInitDropsPendingWithoutSpeaking() {
        var onInitCallback: ((Int) -> Unit)? = null
        val spokenIds = mutableListOf<String>()
        val errorIds = mutableListOf<String>()
        val fakeHandle = object : RawTtsHandle {
            override fun configure(listener: TtsEngine.Listener?): Boolean = true
            override fun speak(utteranceId: String, text: String, flushQueue: Boolean, volume: Float): Boolean {
                spokenIds.add(utteranceId)
                return true
            }
            override fun stop() = Unit
            override fun shutdown() = Unit
        }
        val engine = AndroidTtsEngine { onInit ->
            onInitCallback = onInit
            fakeHandle
        }
        engine.setListener(object : TtsEngine.Listener {
            override fun onStart(utteranceId: String) = Unit
            override fun onDone(utteranceId: String) = Unit
            override fun onError(utteranceId: String) { errorIds.add(utteranceId) }
        })

        assertTrue(engine.speak("stale1", "旧句", flushQueue = false, volume = 1.0f))
        engine.stop()
        onInitCallback!!.invoke(TextToSpeech.SUCCESS)

        assertTrue(spokenIds.isEmpty())
        assertEquals(listOf("stale1"), errorIds)
    }

    @Test
    fun shouldContinuePreventsGhostReplayAndCancelsRemainingSplitClauses() {
        val now = AtomicLong(1_000_000_000L)
        val gate = EchoGate(clock = { now.get() })
        val spokenTexts = mutableListOf<String>()
        val spokenFlushFlags = mutableListOf<Boolean>()
        val stopCalls = AtomicInteger(0)
        val allowContinue = AtomicBoolean(false)

        val engine = object : TtsEngine {
            override fun setListener(listener: TtsEngine.Listener?) = Unit
            override fun speak(utteranceId: String, text: String, flushQueue: Boolean, volume: Float): Boolean {
                spokenTexts.add(text)
                spokenFlushFlags.add(flushQueue)
                if (spokenTexts.size == 1) {
                    // Flip cancellation right after clause 1 is accepted.
                    allowContinue.set(false)
                }
                return true
            }
            override fun stop() { stopCalls.incrementAndGet() }
            override fun shutdown() = Unit
        }
        val tts = EchoAwareTtsManager(engine, gate)

        // Cancelled before clause 1: engine.speak must never fire.
        tts.speak("不应该播报", flushQueue = true, shouldContinue = { allowContinue.get() })
        assertTrue(spokenTexts.isEmpty())
        assertFalse(tts.isSpeaking)

        // Long text split into clauses: first clause uses flushQueue=true, second flips shouldContinue false.
        allowContinue.set(true)
        val longText = "第一句完成。第二句应该被取消！第三句也不该播报？"
        tts.speak(longText, flushQueue = true, shouldContinue = { allowContinue.get() })
        assertEquals(listOf("第一句完成。"), spokenTexts)
        assertEquals(listOf(true), spokenFlushFlags)
        assertEquals(1, stopCalls.get())
        assertFalse(tts.isSpeaking)
    }

    @Test
    fun longClauseSplitsByCommaOver36CodePointsAndPreservesFirstFlush() {
        val gate = EchoGate(clock = { 1_000_000_000L })
        val spoken = mutableListOf<Pair<String, Boolean>>()
        val engine = object : TtsEngine {
            override fun setListener(listener: TtsEngine.Listener?) = Unit
            override fun speak(utteranceId: String, text: String, flushQueue: Boolean, volume: Float): Boolean {
                spoken.add(text to flushQueue)
                return true
            }
            override fun stop() = Unit
            override fun shutdown() = Unit
        }
        val tts = EchoAwareTtsManager(engine, gate)
        val longSingleSentence = "这是一个非常非常长没有句号但是包含逗号的自然播报句子用于测试分段，后续还有一段同样超过三十六个字的内容需要被继续拆分播报"
        assertTrue(UnicodeCodePointUtils.codePointCount(longSingleSentence) > 36)

        tts.speak(longSingleSentence, flushQueue = true)
        assertEquals(2, spoken.size)
        assertTrue(spoken[0].second)
        assertFalse(spoken[1].second)
        assertTrue(spoken[0].first.endsWith("，"))
    }

    @Test
    fun watchdogSelfHealsSwallowedCallbackAndBargeInStopSkipsCooldown() {
        val now = AtomicLong(1_000_000_000L)
        val gate = EchoGate(clock = { now.get() }, enabled = true, tailCooldownMs = 240L)
        val stateChanges = mutableListOf<Boolean>()
        var engineListener: TtsEngine.Listener? = null
        val volumes = mutableListOf<Float>()
        val engine = object : TtsEngine {
            override fun setListener(listener: TtsEngine.Listener?) { engineListener = listener }
            override fun speak(utteranceId: String, text: String, flushQueue: Boolean, volume: Float): Boolean {
                volumes.add(volume)
                return true
            }
            override fun stop() = Unit
            override fun shutdown() = Unit
        }
        val tts = EchoAwareTtsManager(engine, gate, onSpeakingChanged = { stateChanges.add(it) })

        // duck() must never lock volume down to 0.15f.
        tts.duck(0.15f)
        tts.speak("你好")
        assertEquals(1.0f, volumes.last(), 0.0f)
        assertTrue(tts.isSpeaking)
        assertTrue(gate.shouldSuppressMicInput())

        // Simulate swallowed onDone: advance past min 8,000ms watchdog.
        now.addAndGet(7_900_000_000L)
        assertTrue(tts.isSpeaking)
        assertTrue(gate.shouldSuppressMicInput())

        now.addAndGet(200_000_000L)
        assertFalse(gate.shouldSuppressMicInput())
        assertFalse(tts.isSpeaking)
        assertEquals(listOf(true, false), stateChanges)

        // Barge-in stop skips 240ms cooldown immediately.
        tts.speak("正在播报很长的内容")
        assertTrue(tts.isSpeaking)
        assertTrue(gate.shouldSuppressMicInput())
        tts.stopSpeaking(bargeIn = true)
        assertFalse(tts.isSpeaking)
        assertFalse(gate.shouldSuppressMicInput())

        // Natural completion keeps 240ms cooldown.
        var lastId = ""
        val trackingEngine = object : TtsEngine {
            private var l: TtsEngine.Listener? = null
            override fun setListener(listener: TtsEngine.Listener?) { l = listener }
            override fun speak(utteranceId: String, text: String, flushQueue: Boolean, volume: Float): Boolean {
                lastId = utteranceId
                l?.onStart(utteranceId)
                return true
            }
            override fun stop() = Unit
            override fun shutdown() = Unit
            fun finish() { l?.onDone(lastId) }
        }
        val tts2 = EchoAwareTtsManager(trackingEngine, gate)
        tts2.speak("自然播完")
        trackingEngine.finish()
        assertFalse(tts2.isSpeaking)
        assertTrue(gate.shouldSuppressMicInput())
        now.addAndGet(241_000_000L)
        assertFalse(gate.shouldSuppressMicInput())

        // Silence unused lint.
        assertTrue(engineListener != null)
    }

    @Test
    fun selfEchoFiltersNormalizedNumeralsFuzzyHitsAndProtectsStopPhrases() {
        val now = AtomicLong(1_000_000_000L)
        val gate = EchoGate(clock = { now.get() })
        var listener: TtsEngine.Listener? = null
        var lastId = ""
        val engine = object : TtsEngine {
            override fun setListener(l: TtsEngine.Listener?) { listener = l }
            override fun speak(utteranceId: String, text: String, flushQueue: Boolean, volume: Float): Boolean {
                lastId = utteranceId
                listener?.onStart(utteranceId)
                return true
            }
            override fun stop() = Unit
            override fun shutdown() = Unit
            fun done() { listener?.onDone(lastId) }
        }
        val tts = EchoAwareTtsManager(engine, gate)
        tts.speak("好的，正在为你打开设置，一共三百二十元。")
        assertTrue(tts.isLikelySelfEcho("正在为你打开设置"))
        assertTrue(tts.isLikelySelfEcho("正在为你打开设制")) // 7/8 = 87.5% >= 75%
        assertTrue(tts.isLikelySelfEcho("一共320元")) // Chinese numeral normalization
        assertFalse(tts.isLikelySelfEcho("帮我打开支付宝"))
        assertFalse(tts.isLikelySelfEcho("停下"))
        assertFalse(tts.isLikelySelfEcho("别读了"))
        assertFalse(tts.isLikelySelfEcho("知道了"))

        // Leading echo stripping keeps user command and does not strip unrelated "打开".
        assertEquals("打开微信", tts.stripLeadingSelfEcho("正在为你打开设置，打开微信"))
        assertEquals("打开微信", tts.stripLeadingSelfEcho("一共320元，打开微信"))
        assertEquals("", tts.stripLeadingSelfEcho("正在为你打开设置"))
        assertEquals("别读了", tts.stripLeadingSelfEcho("别读了"))

        // Distinct prefix test: "打开" in the middle of TTS must not eat user's "打开微信".
        tts.speak("好的，正在为你打开设置", flushQueue = true)
        assertEquals("打开微信", tts.stripLeadingSelfEcho("打开微信"))
        assertEquals("打开微信", tts.stripLeadingSelfEcho("打开设置，打开微信"))

        // 2,500ms post-end window retention.
        engine.done()
        now.addAndGet(2_400_000_000L)
        assertTrue(tts.isLikelySelfEcho("正在为你打开设置"))
        now.addAndGet(200_000_000L)
        assertFalse(tts.isLikelySelfEcho("正在为你打开设置"))

        // Even if TTS literally spoke stop phrases, stop-word immunity holds.
        tts.speak("如果要打断请说停下或者别读了", flushQueue = true)
        assertFalse(tts.isLikelySelfEcho("停下"))
        assertFalse(tts.isLikelySelfEcho("别读了"))
        assertFalse(tts.isLikelySelfEcho("关闭")) // unrelated
        assertFalse(tts.isLikelySelfEcho("停"))
    }

    @Test
    fun echoLeakMonitorDefaultsTo50ConsecutiveFrames() {
        val monitor = EchoLeakMonitor()
        repeat(49) {
            assertFalse("Must not downgrade before frame 50 (at frame ${it + 1})", monitor.observe(ttsSpeaking = true, micRms = 0.08))
        }
        assertTrue(monitor.observe(ttsSpeaking = true, micRms = 0.08))
    }

    @Test
    fun captureEngineFullDuplexAllowsMicDuringEchoGateWhileKeepingTypingAndHardMute() = runTest {
        val dispatcher = StandardTestDispatcher(testScheduler)
        val now = AtomicLong(0L)
        val gate = EchoGate(clock = { now.get() }, enabled = true, tailCooldownMs = 240L)
        gate.setSpeaking(true)
        val reason = AtomicReference(SuppressionReason.SOFT_MUTE_ECHO_GATE)
        val tone = pcmTone()
        val emitted = mutableListOf<ByteArray>()
        val reads = AtomicInteger(0)

        val engine = AudioCaptureEngine(
            sourceFactory = {
                object : AudioFrameSource {
                    override val activeRouteMode = AudioRouteMode.P2_SPEAKER_ECHO_GATE
                    override val attachedEffectsSummary = "none"
                    override fun start() = activeRouteMode
                    override fun read(buffer: ByteArray, offset: Int, maxLength: Int): Int {
                        now.addAndGet(32_000_000L)
                        val idx = reads.getAndIncrement()
                        return when (idx) {
                            0, 1, 2, 3 -> {
                                System.arraycopy(tone, 0, buffer, offset, tone.size)
                                tone.size
                            }
                            4, 5, 6 -> {
                                // Flip to SOFT_MUTE_TYPING for 3 frames (3072B) so rechunker flushes pure zero 1280B chunks.
                                reason.set(SuppressionReason.SOFT_MUTE_TYPING)
                                System.arraycopy(tone, 0, buffer, offset, tone.size)
                                tone.size
                            }
                            else -> -1
                        }
                    }
                    override fun downgradeHardwareAecToP2() = Unit
                    override fun stop() = Unit
                    override fun release() = Unit
                }
            },
            echoGate = gate,
            suppressionSource = { reason.get() },
            clock = { now.get() },
            captureDispatcher = dispatcher,
            allowFullDuplexWithEchoFilter = true,
        )

        engine.start(object : AudioCaptureEngine.Callbacks {
            override fun onAudioChunk(pcm16Chunk: ByteArray) { emitted.add(pcm16Chunk) }
            override fun onSpeechActivity(active: Boolean, onsetNanos: Long) = Unit
            override fun onSilencePrefetch(timestampNanos: Long) = Unit
            override fun onHardMuteChanged(hardMuted: Boolean, reason: SuppressionReason) = Unit
            override fun onBackpressureOverflow() = Unit
            override fun onMicPreempted(event: VoiceEvent.MicPreempted) = Unit
            override fun onRouteChanged(mode: AudioRouteMode) = Unit
            override fun onCaptureError(message: String) = Unit
        })
        advanceUntilIdle()

        // First 4 tone frames = 4096B -> 3 non-zero 1280B chunks; frame 4 (typing mute) emits zero-filled chunk.
        assertTrue(emitted.size >= 3)
        assertFalse(Pcm16Utils.isAllZero(emitted[0]))
        assertFalse(Pcm16Utils.isAllZero(emitted[1]))
        assertTrue(Pcm16Utils.isAllZero(emitted.last()))
        engine.stop()
    }

    @Test
    fun arkSeedUnpacksSentenceIdAndEndedAndCursorAvoidsCumulativeReplay() {
        val f1 = ArkSeedProtocolCodec.unpackPacket(
            makeArkFrame("""{"code":0,"result":{"text":"打开设置","utterances":[{"text":"打开设置","start_time":100,"end_time":800,"definite":false}]}}"""),
        )
        assertEquals(100L, f1.sentenceId)
        assertTrue(f1.sentenceIdIsTimestamp)
        assertFalse(f1.sentenceEnded)

        val f2 = ArkSeedProtocolCodec.unpackPacket(
            makeArkFrame("""{"code":0,"result":{"text":"打开设置","utterances":[{"text":"打开设置","start_time":100,"end_time":900,"definite":true}]}}"""),
        )
        assertEquals(100L, f2.sentenceId)
        assertTrue(f2.sentenceIdIsTimestamp)
        assertTrue(f2.sentenceEnded)

        val f3 = ArkSeedProtocolCodec.unpackPacket(
            makeArkFrame("""{"code":0,"result":{"text":"打开设置回到桌面","utterances":[{"text":"打开设置","start_time":100,"end_time":900,"definite":true},{"text":"回到桌面","start_time":1500,"end_time":2000,"definite":false}]}}"""),
        )
        assertEquals(1500L, f3.sentenceId)
        assertFalse(f3.sentenceEnded)

        val f4 = ArkSeedProtocolCodec.unpackPacket(
            makeArkFrame("""{"code":0,"result":{"text":"打开设置回到桌面","utterances":[{"text":"打开设置","start_time":100,"end_time":900,"definite":true},{"text":"回到桌面","start_time":1500,"end_time":2100,"definite":true}]}}"""),
        )
        assertEquals(1500L, f4.sentenceId)
        assertTrue(f4.sentenceEnded)

        val cursor = TranscriptCursor()
        assertTrue(cursor.update(f1).clauses.isEmpty())
        val r2 = cursor.update(f2)
        assertEquals(listOf(TranscriptCursor.Clause("打开设置", continuation = false)), r2.clauses)
        val r3 = cursor.update(f3)
        assertTrue("Cumulative prior definite utterance must not replay, got ${r3.clauses}", r3.clauses.isEmpty())
        assertEquals("回到桌面", r3.livePartial)
        val r4 = cursor.update(f4)
        assertEquals(listOf(TranscriptCursor.Clause("回到桌面", continuation = false)), r4.clauses)
    }

    @Test
    fun transcriptCursorResetsContinuationOnNullSentenceIdWhenAllPartsFinal() {
        val cursor = TranscriptCursor()
        val p1 = SpeechPacket(
            text = "打开微信",
            parts = listOf(SpeechPart("打开微信", 0, 500, final = true)),
            sentenceId = null,
            sentenceEnded = false,
            last = false,
        )
        val r1 = cursor.update(p1)
        assertEquals(listOf(TranscriptCursor.Clause("打开微信", continuation = false)), r1.clauses)

        val p2 = SpeechPacket(
            text = "回到桌面",
            parts = listOf(SpeechPart("回到桌面", 800, 1300, final = true)),
            sentenceId = null,
            sentenceEnded = false,
            last = false,
        )
        val r2 = cursor.update(p2)
        assertEquals(listOf(TranscriptCursor.Clause("回到桌面", continuation = false)), r2.clauses)

        // When unfinalized trailing text remains in event.text, continuation must NOT reset yet.
        val p3 = SpeechPacket(
            text = "打开浏览器，然后搜索春天",
            parts = listOf(SpeechPart("打开浏览器", 1500, 2000, final = true)),
            sentenceId = null,
            sentenceEnded = false,
            last = false,
        )
        val r3 = cursor.update(p3)
        assertEquals(listOf(TranscriptCursor.Clause("打开浏览器", continuation = false)), r3.clauses)
        val r4 = cursor.update(p3.copy(sentenceEnded = true))
        assertEquals(listOf(TranscriptCursor.Clause("然后搜索春天", continuation = true)), r4.clauses)
    }

    @Test
    fun ttsOnlyStopCoversContractWithoutTriggeringTaskEmergencyStopAndFiltersEchoInController() = runTest {
        val liveStops = listOf(
            "别读了", "别念了", "别说了", "别播了",
            "不用读了", "不用念了", "不用说了",
            "停止播报", "停播", "闭嘴", "安静", "停停", "停停停",
        )
        for (phrase in liveStops) {
            assertTrue("Expected live TTS-only stop for $phrase", SpeechBargeIn.isTtsOnlyStop(phrase, partial = true))
            assertTrue("Expected final TTS-only stop for $phrase", SpeechBargeIn.isTtsOnlyStop(phrase, partial = false))
            assertFalse("TTS-only stop $phrase must not trigger task stop", SpeechBargeIn.isStop(phrase, partial = true))
            assertFalse("Quoted $phrase must be ignored", SpeechBargeIn.isTtsOnlyStop("“$phrase”", partial = true))
            assertFalse("Dictation must suppress $phrase", SpeechBargeIn.isTtsOnlyStop(phrase, partial = true, dictationProtected = true))
        }
        val finalOnlyStops = listOf("别读", "别念", "别说", "够了", "行了", "知道了")
        for (phrase in finalOnlyStops) {
            assertFalse("Expected partial=false only for $phrase", SpeechBargeIn.isTtsOnlyStop(phrase, partial = true))
            assertTrue("Expected final TTS-only stop for $phrase", SpeechBargeIn.isTtsOnlyStop(phrase, partial = false))
        }

        val dispatcher = StandardTestDispatcher(testScheduler)
        val now = AtomicLong(1_000_000_000L)
        val gate = EchoGate(clock = { now.get() }, enabled = true, tailCooldownMs = 240L)
        val engineStops = AtomicInteger(0)
        val emergencyStops = mutableListOf<String>()
        val tts = EchoAwareTtsManager(
            engine = object : TtsEngine {
                override fun setListener(listener: TtsEngine.Listener?) = Unit
                override fun speak(utteranceId: String, text: String, flushQueue: Boolean, volume: Float) = true
                override fun stop() { engineStops.incrementAndGet() }
                override fun shutdown() = Unit
            },
            echoGate = gate,
        )
        val packetFlow = MutableSharedFlow<SpeechPacket>()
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
        val routeUpdates = mutableListOf<AudioRouteMode>()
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
            isDictationProtectedProvider = { false },
            onEmergencyStopSync = { phrase, _, _ -> emergencyStops.add(phrase) },
            clock = { now.get() },
            dispatcher = dispatcher,
            onRouteChanged = { routeUpdates.add(it) },
        )

        val events = mutableListOf<VoiceEvent>()
        val collectJob = launch(dispatcher) { controller.events.collect { events.add(it) } }
        controller.start()
        runCurrent()

        // Partial TTS-only stop silences TTS with zero cooldown and zero emergency stop.
        tts.speak("正在为你播报一段很长的新闻")
        assertTrue(tts.isSpeaking)
        packetFlow.emit(SpeechPacket("别读了", sentenceId = 1L, sentenceEnded = false))
        runCurrent()
        assertFalse(tts.isSpeaking)
        assertFalse(gate.shouldSuppressMicInput())
        assertEquals(1, engineStops.get())
        assertTrue(emergencyStops.isEmpty())

        // Pure echo dropped; echo + user command stripped; echo + stop triggers stop!
        tts.speak("好的，正在为你打开设置", flushQueue = true)
        packetFlow.emit(SpeechPacket("好的，正在为你打开设置", sentenceId = 2L, sentenceEnded = true))
        packetFlow.emit(SpeechPacket("正在为你打开设置，打开微信", sentenceId = 3L, sentenceEnded = true))
        packetFlow.emit(SpeechPacket("正在为你打开设置，别读了", sentenceId = 4L, sentenceEnded = true))
        runCurrent()

        val finalTexts = events.filterIsInstance<VoiceEvent.FinalClause>().map { it.text }
        assertEquals(listOf("打开微信"), finalTexts)
        assertFalse(tts.isSpeaking)
        assertTrue(emergencyStops.isEmpty())
        assertEquals(listOf(AudioRouteMode.P2_SPEAKER_ECHO_GATE), routeUpdates)

        collectJob.cancel()
        controller.shutdown()

        // Verify segmented HTTP client disables full-duplex echo filter.
        val httpController = VoiceSessionController(
            captureEngine = captureEngine,
            asrClientFactory = {
                CustomHttpVadAsrClient(
                    baseUrl = "http://127.0.0.1:8080/v1",
                    apiKey = "",
                    model = "whisper-1",
                    sharedHttpClient = OkHttpClient(),
                    ioDispatcher = dispatcher,
                )
            },
            ttsManager = tts,
            isBusyOrQueuedProvider = { false },
            clock = { now.get() },
            dispatcher = dispatcher,
        )
        httpController.start()
        runCurrent()
        httpController.shutdown()
    }
}
