package com.aircue.android.voice

import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.emptyFlow
import kotlinx.coroutines.flow.toList
import kotlinx.coroutines.launch
import kotlinx.coroutines.test.StandardTestDispatcher
import kotlinx.coroutines.test.advanceTimeBy
import kotlinx.coroutines.test.advanceUntilIdle
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import okhttp3.Interceptor
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Protocol
import okhttp3.Response
import okhttp3.ResponseBody.Companion.toResponseBody
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicLong
import java.util.concurrent.atomic.AtomicReference
import kotlin.math.roundToInt
import kotlin.math.sin

@OptIn(ExperimentalCoroutinesApi::class)
class VoiceLifecycleAndSegmentationTest {

    private class RecordingTransport : VoiceWebSocketTransport {
        val openCalls = AtomicInteger(0)
        var lastUrl: String? = null
        override val statusCode: Int = 101

        override suspend fun open(
            url: String,
            headers: Map<String, String>,
            listener: VoiceWebSocketTransport.Listener,
        ) {
            openCalls.incrementAndGet()
            lastUrl = url
            listener.onOpen(101)
        }

        override fun sendText(text: String): Boolean = true
        override fun sendBinary(bytes: ByteArray): Boolean = true
        override fun queueSizeBytes(): Long = 0L
        override fun close(code: Int, reason: String) = Unit
    }

    private class RecordingTelemetry : VoiceTelemetrySink {
        val events = mutableListOf<Pair<String, String>>()
        val errors = mutableListOf<Triple<String, Int, String>>()

        override fun recordEvent(stageName: String, detail: String) {
            synchronized(events) { events.add(stageName to detail) }
        }

        override fun recordError(stageName: String, code: Int, message: String) {
            synchronized(errors) { errors.add(Triple(stageName, code, message)) }
        }
    }

    private fun makeTts(stopCounter: AtomicInteger = AtomicInteger(0)): EchoAwareTtsManager {
        val gate = EchoGate(clock = { 1_000_000_000L }, enabled = true)
        val engine = object : TtsEngine {
            override fun setListener(listener: TtsEngine.Listener?) = Unit
            override fun speak(utteranceId: String, text: String, flushQueue: Boolean, volume: Float): Boolean = true
            override fun stop() { stopCounter.incrementAndGet() }
            override fun shutdown() = Unit
        }
        return EchoAwareTtsManager(engine, gate, sanitizer = DefaultVoiceTextSanitizer)
    }

    private fun pcmChunk(durationMs: Int, amplitude: Double, sampleRateHz: Int = 16_000): ByteArray {
        val samples = (sampleRateHz * durationMs) / 1000
        val out = ByteArray(samples * 2)
        for (i in 0 until samples) {
            val s = (sin(2.0 * Math.PI * 440.0 * i / sampleRateHz) * amplitude * 32767.0)
                .roundToInt()
                .coerceIn(-32768, 32767)
            out[i * 2] = (s and 0xFF).toByte()
            out[i * 2 + 1] = ((s ushr 8) and 0xFF).toByte()
        }
        return out
    }

    private fun countingHttpClient(
        requestCount: AtomicInteger,
        bodySizes: MutableList<Long> = mutableListOf(),
        firstRequestLatch: CountDownLatch? = null,
    ): OkHttpClient = OkHttpClient.Builder()
        .addInterceptor(Interceptor { chain ->
            val req = chain.request()
            requestCount.incrementAndGet()
            val len = req.body?.contentLength() ?: -1L
            synchronized(bodySizes) { bodySizes.add(len) }
            firstRequestLatch?.countDown()
            Response.Builder()
                .request(req)
                .protocol(Protocol.HTTP_1_1)
                .code(200)
                .message("OK")
                .body("""{"text":"收到"}""".toResponseBody("application/json".toMediaType()))
                .build()
        })
        .build()

    private fun awaitOkHttpIdle(client: OkHttpClient) {
        val deadline = System.nanoTime() + TimeUnit.SECONDS.toNanos(5)
        while ((client.dispatcher.runningCallsCount() > 0 || client.dispatcher.queuedCallsCount() > 0) &&
            System.nanoTime() < deadline
        ) {
            Thread.sleep(5)
        }
    }

    // region P0-1

    @Test
    fun arkSeedRejectsUnexpectedHostsSchemesAndPortsWithoutOpeningSocket() = runTest {
        val badEndpoints = listOf(
            "wss://evil.example.com/api/v3/plan/sauc/bigmodel_async",
            "wss://openspeech.bytedance.com.evil.com/api/v3/plan/sauc/bigmodel_async",
            "wss://fakeopenspeech.bytedance.com/api/v3/plan/sauc/bigmodel_async",
            "ws://openspeech.bytedance.com/api/v3/plan/sauc/bigmodel_async",
            "wss://openspeech.bytedance.com:8443/api/v3/plan/sauc/bigmodel_async",
            "https://openspeech.bytedance.com/api/v3/plan/sauc/bigmodel_async",
        )
        for (bad in badEndpoints) {
            val transport = RecordingTransport()
            try {
                val client = ArkSeedAsrWsClient(
                    apiKey = "ark-secret-12345",
                    transport = transport,
                    endpoint = bad,
                )
                client.connect()
                fail("Expected AsrProtocolException for $bad")
            } catch (_: AsrProtocolException) {
                assertEquals("Must never open transport for $bad", 0, transport.openCalls.get())
            }
        }

        val okTransport = RecordingTransport()
        val okClient = ArkSeedAsrWsClient(
            apiKey = "ark-secret-12345",
            transport = okTransport,
            endpoint = ArkSeedProtocolCodec.ENDPOINT,
        )
        okClient.connect()
        assertEquals(1, okTransport.openCalls.get())
        assertEquals(ArkSeedProtocolCodec.ENDPOINT, okTransport.lastUrl)
        okClient.close()
    }

    @Test
    fun customRealtimeWsEnforcesOverrideUrlMatchesBaseOrigin() = runTest {
        val badOverrides = listOf(
            "https://api.openai.com/v1" to "wss://evil.example.com/v1/realtime",
            "https://api.openai.com/v1" to "wss://api.openai.com:8443/v1/realtime",
            "https://api.openai.com/v1" to "ws://api.openai.com/v1/realtime",
            "http://127.0.0.1:8000/v1" to "ws://127.0.0.1:9000/realtime",
            "http://127.0.0.1:8000/v1" to "wss://127.0.0.1:8000/realtime",
        )
        for ((base, override) in badOverrides) {
            val transport = RecordingTransport()
            try {
                val client = CustomRealtimeWsAsrClient(
                    baseUrl = base,
                    apiKey = "sk-test-12345",
                    model = "gpt-realtime",
                    transport = transport,
                    overrideUrl = override,
                )
                client.connect()
                fail("Expected AsrProtocolException for base=$base override=$override")
            } catch (_: AsrProtocolException) {
                assertEquals(0, transport.openCalls.get())
            }
        }

        val okPairs = listOf(
            "https://api.openai.com/v1" to "wss://api.openai.com:443/v1/realtime?model=gpt-realtime",
            "http://127.0.0.1:8000/v1" to "ws://127.0.0.1:8000/custom/realtime",
        )
        for ((base, override) in okPairs) {
            val transport = RecordingTransport()
            val client = CustomRealtimeWsAsrClient(
                baseUrl = base,
                apiKey = "sk-test-12345",
                model = "gpt-realtime",
                transport = transport,
                overrideUrl = override,
            )
            client.connect()
            assertEquals(1, transport.openCalls.get())
            assertEquals(override, transport.lastUrl)
            client.close()
        }
    }

