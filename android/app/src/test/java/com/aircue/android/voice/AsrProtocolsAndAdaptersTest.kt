package com.aircue.android.voice

import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.flow.take
import kotlinx.coroutines.flow.toList
import kotlinx.coroutines.launch
import kotlinx.coroutines.test.StandardTestDispatcher
import kotlinx.coroutines.test.advanceTimeBy
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test
import java.io.ByteArrayOutputStream
import java.util.zip.GZIPOutputStream

@OptIn(ExperimentalCoroutinesApi::class)
class AsrProtocolsAndAdaptersTest {

    @Test
    fun endpointValidatorBlocksQueryKeysCleartextAndUserinfo() {
        AsrEndpointValidator.parseAndValidate("https://dashscope.aliyuncs.com/compatible-mode/v1", setOf("https"))
        AsrEndpointValidator.parseAndValidate("http://127.0.0.1:8080/v1", setOf("http", "https"), allowLocalCleartext = true)

        val badUrls = listOf(
            "http://api.example.com/v1",
            "wss://api.example.com/ws?api_key=sk-1234567890",
            "wss://api.example.com/ws?%61pi_key=sk-1234567890",
            "wss://api.example.com/ws?api-key=sk-1234567890",
            "wss://api.example.com/ws?access-token=tok-123",
            "wss://api.example.com/ws?bad%ZZkey=1",
            "https://user:pass@api.example.com/v1",
            "ws://example.com/realtime",
        )
        for (bad in badUrls) {
            try {
                AsrEndpointValidator.parseAndValidate(bad, setOf("http", "https", "ws", "wss"))
                fail("Expected AsrProtocolException for $bad")
            } catch (_: AsrProtocolException) {
                // expected
            }
        }
    }

    @Test
    fun bailianCodecValidatesTaskIdTimestampFlagAndErrorCode() {
        assertTrue(BailianProtocolCodec.isValidMaasHost("ws-abc123.cn-beijing.maas.aliyuncs.com"))
        assertFalse(BailianProtocolCodec.isValidMaasHost("ws-evil.example.com"))
        assertEquals(
            "wss://dashscope.aliyuncs.com/api-ws/v1/inference",
            BailianProtocolCodec.inferenceWsUrl("https://dashscope.aliyuncs.com/compatible-mode/v1"),
        )

        val cmd = BailianProtocolCodec.buildCommandJson(BailianProtocolCodec.MODEL_QWEN, "task-1", finish = false)
        assertTrue(cmd.contains("\"max_sentence_silence\":320"))
        assertTrue(cmd.contains("\"vad_model\":\"near_meeting_16k\""))
        assertFalse(cmd.contains("vocabulary"))

        // .qwen strictly skips inline vocabulary even when hotwords are provided.
        val qwenWithHotwords = BailianProtocolCodec.buildCommandJson(
            BailianProtocolCodec.MODEL_QWEN,
            "task-1",
            finish = false,
            hotwords = listOf("微信", "支付宝"),
        )
        assertFalse(qwenWithHotwords.contains("vocabulary"))

        // .fun omits vocabulary on empty list, and includes sanitized weight=4 map when non-empty.
        val funEmpty = BailianProtocolCodec.buildCommandJson(BailianProtocolCodec.MODEL_FUN, "job-2", finish = false)
        assertFalse(funEmpty.contains("vocabulary"))
        val funHotwords = BailianProtocolCodec.buildCommandJson(
            BailianProtocolCodec.MODEL_FUN,
            "job-2",
            finish = false,
            hotwords = listOf("微信", "微信", "12345", "a", "sk-1234567890abcdef", "钉钉"),
        )
        assertTrue(funHotwords.contains("\"vocabulary\":{\"微信\":4,\"钉钉\":4}"))
        assertFalse(funHotwords.contains("12345"))
        assertFalse(funHotwords.contains("sk-"))

        // Missing sentence_id falls back to begin_time with sentenceIdIsTimestamp = true.
        val tsPayload = """
            {"header":{"event":"result-generated","task_id":"task-1"},
             "payload":{"output":{"sentence":{"text":"打开设置","begin_time":1200,"sentence_end":false}}}}
        """.trimIndent().toByteArray(Charsets.UTF_8)
        val parsed = BailianProtocolCodec.parseResponse(tsPayload, "task-1")
        assertTrue(parsed is BailianProtocolCodec.ParsedEvent.Update)
        val pkt = (parsed as BailianProtocolCodec.ParsedEvent.Update).packet
        assertEquals(1200L, pkt.sentenceId)
        assertTrue(pkt.sentenceIdIsTimestamp)

        // Mismatched task_id rejected.
        try {
            BailianProtocolCodec.parseResponse(tsPayload, "wrong-task")
            fail("Expected task_id mismatch failure")
        } catch (_: AsrProtocolException) {
            // expected
        }
    }