    // endregion

    // region P0-3

    @Test
    fun initFailureNeverStartsCaptureEngineAndRequestsFatalStop() = runTest {
        val dispatcher = StandardTestDispatcher(testScheduler)
        val sourceStarts = AtomicInteger(0)
        val fatalReasons = mutableListOf<String>()
        val engine = AudioCaptureEngine(
            sourceFactory = {
                object : AudioFrameSource {
                    override val activeRouteMode = AudioRouteMode.P2_SPEAKER_ECHO_GATE
                    override val attachedEffectsSummary = "none"
                    override fun start(): AudioRouteMode {
                        sourceStarts.incrementAndGet()
                        return activeRouteMode
                    }
                    override fun read(buffer: ByteArray, offset: Int, maxLength: Int): Int = -1
                    override fun downgradeHardwareAecToP2() = Unit
                    override fun stop() = Unit
                    override fun release() = Unit
                }
            },
            echoGate = EchoGate(clock = { 0L }),
            clock = { 0L },
            captureDispatcher = dispatcher,
        )
        val controller = VoiceSessionController(
            captureEngine = engine,
            asrClientFactory = { throw AsrProtocolException("缺少 API Key") },
            ttsManager = makeTts(),
            isBusyOrQueuedProvider = { false },
            clock = { 0L },
            dispatcher = dispatcher,
            onFatalStopRequested = { reason -> fatalReasons.add(reason) },
        )

        controller.start()
        advanceUntilIdle()

        assertEquals(0, sourceStarts.get())
        assertFalse(engine.isRunning)
        assertFalse(controller.isRecording)
        assertEquals(1, fatalReasons.size)
        assertTrue(fatalReasons.first().contains("缺少 API Key"))
        controller.shutdown()
    }

    @Test
    fun exhaustedMicPreemptionBreaksImmediatelyReleasesMicUploadsNoNonZeroFramesAndStopsSession() = runTest {
        val dispatcher = StandardTestDispatcher(testScheduler)
        val now = AtomicLong(0L)
        val releases = AtomicInteger(0)
        val pushedChunks = AtomicInteger(0)
        val fatalReasons = mutableListOf<String>()
        val readIndex = AtomicInteger(0)
        val nonZeroFrame = pcmChunk(durationMs = 32, amplitude = 0.5)
        assertEquals(1024, nonZeroFrame.size)

        val engine = AudioCaptureEngine(
            sourceFactory = {
                object : AudioFrameSource {
                    override val activeRouteMode = AudioRouteMode.P2_SPEAKER_ECHO_GATE
                    override val attachedEffectsSummary = "none"
                    override fun start() = activeRouteMode
                    override fun read(buffer: ByteArray, offset: Int, maxLength: Int): Int {
                        now.addAndGet(32_000_000L)
                        val idx = readIndex.getAndIncrement()
                        return if (idx < 10) {
                            // Zero frames trigger Exhausted on read #2 (threshold=2, maxReopens=0).
                            buffer.fill(0, offset, offset + 1024)
                            1024
                        } else {
                            // Must NEVER be reached after Exhausted!
                            System.arraycopy(nonZeroFrame, 0, buffer, offset, nonZeroFrame.size)
                            nonZeroFrame.size
                        }
                    }
                    override fun downgradeHardwareAecToP2() = Unit
                    override fun stop() = Unit
                    override fun release() { releases.incrementAndGet() }
                }
            },
            echoGate = EchoGate(clock = { now.get() }),
            clock = { now.get() },
            config = VoiceConfig(
                zeroFrameHijackThreshold = 2,
                zeroFrameReopenBackoffMs = listOf(100L),
                maxZeroFrameReopens = 0,
            ),
            captureDispatcher = dispatcher,
        )
        val fakeClient = object : StreamingAsrClient {
            override val statusCode: Int = 101
            override val silentRotateMs: Long = 0L
            override val events: Flow<SpeechPacket> = emptyFlow()
            override suspend fun connect() = Unit
            override suspend fun pushAudio(pcm16: ByteArray, last: Boolean) {
                if (pcm16.isNotEmpty() && !Pcm16Utils.isAllZero(pcm16)) {
                    pushedChunks.incrementAndGet()
                }
            }
            override fun close() = Unit
        }
        val controller = VoiceSessionController(
            captureEngine = engine,
            asrClientFactory = { fakeClient },
            ttsManager = makeTts(),
            isBusyOrQueuedProvider = { false },
            clock = { now.get() },
            config = VoiceConfig(
                zeroFrameHijackThreshold = 2,
                zeroFrameReopenBackoffMs = listOf(100L),
                maxZeroFrameReopens = 0,
            ),
            dispatcher = dispatcher,
            onFatalStopRequested = { fatalReasons.add(it) },
        )

        controller.start()
        advanceUntilIdle()

        assertEquals(2, readIndex.get())
        assertEquals(0, pushedChunks.get())
        assertTrue(releases.get() >= 1)
        assertFalse(engine.isRunning)
        assertFalse(controller.isRecording)
        assertEquals(1, fatalReasons.size)
        controller.shutdown()
    }

    @Test
    fun systemSpeechRecognizerSkipsCaptureEngineAndMaintainsAsrLifecycle() = runTest {
        val dispatcher = StandardTestDispatcher(testScheduler)
        val sourceStarts = AtomicInteger(0)
        val connected = AtomicInteger(0)
        val finishSent = AtomicBoolean(false)
        val closed = AtomicInteger(0)

        val engine = AudioCaptureEngine(
            sourceFactory = {
                object : AudioFrameSource {
                    override val activeRouteMode = AudioRouteMode.P2_SPEAKER_ECHO_GATE
                    override val attachedEffectsSummary = "none"
                    override fun start(): AudioRouteMode {
                        sourceStarts.incrementAndGet()
                        return activeRouteMode
                    }
                    override fun read(buffer: ByteArray, offset: Int, maxLength: Int): Int = -1
                    override fun downgradeHardwareAecToP2() = Unit
                    override fun stop() = Unit
                    override fun release() = Unit
                }
            },
            echoGate = EchoGate(clock = { 0L }),
            clock = { 0L },
            captureDispatcher = dispatcher,
        )
        val fakeEvents = MutableSharedFlow<SpeechPacket>()
        val fakeClient = object : StreamingAsrClient {
            override val statusCode: Int = 0
            override val silentRotateMs: Long = 0L
            override val events: Flow<SpeechPacket> = fakeEvents
            override suspend fun connect() { connected.incrementAndGet() }
            override suspend fun pushAudio(pcm16: ByteArray, last: Boolean) {
                if (last) finishSent.set(true)
            }
            override fun close() { closed.incrementAndGet() }
        }
        val controller = VoiceSessionController(
            captureEngine = engine,
            asrClientFactory = { fakeClient },
            ttsManager = makeTts(),
            isBusyOrQueuedProvider = { false },
            clock = { 0L },
            dispatcher = dispatcher,
            usesSystemSpeechRecognizer = { true },
        )

        controller.start()
        runCurrent()
        assertEquals(0, sourceStarts.get())
        assertEquals(1, connected.get())
        assertTrue(controller.isRecording)

        val finished = AtomicBoolean(false)
        controller.finishUtterance { finished.set(true) }
        runCurrent()
        assertTrue(finishSent.get())
        advanceTimeBy(2_100L)
        runCurrent()
        assertTrue(finished.get())
        assertTrue(closed.get() >= 1)
        assertFalse(controller.isRecording)
        assertEquals(0, sourceStarts.get())
        controller.shutdown()
    }

    // endregion

    // region P1-5

    @Test
    fun partialEmergencyStopDoesNotEmitDuplicateZeroMsTelemetryEvent() = runTest {
        val dispatcher = StandardTestDispatcher(testScheduler)
        val telemetry = RecordingTelemetry()
        val ttsStops = AtomicInteger(0)
        val syncStops = mutableListOf<String>()
        val engine = AudioCaptureEngine(
            sourceFactory = {
                object : AudioFrameSource {
                    override val activeRouteMode = AudioRouteMode.P2_SPEAKER_ECHO_GATE
                    override val attachedEffectsSummary = "none"
                    override fun start() = activeRouteMode
                    override fun read(buffer: ByteArray, offset: Int, maxLength: Int): Int = -1
                    override fun downgradeHardwareAecToP2() = Unit
                    override fun stop() = Unit
                    override fun release() = Unit
                }
            },
            echoGate = EchoGate(clock = { 0L }),
            clock = { 0L },
            captureDispatcher = dispatcher,
        )
        val controller = VoiceSessionController(
            captureEngine = engine,
            asrClientFactory = { error("not used") },
            ttsManager = makeTts(ttsStops),
            isBusyOrQueuedProvider = { true },
            isDictationProtectedProvider = { false },
            onEmergencyStopSync = { phrase, _, _ -> syncStops.add(phrase) },
            clock = { 123_000_000L },
            telemetry = telemetry,
            dispatcher = dispatcher,
        )

        controller.transcriptProcessor.process(
            packet = SpeechPacket(text = "停下", sentenceId = 1L, sentenceEnded = false),
            settled = false,
            onsetNanos = 100_000_000L,
            timestampNanos = 123_000_000L,
        )

        assertEquals(1, ttsStops.get())
        assertEquals(listOf("停下"), syncStops)
        assertFalse(telemetry.events.any { it.first == "t3.barge_in_stop" })
        controller.shutdown()
    }

    // endregion

    // region Perf-2

    @Test
    fun customHttpVadUploadsShortStrongCommandWithPause() = runTest {
        val dispatcher = StandardTestDispatcher(testScheduler)
        val requests = AtomicInteger(0)
        val bodySizes = mutableListOf<Long>()
        val latch = CountDownLatch(1)
        val httpClient = countingHttpClient(requests, bodySizes, latch)
        val client = CustomHttpVadAsrClient(
            baseUrl = "http://127.0.0.1:8080/v1",
            apiKey = "",
            model = "whisper-1",
            sharedHttpClient = httpClient,
            ioDispatcher = dispatcher,
        )
        val strong = pcmChunk(durationMs = 40, amplitude = 0.25)
        val silence = ByteArray(1280)

        // 240ms strong speech (6 x 40ms) + 400ms silence (10 x 40ms) -> 1 request.
        repeat(6) { client.pushAudio(strong, last = false) }
        repeat(10) { client.pushAudio(silence, last = false) }
        advanceUntilIdle()
        assertTrue("Timed out waiting for upload request", latch.await(5, TimeUnit.SECONDS))
        awaitOkHttpIdle(httpClient)

        assertEquals(1, requests.get())
        assertTrue(bodySizes.first() > 44L)
        client.close()
    }

    @Test
    fun customHttpVadDiscardsShortNoiseAndResetsState() = runTest {
        val dispatcher = StandardTestDispatcher(testScheduler)
        val requests = AtomicInteger(0)
        val httpClient = countingHttpClient(requests)
        val client = CustomHttpVadAsrClient(
            baseUrl = "http://127.0.0.1:8080/v1",
            apiKey = "",
            model = "whisper-1",
            sharedHttpClient = httpClient,
            ioDispatcher = dispatcher,
        )
        val strongNoise = pcmChunk(durationMs = 40, amplitude = 0.30)
        val silence = ByteArray(1280)

        // 80ms noise + 600ms silence -> 0 requests and full reset.
        repeat(2) { client.pushAudio(strongNoise, last = false) }
        repeat(15) { client.pushAudio(silence, last = false) }
        advanceUntilIdle()
        awaitOkHttpIdle(httpClient)

        assertEquals(0, requests.get())
        assertFalse(client.isInSpeech)
        assertEquals(0, client.bufferedAudioBytes)
        client.close()
    }

    @Test
    fun customHttpVadSplitsContinuousSpeechAndKeepsBufferBounded() = runTest {
        val dispatcher = StandardTestDispatcher(testScheduler)
        val requests = AtomicInteger(0)
        val latch = CountDownLatch(1)
        val httpClient = countingHttpClient(requests, firstRequestLatch = latch)
        val client = CustomHttpVadAsrClient(
            baseUrl = "http://127.0.0.1:8080/v1",
            apiKey = "",
            model = "whisper-1",
            sharedHttpClient = httpClient,
            ioDispatcher = dispatcher,
        )
        val strong = pcmChunk(durationMs = 40, amplitude = 0.25)
        var maxBuffered = 0
        var overlapAfterSplit = -1

        // 10,400ms continuous speech (260 x 40ms) -> >= 1 request before last=true, bounded buffer.
        repeat(260) { idx ->
            client.pushAudio(strong, last = false)
            val buf = client.bufferedAudioBytes
            maxBuffered = maxOf(maxBuffered, buf)
            if (idx == 149) overlapAfterSplit = buf // 150th chunk = 6,000ms
        }
        advanceUntilIdle()
        assertTrue("Timed out waiting for mid-speech upload", latch.await(5, TimeUnit.SECONDS))
        awaitOkHttpIdle(httpClient)

        assertTrue("Expected at least 1 mid-speech upload, got ${requests.get()}", requests.get() >= 1)
        assertTrue("Expected active buffer < 256000 bytes, got $maxBuffered", maxBuffered < 256_000)
        assertEquals("Expected 240ms overlap (7680B) retained after split", 7_680, overlapAfterSplit)
        assertTrue(client.isInSpeech)
        client.close()
    }