    @Test
    fun arkSeedCodecUnpacksGzipAndBlocksZipBomb() {
        val json = """{"code":0,"result":{"text":"打开微信","utterances":[{"text":"打开微信","start_time":10,"end_time":400,"definite":true}]}}"""
        val gzipBytes = ByteArrayOutputStream().use { baos ->
            GZIPOutputStream(baos).use { it.write(json.toByteArray(Charsets.UTF_8)) }
            baos.toByteArray()
        }
        val frame = ByteArray(8 + gzipBytes.size).apply {
            this[0] = 0x11
            this[1] = 0x92.toByte() // type=9, flags=2 (last)
            this[2] = 0x11 // json + gzip
            this[3] = 0x00
            val len = gzipBytes.size
            this[4] = ((len ushr 24) and 0xFF).toByte()
            this[5] = ((len ushr 16) and 0xFF).toByte()
            this[6] = ((len ushr 8) and 0xFF).toByte()
            this[7] = (len and 0xFF).toByte()
            System.arraycopy(gzipBytes, 0, this, 8, gzipBytes.size)
        }
        val packet = ArkSeedProtocolCodec.unpackPacket(frame)
        assertEquals("打开微信", packet.text)
        assertTrue(packet.last)
        assertEquals(1, packet.parts.size)
        assertTrue(packet.parts.first().final)

        // Zip bomb cap: decompressing 5000 zeros with maxGunzipBytes = 1024 must throw.
        val bombBytes = ByteArrayOutputStream().use { baos ->
            GZIPOutputStream(baos).use { it.write(ByteArray(5_000)) }
            baos.toByteArray()
        }
        try {
            ArkSeedProtocolCodec.gunzipBounded(bombBytes, maxOutputBytes = 1_024)
            fail("Expected gzip output cap exception")
        } catch (_: AsrProtocolException) {
            // expected
        }

        // Doubao hotwords omitted when empty, encoded as corpus.context JSON string when non-empty.
        val metaEmpty = ArkSeedProtocolCodec.buildConnectMetaJson()
        assertFalse(metaEmpty.contains("corpus"))
        val metaHotwords = ArkSeedProtocolCodec.buildConnectMetaJson(
            hotwords = listOf("微信", "微信", "999", "x", "sk-1234567890abcdef", "飞书")
        )
        assertTrue(metaHotwords.contains("\"corpus\":{\"context\":\"{\\\"hotwords\\\":[{\\\"word\\\":\\\"微信\\\"},{\\\"word\\\":\\\"飞书\\\"}]}\"}"))
        assertFalse(metaHotwords.contains("999"))
        assertFalse(metaHotwords.contains("sk-"))
    }

    @Test
    fun customAsrCodecForcesTextOnlyModalitiesAndBuildsValidWav() {
        val wav = CustomAsrCodec.encodeWavPcm16Mono16k(ByteArray(640))
        assertEquals(44 + 640, wav.size)
        assertEquals("RIFF", String(wav, 0, 4, Charsets.US_ASCII))
        assertEquals("WAVE", String(wav, 8, 4, Charsets.US_ASCII))

        val sessionJson = CustomAsrCodec.buildRealtimeSessionUpdateJson("evt_1", "gpt-4o-mini-transcribe")
        assertTrue(sessionJson.contains("\"modalities\":[\"text\"]"))
        assertTrue(sessionJson.contains("\"prefix_padding_ms\":140"))
        assertTrue(sessionJson.contains("\"silence_duration_ms\":240"))

        assertEquals(
            "http://127.0.0.1:8000/v1/audio/transcriptions",
            CustomAsrCodec.transcriptionUrl("http://127.0.0.1:8000"),
        )
        assertEquals(
            "wss://api.openai.com/v1/realtime?model=gpt-realtime",
            CustomAsrCodec.realtimeWsUrl("https://api.openai.com/v1", "gpt-realtime"),
        )
    }