    @Test
    fun customHttpVadDiscardsWeakShortSoundBelowPeakRmsThreshold() = runTest {
        val dispatcher = StandardTestDispatcher(testScheduler)
        val requests = AtomicInteger(0)
        val httpClient = countingHttpClient(requests)
        val client = CustomHttpVadAsrClient(
            baseUrl = "http://127.0.0.1:8080/v1",
            apiKey = "",
            model = "whisper-1",
            sharedHttpClient = httpClient,
            ioDispatcher = dispatcher,
        )
        // Sine amplitude 0.023 -> RMS ~0.016 (above voiced 0.013, below shortCommand peakRms 0.022).
        val weak = pcmChunk(durationMs = 40, amplitude = 0.023)
        val silence = ByteArray(1280)

        repeat(4) { client.pushAudio(weak, last = false) } // 160ms
        repeat(15) { client.pushAudio(silence, last = false) } // 600ms
        advanceUntilIdle()
        awaitOkHttpIdle(httpClient)

        assertEquals(0, requests.get())
        assertFalse(client.isInSpeech)
        assertEquals(0, client.bufferedAudioBytes)
        client.close()
    }

    // endregion

    // region Perf-3

    @Test
    fun queueOverflowRespectsHandshakeGraceAndTriggersBoundedReconnectAfterConnect() = runTest {
        val dispatcher = StandardTestDispatcher(testScheduler)
        val telemetry = RecordingTelemetry()
        val connectGate = CompletableDeferred<Unit>()
        val pushGate = CompletableDeferred<Unit>()
        val clientCreates = AtomicInteger(0)
        val chunkQueue = java.util.concurrent.ConcurrentLinkedQueue<ByteArray>()
        val controlledEngine = AudioCaptureEngine(
            sourceFactory = {
                object : AudioFrameSource {
                    override val activeRouteMode = AudioRouteMode.P2_SPEAKER_ECHO_GATE
                    override val attachedEffectsSummary = "none"
                    override fun start() = activeRouteMode
                    override fun read(buffer: ByteArray, offset: Int, maxLength: Int): Int {
                        val next = chunkQueue.poll() ?: return 0
                        System.arraycopy(next, 0, buffer, offset, minOf(next.size, maxLength))
                        return minOf(next.size, maxLength)
                    }
                    override fun downgradeHardwareAecToP2() = Unit
                    override fun stop() = Unit
                    override fun release() = Unit
                }
            },
            echoGate = EchoGate(clock = { 0L }),
            clock = { 0L },
            captureDispatcher = dispatcher,
        )
        val controller = VoiceSessionController(
            captureEngine = controlledEngine,
            asrClientFactory = {
                val id = clientCreates.incrementAndGet()
                val streamEvents = MutableSharedFlow<SpeechPacket>()
                object : StreamingAsrClient {
                    override val statusCode: Int = 101
                    override val silentRotateMs: Long = 0L
                    override val events: Flow<SpeechPacket> = streamEvents
                    override suspend fun connect() {
                        if (id == 1) connectGate.await()
                    }
                    override suspend fun pushAudio(pcm16: ByteArray, last: Boolean) {
                        if (id == 1) pushGate.await()
                    }
                    override fun close() = Unit
                }
            },
            ttsManager = makeTts(),
            isBusyOrQueuedProvider = { false },
            clock = { 0L },
            telemetry = telemetry,
            config = VoiceConfig(maxBackpressureChunks = 64),
            dispatcher = dispatcher,
        )

        controller.start()
        runCurrent()
        assertEquals(1, clientCreates.get())

        // Handshake grace: push 90 frames (1024B -> 72 chunks of 1280B > 64) BEFORE connect completes.
        val sample = pcmChunk(durationMs = 32, amplitude = 0.2)
        repeat(105) { chunkQueue.add(sample) } // 105 * 1024B = 107,520B -> 84 chunks of 1280B
        advanceTimeBy(100L)
        runCurrent()
        assertTrue(telemetry.events.none { it.second.startsWith("audio_backpressure_drop_") })
        assertEquals(1, clientCreates.get())

        // Now complete connect(), while pushAudio remains stalled on pushGate.
        connectGate.complete(Unit)
        runCurrent()

        // Push 105 more frames -> 84 chunks pushed while stalled on chunk #1 -> >15 consecutive drops!
        repeat(105) { chunkQueue.add(sample) }
        advanceTimeBy(100L)
        runCurrent()

        assertTrue(
            "Expected droppedAudioChunks >= 15, got ${controller.droppedAudioChunks}",
            controller.droppedAudioChunks >= 15L,
        )
        assertTrue(
            "Expected backpressure telemetry warning, got ${telemetry.events}",
            telemetry.events.any { it.first == "t2.asr_partial" && it.second.startsWith("audio_backpressure_drop_") },
        )

        // Advance past first reconnect backoff (400ms) -> bounded reconnect creates client #2.
        advanceTimeBy(500L)
        runCurrent()
        assertTrue("Expected reconnect to create client #2, got ${clientCreates.get()}", clientCreates.get() >= 2)
        controller.shutdown()
    }

    // endregion

    // region Round 2: ADV-C05

    @Test
    fun endpointValidatorRejectsRawUserInfoAtAuthorityFragmentAndTrailingDot() {
        val badUrls = listOf(
            "https://user:pass@api.example.com/v1",
            "https://@api.example.com/v1",
            "https://%75ser@api.example.com/v1",
            "wss://openspeech.bytedance.com/api/v3/plan/sauc/bigmodel_async#frag",
            "wss://openspeech.bytedance.com/api/v3/plan/sauc/bigmodel_async#",
            "wss://openspeech.bytedance.com./api/v3/plan/sauc/bigmodel_async",
            "http://127.0.0.1.:8000/v1",
            "https://localhost.:8000/v1",
        )
        for (bad in badUrls) {
            try {
                AsrEndpointValidator.parseAndValidate(bad, setOf("http", "https", "ws", "wss"))
                fail("Expected AsrProtocolException for $bad")
            } catch (_: AsrProtocolException) {
                // expected
            }
        }
        assertTrue(AsrEndpointValidator.isLocalHost("LocalHost."))
        assertTrue(AsrEndpointValidator.isLocalHost("127.0.0.1."))

        val transport = RecordingTransport()
        try {
            ArkSeedAsrWsClient(
                apiKey = "ark-secret-12345",
                transport = transport,
                endpoint = "wss://openspeech.bytedance.com./api/v3/plan/sauc/bigmodel_async",
            )
            fail("Expected AsrProtocolException for trailing-dot ArkSeed host")
        } catch (_: AsrProtocolException) {
            assertEquals(0, transport.openCalls.get())
        }
    }

    // endregion

    // region Round 2: N-R1-02

    @Test
    fun setExternalHardMutedDestroysAndReconnectsSystemRecognizer() = runTest {
        val dispatcher = StandardTestDispatcher(testScheduler)
        val sourceStarts = AtomicInteger(0)
        val connects = AtomicInteger(0)
        val closes = AtomicInteger(0)

        val engine = AudioCaptureEngine(
            sourceFactory = {
                object : AudioFrameSource {
                    override val activeRouteMode = AudioRouteMode.P2_SPEAKER_ECHO_GATE
                    override val attachedEffectsSummary = "none"
                    override fun start(): AudioRouteMode {
                        sourceStarts.incrementAndGet()
                        return activeRouteMode
                    }
                    override fun read(buffer: ByteArray, offset: Int, maxLength: Int): Int = -1
                    override fun downgradeHardwareAecToP2() = Unit
                    override fun stop() = Unit
                    override fun release() = Unit
                }
            },
            echoGate = EchoGate(clock = { 0L }),
            clock = { 0L },
            captureDispatcher = dispatcher,
        )
        val controller = VoiceSessionController(
            captureEngine = engine,
            asrClientFactory = {
                val streamEvents = MutableSharedFlow<SpeechPacket>()
                object : StreamingAsrClient {
                    override val statusCode: Int = 0
                    override val silentRotateMs: Long = 0L
                    override val events: Flow<SpeechPacket> = streamEvents
                    override suspend fun connect() { connects.incrementAndGet() }
                    override suspend fun pushAudio(pcm16: ByteArray, last: Boolean) = Unit
                    override fun close() { closes.incrementAndGet() }
                }
            },
            ttsManager = makeTts(),
            isBusyOrQueuedProvider = { false },
            clock = { 0L },
            dispatcher = dispatcher,
            usesSystemSpeechRecognizer = { true },
        )

        controller.start()
        runCurrent()
        assertEquals(0, sourceStarts.get())
        assertEquals(1, connects.get())
        assertEquals(0, closes.get())
        assertTrue(controller.isRecording)

        controller.setExternalHardMuted(true, SuppressionReason.HARD_MUTE_SENSITIVE_APP)
        runCurrent()
        assertEquals(1, closes.get())
        assertTrue(controller.isRecording)

        controller.setExternalHardMuted(false, SuppressionReason.NONE)
        runCurrent()
        assertEquals(2, connects.get())
        assertTrue(controller.isRecording)

        controller.cancel()
        runCurrent()
        assertEquals(2, closes.get())
        assertFalse(controller.isRecording)

        // Unmuting after cancel must not reopen a stopped session.
        controller.setExternalHardMuted(false, SuppressionReason.NONE)
        runCurrent()
        assertEquals(2, connects.get())
        assertEquals(0, sourceStarts.get())
        controller.shutdown()
    }

    // endregion

    // region Round 2: N-R1-05 & N-R1-06

    @Test
    fun slowConsumerDoesNotFalselyResetConsecutiveDropsBeforeTenCleanSends() = runTest {
        val dispatcher = StandardTestDispatcher(testScheduler)
        val telemetry = RecordingTelemetry()
        val clientCreates = AtomicInteger(0)
        val pushCallCount = AtomicInteger(0)
        val pushGates = listOf(CompletableDeferred<Unit>(), CompletableDeferred<Unit>(), CompletableDeferred<Unit>())
        val chunkQueue = java.util.concurrent.ConcurrentLinkedQueue<ByteArray>()

        val controlledEngine = AudioCaptureEngine(
            sourceFactory = {
                object : AudioFrameSource {
                    override val activeRouteMode = AudioRouteMode.P2_SPEAKER_ECHO_GATE
                    override val attachedEffectsSummary = "none"
                    override fun start() = activeRouteMode
                    override fun read(buffer: ByteArray, offset: Int, maxLength: Int): Int {
                        val next = chunkQueue.poll() ?: return 0
                        System.arraycopy(next, 0, buffer, offset, minOf(next.size, maxLength))
                        return minOf(next.size, maxLength)
                    }
                    override fun downgradeHardwareAecToP2() = Unit
                    override fun stop() = Unit
                    override fun release() = Unit
                }
            },
            echoGate = EchoGate(clock = { 0L }),
            clock = { 0L },
            captureDispatcher = dispatcher,
        )
        val controller = VoiceSessionController(
            captureEngine = controlledEngine,
            asrClientFactory = {
                val id = clientCreates.incrementAndGet()
                val streamEvents = MutableSharedFlow<SpeechPacket>()
                object : StreamingAsrClient {
                    override val statusCode: Int = 101
                    override val silentRotateMs: Long = 0L
                    override val events: Flow<SpeechPacket> = streamEvents
                    override suspend fun connect() = Unit
                    override suspend fun pushAudio(pcm16: ByteArray, last: Boolean) {
                        if (id == 1) {
                            val idx = pushCallCount.getAndIncrement()
                            if (idx < pushGates.size) pushGates[idx].await()
                        }
                    }
                    override fun close() = Unit
                }
            },
            ttsManager = makeTts(),
            isBusyOrQueuedProvider = { false },
            clock = { 0L },
            telemetry = telemetry,
            config = VoiceConfig(maxBackpressureChunks = 64),
            dispatcher = dispatcher,
        )

        controller.start()
        runCurrent()
        val sample = pcmChunk(durationMs = 32, amplitude = 0.2)

        // 88 * 1024B = 90,112B -> 70 chunks (512B leftover): 1 consumed, 64 buffered, 5 dropped.
        repeat(88) { chunkQueue.add(sample) }
        advanceTimeBy(10L)
        runCurrent()
        assertEquals(5L, controller.droppedAudioChunks)
        assertTrue(telemetry.events.none { it.second.startsWith("audio_backpressure_drop_") })

        // Release push #0 (1 clean send < 10 streak, then stall on push #1).
        pushGates[0].complete(Unit)
        runCurrent()
        // 512B + 8 * 1024B = 8,704B -> 6 chunks (1024B leftover): 1 fills slot 64, 5 dropped (total 10).
        repeat(8) { chunkQueue.add(sample) }
        advanceTimeBy(10L)
        runCurrent()
        assertEquals(10L, controller.droppedAudioChunks)
        assertTrue(telemetry.events.none { it.second.startsWith("audio_backpressure_drop_") })

        // Release push #1 (stall on push #2). Must NOT have falsely reset consecutive drops!
        pushGates[1].complete(Unit)
        runCurrent()
        // 1024B + 8 * 1024B = 9,216B -> 7 chunks (256B leftover): 1 fills slot 64, 6 dropped (total 16 >= 15!).
        repeat(8) { chunkQueue.add(sample) }
        advanceTimeBy(10L)
        runCurrent()

        assertTrue("Expected total drops >= 15, got ${controller.droppedAudioChunks}", controller.droppedAudioChunks >= 15L)
        assertTrue(
            "Expected backpressure warning despite interspersed clean sends, got ${telemetry.events}",
            telemetry.events.any { it.first == "t2.asr_partial" && it.second.startsWith("audio_backpressure_drop_") },
        )
        advanceTimeBy(500L)
        runCurrent()
        assertTrue("Expected reconnect to create client #2, got ${clientCreates.get()}", clientCreates.get() >= 2)
        controller.shutdown()
    }