    @Test
    fun androidSpeechRecognizerAdapterDebouncesRestartAndNeverFakesLast() = runTest {
        val dispatcher = StandardTestDispatcher(testScheduler)
        val eventsLog = mutableListOf<String>()
        var capturedListener: SystemRecognizerBackend.Listener? = null
        val backend = object : SystemRecognizerBackend {
            override fun isAvailable() = true
            override fun start(listener: SystemRecognizerBackend.Listener, preferOffline: Boolean, hotwords: List<String>) {
                capturedListener = listener
                eventsLog.add("start")
            }
            override fun stop() { eventsLog.add("stop") }
            override fun cancel() { eventsLog.add("cancel") }
            override fun destroy() { eventsLog.add("destroy") }
        }
        val mainCalls = mutableListOf<String>()
        val adapter = AndroidSpeechRecognizerAdapter(
            backend = backend,
            mainRunner = { action ->
                mainCalls.add("main")
                action()
            },
            config = VoiceConfig(speechRecognizerRestartDebounceMs = 300L, speechRecognizerSettleMs = 900L),
            timerDispatcher = dispatcher,
        )

        val collected = mutableListOf<SpeechPacket>()
        val collectJob = launch(dispatcher) {
            adapter.events.take(2).toList(collected)
        }

        adapter.connect()
        assertEquals(listOf("start"), eventsLog)
        capturedListener!!.onPartial("打开设置")
        advanceTimeBy(950L)
        runCurrent()

        // First packet = partial, second packet = settled=true, last=false (NEVER fabricated last=true!).
        assertEquals(2, collected.size)
        assertFalse(collected[0].settled)
        assertFalse(collected[0].last)
        assertTrue(collected[1].settled)
        assertFalse(collected[1].last)
        collectJob.cancel()

        // Transient BUSY triggers cancel -> 300ms debounce -> start.
        capturedListener!!.onError(AndroidSpeechRecognizerAdapter.ERROR_RECOGNIZER_BUSY)
        runCurrent()
        assertEquals(listOf("start", "cancel"), eventsLog)
        advanceTimeBy(250L)
        runCurrent()
        assertEquals(listOf("start", "cancel"), eventsLog)
        advanceTimeBy(60L)
        runCurrent()
        assertEquals(listOf("start", "cancel", "start"), eventsLog)

        adapter.close()
        assertTrue(mainCalls.isNotEmpty())
        assertEquals("destroy", eventsLog.last())
    }

    @Test
    fun customRealtimeWsPushAudioLastThrowsWhenSendFails() = runTest {
        val sentTexts = mutableListOf<String>()
        var failCommit = false
        val fakeTransport = object : VoiceWebSocketTransport {
            override val statusCode: Int = 101
            override suspend fun open(url: String, headers: Map<String, String>, listener: VoiceWebSocketTransport.Listener) {
                listener.onOpen(101)
            }
            override fun sendText(text: String): Boolean {
                sentTexts.add(text)
                if (failCommit && text.contains("input_audio_buffer.commit")) return false
                return true
            }
            override fun sendBinary(bytes: ByteArray): Boolean = true
            override fun queueSizeBytes(): Long = 0L
            override fun close(code: Int, reason: String) = Unit
        }
        val client = CustomRealtimeWsAsrClient(
            baseUrl = "https://api.openai.com/v1",
            apiKey = "sk-test-12345",
            model = "gpt-realtime",
            transport = fakeTransport,
        )
        client.connect()
        assertTrue(sentTexts.any { it.contains("\"session.update\"") && it.contains("\"modalities\":[\"text\"]") })

        failCommit = true
        try {
            client.pushAudio(ByteArray(0), last = true)
            fail("Expected IOException when commit sendText returns false")
        } catch (_: java.io.IOException) {
            // expected
        }
        client.close()
    }
}