    @Test
    fun exhaustedMicPreemptionReleasesSourceBeforeCallback() = runTest {
        val dispatcher = StandardTestDispatcher(testScheduler)
        val now = AtomicLong(0L)
        val releases = AtomicInteger(0)
        val releasesAtFatalCallback = AtomicInteger(-1)
        val readIndex = AtomicInteger(0)

        val engine = AudioCaptureEngine(
            sourceFactory = {
                object : AudioFrameSource {
                    override val activeRouteMode = AudioRouteMode.P2_SPEAKER_ECHO_GATE
                    override val attachedEffectsSummary = "none"
                    override fun start() = activeRouteMode
                    override fun read(buffer: ByteArray, offset: Int, maxLength: Int): Int {
                        now.addAndGet(32_000_000L)
                        readIndex.incrementAndGet()
                        buffer.fill(0, offset, offset + 1024)
                        return 1024
                    }
                    override fun downgradeHardwareAecToP2() = Unit
                    override fun stop() = Unit
                    override fun release() { releases.incrementAndGet() }
                }
            },
            echoGate = EchoGate(clock = { now.get() }),
            clock = { now.get() },
            config = VoiceConfig(zeroFrameHijackThreshold = 2, maxZeroFrameReopens = 0),
            captureDispatcher = dispatcher,
        )
        val controller = VoiceSessionController(
            captureEngine = engine,
            asrClientFactory = {
                object : StreamingAsrClient {
                    override val statusCode: Int = 101
                    override val silentRotateMs: Long = 0L
                    override val events: Flow<SpeechPacket> = emptyFlow()
                    override suspend fun connect() = Unit
                    override suspend fun pushAudio(pcm16: ByteArray, last: Boolean) = Unit
                    override fun close() = Unit
                }
            },
            ttsManager = makeTts(),
            isBusyOrQueuedProvider = { false },
            clock = { now.get() },
            config = VoiceConfig(zeroFrameHijackThreshold = 2, maxZeroFrameReopens = 0),
            dispatcher = dispatcher,
            onFatalStopRequested = {
                releasesAtFatalCallback.set(releases.get())
            },
        )

        controller.start()
        advanceUntilIdle()

        assertEquals(1, releasesAtFatalCallback.get())
        assertEquals(1, releases.get())
        assertEquals(2, readIndex.get())
        controller.shutdown()
    }

    // endregion

    // region Round 2: N-R1-04 & ADV-C03

    @Test
    fun customHttpVadEmitsOutOfOrderSegmentsInOrderAndNeverDropsLast() = runTest {
        val dispatcher = StandardTestDispatcher(testScheduler)
        val releaseFirst = CountDownLatch(1)
        val firstEntered = CountDownLatch(1)
        val secondFinished = CountDownLatch(1)

        val httpClient = OkHttpClient.Builder()
            .addInterceptor(Interceptor { chain ->
                val len = chain.request().body?.contentLength() ?: 0L
                // Segment #1 is shorter (~22KB) than Segment #2 (~25KB), avoiding thread-order sensitivity.
                val isFirst = len < 23_500L
                val text = if (isFirst) {
                    firstEntered.countDown()
                    releaseFirst.await(5, TimeUnit.SECONDS)
                    "第一句"
                } else {
                    "第二句"
                }
                val resp = Response.Builder()
                    .request(chain.request())
                    .protocol(Protocol.HTTP_1_1)
                    .code(200)
                    .message("OK")
                    .body("""{"text":"$text"}""".toResponseBody("application/json".toMediaType()))
                    .build()
                if (!isFirst) secondFinished.countDown()
                resp
            })
            .build()

        val client = CustomHttpVadAsrClient(
            baseUrl = "http://127.0.0.1:8080/v1",
            apiKey = "",
            model = "whisper-1",
            sharedHttpClient = httpClient,
            ioDispatcher = dispatcher,
        )
        val collected = mutableListOf<SpeechPacket>()
        val collectJob = launch(dispatcher) { client.events.toList(collected) }

        val strong = pcmChunk(durationMs = 40, amplitude = 0.25)
        val silence = ByteArray(1280)

        // Segment #1: 280ms strong + 360ms silence = 640ms (~20.9KB WAV + multipart).
        repeat(7) { client.pushAudio(strong, last = false) }
        repeat(9) { client.pushAudio(silence, last = false) }
        // Segment #2: 480ms strong + 360ms silence = 840ms (~27.4KB WAV + multipart).
        repeat(12) { client.pushAudio(strong, last = false) }
        repeat(9) { client.pushAudio(silence, last = false) }
        // End of stream during silence (no tail upload; relies on streamEndedFlag!).
        client.pushAudio(ByteArray(0), last = true)
        advanceUntilIdle()

        assertTrue(firstEntered.await(5, TimeUnit.SECONDS))
        assertTrue(secondFinished.await(5, TimeUnit.SECONDS))
        runCurrent()
        // Even though #2 finished, TreeMap must hold it until #1 arrives.
        assertTrue("Expected no out-of-order emit before #1 finishes, got $collected", collected.isEmpty())

        releaseFirst.countDown()
        awaitOkHttpIdle(httpClient)
        advanceUntilIdle()

        assertEquals(2, collected.size)
        assertEquals("第一句", collected[0].text)
        assertEquals(1L, collected[0].sentenceId)
        assertFalse(collected[0].last)
        assertEquals("第二句", collected[1].text)
        assertEquals(2L, collected[1].sentenceId)
        assertTrue(collected[1].last)

        collectJob.cancel()
        client.close()
    }

    @Test
    fun customHttpVadDiscardsPureOverlapAndDedupes80msContinuedTail() = runTest {
        val dispatcher = StandardTestDispatcher(testScheduler)
        val strong = pcmChunk(durationMs = 40, amplitude = 0.25)
        val weak = pcmChunk(durationMs = 40, amplitude = 0.023) // RMS ~0.016 (< 0.022)
        val silence = ByteArray(1280)

        // 6a: Pure overlap after 6s split + 320ms silence -> only 1 request total.
        val reqPure = AtomicInteger(0)
        val latchPure = CountDownLatch(1)
        val httpPure = countingHttpClient(reqPure, firstRequestLatch = latchPure)
        val clientPure = CustomHttpVadAsrClient(
            baseUrl = "http://127.0.0.1:8080/v1",
            apiKey = "",
            model = "whisper-1",
            sharedHttpClient = httpPure,
            ioDispatcher = dispatcher,
        )
        repeat(150) { clientPure.pushAudio(strong, last = false) } // 6,000ms split
        repeat(8) { clientPure.pushAudio(silence, last = false) } // 320ms silence, speechMs == 0
        advanceUntilIdle()
        assertTrue(latchPure.await(5, TimeUnit.SECONDS))
        awaitOkHttpIdle(httpPure)
        assertEquals(1, reqPure.get())
        assertFalse(clientPure.isInSpeech)
        assertEquals(0, clientPure.bufferedAudioBytes)
        clientPure.close()

        // 6b: 80ms weak tail after 6s split + 320ms silence -> NOT dropped by dropNoise, overlap deduped.
        val reqTail = AtomicInteger(0)
        val twoDone = CountDownLatch(2)
        val httpTail = OkHttpClient.Builder()
            .addInterceptor(Interceptor { chain ->
                reqTail.incrementAndGet()
                val len = chain.request().body?.contentLength() ?: 0L
                val text = if (len > 100_000L) "今天天气" else "天气真好"
                val resp = Response.Builder()
                    .request(chain.request())
                    .protocol(Protocol.HTTP_1_1)
                    .code(200)
                    .message("OK")
                    .body("""{"text":"$text"}""".toResponseBody("application/json".toMediaType()))
                    .build()
                twoDone.countDown()
                resp
            })
            .build()
        val clientTail = CustomHttpVadAsrClient(
            baseUrl = "http://127.0.0.1:8080/v1",
            apiKey = "",
            model = "whisper-1",
            sharedHttpClient = httpTail,
            ioDispatcher = dispatcher,
        )
        val collected = mutableListOf<SpeechPacket>()
        val collectJob = launch(dispatcher) { clientTail.events.toList(collected) }

        repeat(150) { clientTail.pushAudio(strong, last = false) } // 6,000ms split
        repeat(2) { clientTail.pushAudio(weak, last = false) } // 80ms weak tail
        repeat(8) { clientTail.pushAudio(silence, last = false) } // 320ms silence
        advanceUntilIdle()
        assertTrue(twoDone.await(5, TimeUnit.SECONDS))
        awaitOkHttpIdle(httpTail)
        advanceUntilIdle()

        assertEquals(2, reqTail.get())
        assertEquals(listOf("今天天气", "真好"), collected.map { it.text })
        collectJob.cancel()
        clientTail.close()
    }

    @Test
    fun customHttpVadTailUploadThresholdsOnLast() = runTest {
        val dispatcher = StandardTestDispatcher(testScheduler)
        val weak = pcmChunk(durationMs = 40, amplitude = 0.023)
        val strong = pcmChunk(durationMs = 40, amplitude = 0.25)

        // 120ms weak + last=true -> 1 upload.
        val req120 = AtomicInteger(0)
        val latch120 = CountDownLatch(1)
        val http120 = countingHttpClient(req120, firstRequestLatch = latch120)
        val c120 = CustomHttpVadAsrClient("http://127.0.0.1:8080/v1", "", "whisper-1", http120, ioDispatcher = dispatcher)
        repeat(3) { c120.pushAudio(weak, last = false) } // 120ms
        c120.pushAudio(ByteArray(0), last = true)
        advanceUntilIdle()
        assertTrue(latch120.await(5, TimeUnit.SECONDS))
        awaitOkHttpIdle(http120)
        assertEquals(1, req120.get())
        c120.close()

        // 80ms strong + last=true -> 1 upload.
        val req80 = AtomicInteger(0)
        val latch80 = CountDownLatch(1)
        val http80 = countingHttpClient(req80, firstRequestLatch = latch80)
        val c80 = CustomHttpVadAsrClient("http://127.0.0.1:8080/v1", "", "whisper-1", http80, ioDispatcher = dispatcher)
        repeat(2) { c80.pushAudio(strong, last = false) } // 80ms
        c80.pushAudio(ByteArray(0), last = true)
        advanceUntilIdle()
        assertTrue(latch80.await(5, TimeUnit.SECONDS))
        awaitOkHttpIdle(http80)
        assertEquals(1, req80.get())
        c80.close()

        // 40ms strong (not continued from split) + last=true -> 0 uploads + empty last=true packet.
        val req40 = AtomicInteger(0)
        val http40 = countingHttpClient(req40)
        val c40 = CustomHttpVadAsrClient("http://127.0.0.1:8080/v1", "", "whisper-1", http40, ioDispatcher = dispatcher)
        val terminal = AtomicReference<SpeechPacket?>(null)
        val job = launch(dispatcher) {
            c40.events.collect { if (it.last) terminal.set(it) }
        }
        c40.pushAudio(strong, last = false) // 40ms
        c40.pushAudio(ByteArray(0), last = true)
        advanceUntilIdle()
        awaitOkHttpIdle(http40)
        assertEquals(0, req40.get())
        assertTrue(terminal.get()?.last == true)
        job.cancel()
        c40.close()
    }

    // endregion

    // region Codex Round: A01 & A03

    @Test
    fun systemRecognizerThreeRestartsDeliverAllCommandsIncludingPartialStopAndIsolateStaleErrors() = runTest {
        val dispatcher = StandardTestDispatcher(testScheduler)
        val listeners = mutableListOf<SystemRecognizerBackend.Listener>()
        val backend = object : SystemRecognizerBackend {
            override fun isAvailable(): Boolean = true
            override fun start(
                listener: SystemRecognizerBackend.Listener,
                preferOffline: Boolean,
                hotwords: List<String>,
            ) {
                listeners.add(listener)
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
        val stopPhrases = mutableListOf<String>()
        val clauses = mutableListOf<String>()
        val processor = VoiceTranscriptProcessor(
            cursor = TranscriptCursor(),
            shouldHandlePartialStop = { _, _, _ -> true },
            onEmergencyStop = { phrase, _, _ -> stopPhrases.add(phrase) },
        )
        val seenPacketIds = mutableListOf<Long?>()
        val collectJob = launch(dispatcher) {
            adapter.events.collect { pkt ->
                seenPacketIds.add(pkt.sentenceId)
                val res = processor.process(pkt, settled = pkt.settled)
                for (c in res.clauses) clauses.add(c.text)
            }
        }

        adapter.connect()
        assertEquals(1, listeners.size)
        val l1 = listeners[0]

        // Turn 1: "打开设置"
        l1.onPartial("打开设置")
        l1.onFinal("打开设置")
        advanceTimeBy(310L)
        runCurrent()
        assertEquals(2, listeners.size)
        val l2 = listeners[1]

        // Stale error from l1 MUST be ignored and must not kill l2.
        l1.onError(AndroidSpeechRecognizerAdapter.ERROR_NO_MATCH)
        l1.onError(AndroidSpeechRecognizerAdapter.ERROR_RECOGNIZER_BUSY)
        advanceTimeBy(350L)
        runCurrent()
        assertEquals(2, listeners.size)

        // Turn 2: partial emergency stop "停下" MUST trigger immediately (zero extra wait).
        l2.onPartial("停下")
        runCurrent()
        assertEquals(listOf("停下"), stopPhrases)
        l2.onFinal("停下")
        advanceTimeBy(310L)
        runCurrent()
        assertEquals(3, listeners.size)
        val l3 = listeners[2]

        // Turn 3: "回到桌面"
        l3.onPartial("回到桌面")
        l3.onFinal("回到桌面")
        runCurrent()

        assertEquals(listOf("打开设置", "回到桌面"), clauses)
        assertTrue("Expected non-null monotonically increasing sentenceIds, got $seenPacketIds", seenPacketIds.all { it != null })
        assertEquals(3, seenPacketIds.filterNotNull().distinct().size)

        collectJob.cancel()
        adapter.close()
    }

    @Test
    fun systemRecognizerCapsBusyRetriesWithBackoffAndTerminatesStream() = runTest {
        val dispatcher = StandardTestDispatcher(testScheduler)
        val starts = mutableListOf<SystemRecognizerBackend.Listener>()
        val backend = object : SystemRecognizerBackend {
            override fun isAvailable(): Boolean = true
            override fun start(
                listener: SystemRecognizerBackend.Listener,
                preferOffline: Boolean,
                hotwords: List<String>,
            ) {
                starts.add(listener)
            }
            override fun stop() = Unit
            override fun cancel() = Unit
            override fun destroy() = Unit
        }
        val adapter = AndroidSpeechRecognizerAdapter(
            backend = backend,
            mainRunner = { it() },
            config = VoiceConfig(speechRecognizerRestartDebounceMs = 300L),
            timerDispatcher = dispatcher,
        )
        val caughtError = AtomicReference<Throwable?>(null)
        val collectJob = launch(dispatcher) {
            try {
                adapter.events.collect {}
            } catch (t: Throwable) {
                caughtError.set(t)
            }
        }

        adapter.connect()
        assertEquals(1, starts.size)

        // Retry #1 after 300ms
        starts.last().onError(AndroidSpeechRecognizerAdapter.ERROR_RECOGNIZER_BUSY)
        advanceTimeBy(250L); runCurrent()
        assertEquals(1, starts.size)
        advanceTimeBy(60L); runCurrent()
        assertEquals(2, starts.size)

        // Retry #2 after 600ms
        starts.last().onError(AndroidSpeechRecognizerAdapter.ERROR_RECOGNIZER_BUSY)
        advanceTimeBy(550L); runCurrent()
        assertEquals(2, starts.size)
        advanceTimeBy(60L); runCurrent()
        assertEquals(3, starts.size)

        // Retry #3 after 1200ms
        starts.last().onError(AndroidSpeechRecognizerAdapter.ERROR_RECOGNIZER_BUSY)
        advanceTimeBy(1_150L); runCurrent()
        assertEquals(3, starts.size)
        advanceTimeBy(60L); runCurrent()
        assertEquals(4, starts.size)

        // 4th consecutive BUSY exhausts retry cap and fails stream without restarting again.
        starts.last().onError(AndroidSpeechRecognizerAdapter.ERROR_RECOGNIZER_BUSY)
        advanceTimeBy(2_000L); runCurrent()
        assertEquals(4, starts.size)
        assertTrue(caughtError.get() is AsrProtocolException)

        collectJob.cancel()
        adapter.close()
    }

    @Test
    fun transcriptCursorResetsPrefixOnNullSentenceIdFinalAndPreservesContinuationOnNonTerminalSettled() {
        // A01 defensive fallback: sentenceId == null && sentenceEnded == true resets prefix.
        val nullIdCursor = TranscriptCursor()
        val r1 = nullIdCursor.update(SpeechPacket("打开设置", sentenceId = null, sentenceEnded = true))
        assertEquals(listOf("打开设置"), r1.clauses.map { it.text })
        assertEquals("", nullIdCursor.committedNormalized)
        val r2 = nullIdCursor.update(SpeechPacket("回到桌面", sentenceId = null, sentenceEnded = true))
        assertEquals(listOf("回到桌面"), r2.clauses.map { it.text })

        // A03 updated: settled=true (e.g. >900ms pause in SYSTEM mode) resets sentenceHasEmittedClause so
        // the next spoken command is not falsely tagged as continuation = true.
        val contCursor = TranscriptCursor()
        val p1 = SpeechPacket("打开浏览器，然后搜索春天", sentenceId = 7L, sentenceEnded = false)
        assertTrue(contCursor.update(p1, settled = false).clauses.isEmpty())
        val early = contCursor.update(p1, settled = false)
        assertEquals(listOf("打开浏览器"), early.clauses.map { it.text })
        assertFalse(early.clauses.first().continuation)

        // Settled flush of middle clause stays continuation = true, then resets flag for the next utterance.
        val midSettled = contCursor.update(
            SpeechPacket("打开浏览器，然后搜索春天", sentenceId = 7L, sentenceEnded = false, settled = true),
            settled = true,
        )
        assertEquals(listOf("然后搜索春天"), midSettled.clauses.map { it.text })
        assertTrue(midSettled.clauses.first().continuation)

        // Subsequent utterance after settled pause starts fresh with continuation = false.
        val finalClause = contCursor.update(
            SpeechPacket("打开浏览器，然后搜索春天，再播放音乐", sentenceId = 7L, sentenceEnded = true),
            settled = true,
        )
        assertEquals(listOf("再播放音乐"), finalClause.clauses.map { it.text })
        assertFalse(finalClause.clauses.first().continuation)

        // Next sentence starts fresh with continuation = false.
        val nextSentence = contCursor.update(SpeechPacket("关闭浏览器", sentenceId = 8L, sentenceEnded = true), settled = true)
        assertEquals(listOf("关闭浏览器"), nextSentence.clauses.map { it.text })
        assertFalse(nextSentence.clauses.first().continuation)
    }

    // endregion
}
