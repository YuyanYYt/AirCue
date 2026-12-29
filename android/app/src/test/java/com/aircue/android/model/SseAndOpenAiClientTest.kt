package com.aircue.android.model

import com.aircue.android.safety.CoordinateMode
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.runBlocking
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.ResponseBody.Companion.toResponseBody
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.util.concurrent.atomic.AtomicLong

class SseAndOpenAiClientTest {

    @Test
    fun sseParserHandlesMultilineDataSplitCrlfCommentsAndBom() {
        val parser = SseParser()
        val ev1 = parser.feedChunk("\uFEFF: keep-alive\r")
        assertTrue(ev1.isEmpty())
        val ev2 = parser.feedChunk("\nevent: message\r\ndata: {\"a\":1,\r\n")
        assertTrue(ev2.isEmpty())
        val ev3 = parser.feedChunk("data:\"b\":2}\r\n\r\n")
        assertEquals(1, ev3.size)
        assertEquals("message", ev3[0].event)
        assertEquals("{\"a\":1,\n\"b\":2}", ev3[0].data)

        // Trailing event without final blank line flushed on EOF.
        assertTrue(parser.feedChunk("data: [DONE]").isEmpty())
        val tail = parser.finish()
        assertEquals(1, tail.size)
        assertEquals("[DONE]", tail[0].data)
    }

    @Test
    fun sseParserRejectsOversizedEvent() {
        val parser = SseParser(maxEventBytes = 32, maxLineBytes = 128)
        var failed = false
        try {
            parser.feedLine("data: ${"x".repeat(40)}")
        } catch (_: ModelTransportException) {
            failed = true
        }
        assertTrue(failed)
    }

    @Test
    fun replyAccumulatorParsesOpenAiDeepSeekAndResponsesUsageWithoutFakingZero() {
        // 1. No usage returned -> usageAvailable MUST be false, cacheHitRate null.
        val noUsage = ReplyAccumulator()
        noUsage.addJsonChunk("""{"choices":[{"delta":{"content":"hello"},"finish_reason":"stop"}]}""")
        assertFalse(noUsage.usage.usageAvailable)
        assertNull(noUsage.usage.cacheHitRate)

        // 2. OpenAI Chat Completions cached_tokens
        val oai = ReplyAccumulator()
        oai.addJsonChunk("""{"choices":[],"usage":{"prompt_tokens":1000,"completion_tokens":50,"total_tokens":1050,"prompt_tokens_details":{"cached_tokens":600}}}""")
        assertTrue(oai.usage.usageAvailable)
        assertEquals(1000, oai.usage.promptTokens)
        assertEquals(600, oai.usage.cachedPromptTokens)
        assertEquals(400, oai.usage.cacheMissTokens)
        assertEquals(0.6, oai.usage.cacheHitRate ?: -1.0, 0.0001)

        // 3. DeepSeek prompt_cache_hit_tokens / prompt_cache_miss_tokens
        val ds = ReplyAccumulator()
        ds.addJsonChunk("""{"choices":[],"usage":{"prompt_tokens":500,"completion_tokens":20,"prompt_cache_hit_tokens":350,"prompt_cache_miss_tokens":150}}""")
        assertTrue(ds.usage.usageAvailable)
        assertEquals(350, ds.usage.cachedPromptTokens)
        assertEquals(150, ds.usage.cacheMissTokens)
        assertEquals(0.7, ds.usage.cacheHitRate ?: -1.0, 0.0001)

        // 4. OpenAI Responses input_tokens_details.cached_tokens
        val resp = ReplyAccumulator()
        resp.addJsonChunk("""{"type":"response.completed","response":{"status":"completed","output":[],"usage":{"input_tokens":800,"output_tokens":40,"input_tokens_details":{"cached_tokens":400}}}}""")
        assertTrue(resp.usage.usageAvailable)
        assertEquals(800, resp.usage.promptTokens)
        assertEquals(400, resp.usage.cachedPromptTokens)
        assertEquals(0.5, resp.usage.cacheHitRate ?: -1.0, 0.0001)
    }

    @Test
    fun replyAccumulatorBlocksTruncatedLengthAndRejectsDuplicateKeys() {
        val truncated = ReplyAccumulator()
        truncated.addJsonChunk("""{"choices":[{"delta":{"reasoning_content":"thinking...","tool_calls":[{"index":0,"id":"c1","function":{"name":"operate","arguments":"{\"kind\":\"click\",\"x\":100"}}]},"finish_reason":"length"}]}""")
        assertFalse("finish_reason=length must NOT mark ended", truncated.ended)
        assertEquals("length", truncated.finishReason)

        val dup = ReplyAccumulator()
        var rejected = false
        try {
            dup.addJsonChunk("""{"choices":[{"delta":{"content":"a"},"finish_reason":"stop","finish_reason":"stop"}]}""")
        } catch (_: ModelFormatException) {
            rejected = true
        }
        assertTrue(rejected)
    }

    @Test
    fun replyAccumulatorEnforcesEarlyClickPreviewAndMicroBatchCap() {
        val single = ReplyAccumulator(allowMicroBatch = false)
        single.addJsonChunk("""{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"c1","function":{"name":"operate","arguments":"{\"kind\":\"click\",\"x\":320,\"y\":640,"}}]}}]}""")
        assertEquals(320 to 640, single.peekEarlyClick())
        assertNull("peekEarlyClick emits at most once", single.peekEarlyClick())

        var rejectedSecond = false
        try {
            single.addJsonChunk("""{"choices":[{"delta":{"tool_calls":[{"index":1,"id":"c2","function":{"name":"operate","arguments":"{}"}}]}}]}""")
        } catch (_: ModelFormatException) {
            rejectedSecond = true
        }
        assertTrue(rejectedSecond)
    }

    @Test
    fun spokenDeltaFilterStripsThinkAndDslLines() {
        val filter = SpokenDeltaFilter()
        filter.push("<thi")
        filter.push("nk>internal reasoning</think>")
        filter.push("正在打开设置。\n")
        filter.push("click 100 200\n")
        filter.push("""{"kind":"click"}""")
        filter.finish()
        assertEquals("正在打开设置。\n", filter.drain())
    }

    @Test
    fun sharedKvPrefixAndToolsStayByteIdenticalWithoutDynamicFields() {
        val client = OpenAiCompatibleClient()
        val sys = ModelPromptBuilder.buildImmutableSystemPrompt(
            guideMode = false,
            useTools = true,
            withElements = true,
            speakWhileExecuting = false,
            coordinateMode = CoordinateMode.IMAGE_PIXELS
        )
        assertFalse(sys.contains("1080"))
        assertFalse(sys.contains("2400"))

        val tools = ModelPromptBuilder.deterministicToolsString(
            apiProtocol = ApiProtocol.CHAT,
            guideMode = false,
            withElements = true,
            siteEvidence = false,
            coordinateMode = CoordinateMode.IMAGE_PIXELS
        )
        val preset = ProviderPreset(
            id = "p",
            name = "DeepSeek",
            baseUrl = "https://api.deepseek.com/v1",
            apiProtocol = ApiProtocol.CHAT,
            model = "deepseek-v4",
            thinking = ThinkingMode.OFF
        )
        val env1 = ModelRequestEnvelope(
            immutableSystemPrompt = sys,
            immutableToolsJson = tools,
            committedTurns = listOf(CommittedTextTurn(TurnRole.USER, "step1"), CommittedTextTurn(TurnRole.ASSISTANT, "ok1")),
            probeTurn = ProbeTurn(text = "turn2", latestImageJpeg = byteArrayOf(1, 2, 3), imageWidth = 1080, imageHeight = 2400),
            coordinateMode = CoordinateMode.IMAGE_PIXELS
        )
        val env2 = env1.copy(
            committedTurns = env1.committedTurns + listOf(
                CommittedTextTurn(TurnRole.USER, "step2"),
                CommittedTextTurn(TurnRole.ASSISTANT, "ok2")
            ),
            probeTurn = ProbeTurn(text = "turn3", latestImageJpeg = byteArrayOf(4, 5, 6), imageWidth = 2400, imageHeight = 1080)
        )
        val json1 = client.buildRequestBodyJson(preset, env1, useTools = true, enableParallel = false, includeStreamOptions = true)
        val json2 = client.buildRequestBodyJson(preset, env2, useTools = true, enableParallel = false, includeStreamOptions = true)
        // System message (messages[0]) and tools MUST be byte-identical across turns and screen rotation.
        val parsed1 = (com.aircue.android.safety.StrictJson.parse(json1, maxBytes = 65_536) as com.aircue.android.safety.StrictJsonResult.Success).value.asObjOrNull()!!
        val parsed2 = (com.aircue.android.safety.StrictJson.parse(json2, maxBytes = 65_536) as com.aircue.android.safety.StrictJsonResult.Success).value.asObjOrNull()!!
        assertEquals(
            com.aircue.android.safety.StrictJson.stringify(parsed1["tools"]!!, sortObjectKeys = true),
            com.aircue.android.safety.StrictJson.stringify(parsed2["tools"]!!, sortObjectKeys = true)
        )
        assertEquals(
            com.aircue.android.safety.StrictJson.stringify(parsed1["messages"]!!.asArrOrNull()!!.items[0], sortObjectKeys = true),
            com.aircue.android.safety.StrictJson.stringify(parsed2["messages"]!!.asArrOrNull()!!.items[0], sortObjectKeys = true)
        )
        assertTrue(json1.contains("\"stream_options\":{\"include_usage\":true}"))
        assertTrue(json1.contains("1080x2400"))
        assertTrue(json2.contains("2400x1080"))
    }

    @Test
    fun budgetGateRetries429WithinBudgetAndPropagatesCancellation() = runBlocking {
        val clock = AtomicLong(0L)
        val gate = ForegroundBudgetGate(clockNanos = { clock.get() })
        val delays = mutableListOf<Long>()
        var calls = 0

        val result = gate.withForeground429Retry(
            allowRetry = true,
            maxRetries = 2,
            budgetMs = 4_000L,
            sleepFn = { delays.add(it) }
        ) {
            calls++
            if (calls == 1) throw RateLimitException("https://api.example.com/v1", retryAfterSeconds = 0.5)
            "ok"
        }
        assertEquals("ok", result)
        assertEquals(listOf(500L), delays)

        var cancelled = false
        try {
            gate.withForeground429Retry {
                throw CancellationException("abort")
            }
        } catch (_: CancellationException) {
            cancelled = true
        }
        assertTrue(cancelled)
    }

    @Test
    fun budgetGatePreemptsBackgroundOnForegroundBegin() = runBlocking {
        val clock = AtomicLong(10_000_000_000L)
        val gate = ForegroundBudgetGate(clockNanos = { clock.get() }, quietWindowMs = 1_500L)
        var preempted = false
        assertTrue(gate.canStartBackground("https://api.openai.com/v1"))
        val bgResult = gate.runBackground(
            endpoint = "https://api.openai.com/v1",
            onPreempt = { preempted = true }
        ) {
            gate.beginForeground("https://api.openai.com/v1")
            assertFalse(gate.canStartBackground("https://api.openai.com/v1"))
            gate.endForeground("https://api.openai.com/v1")
            "bg-done"
        }
        assertEquals("bg-done", bgResult)
        assertTrue("foreground begin must preempt running background task", preempted)
        // Still inside 1500ms quiet window after foreground end.
        assertFalse(gate.canStartBackground("https://api.openai.com/v1"))
        clock.addAndGet(2_000_000_000L)
        assertTrue(gate.canStartBackground("https://api.openai.com/v1"))
    }

    @Test
    fun closeTargetSchemaExcludesAppAndProbeDimensionHintIsIdempotent() {
        val toolsJson = ModelPromptBuilder.deterministicToolsString(
            apiProtocol = ApiProtocol.CHAT,
            guideMode = false,
            withElements = true,
            siteEvidence = false,
            coordinateMode = CoordinateMode.IMAGE_PIXELS
        )
        assertFalse("close_target must exclude unsupported app kill", toolsJson.contains("\"enum\":[\"window\",\"tab\",\"app\"]"))
        assertTrue("close_target must only advertise supported window close", toolsJson.contains("\"enum\":[\"window\"]"))

        val hint = ModelPromptBuilder.probeDimensionHint(1080, 2400, CoordinateMode.IMAGE_PIXELS)!!
        val client = OpenAiCompatibleClient()
        val preset = ProviderPreset(
            id = "p",
            name = "DeepSeek",
            baseUrl = "https://api.deepseek.com/v1",
            apiProtocol = ApiProtocol.CHAT,
            model = "deepseek-v4",
            thinking = ThinkingMode.OFF
        )
        val env = ModelRequestEnvelope(
            immutableSystemPrompt = "sys",
            immutableToolsJson = toolsJson,
            committedTurns = emptyList(),
            probeTurn = ProbeTurn(
                text = "turn\n$hint",
                latestImageJpeg = byteArrayOf(1, 2, 3),
                imageWidth = 1080,
                imageHeight = 2400
            ),
            coordinateMode = CoordinateMode.IMAGE_PIXELS
        )
        val body = client.buildRequestBodyJson(preset, env, useTools = true, enableParallel = false, includeStreamOptions = true)
        val first = body.indexOf(hint)
        assertTrue(first >= 0)
        assertEquals("dimension hint must not be duplicated", -1, body.indexOf(hint, first + hint.length))

        val respPreset = preset.copy(apiProtocol = ApiProtocol.RESPONSES)
        val respBody = client.buildRequestBodyJson(respPreset, env, useTools = true, enableParallel = false, includeStreamOptions = true)
        val respFirst = respBody.indexOf(hint)
        assertTrue(respFirst >= 0)
        assertEquals("responses dimension hint must not be duplicated", -1, respBody.indexOf(hint, respFirst + hint.length))

        // Reflection and thinking-enabled auto tool_choice must emit parallel_tool_calls:false when supported.
        val reflectEnv = env.copy(isReflection = true)
        val reflectBody = client.buildRequestBodyJson(preset, reflectEnv, useTools = true, enableParallel = false, includeStreamOptions = true)
        assertTrue(reflectBody.contains("\"parallel_tool_calls\":false"))
        assertTrue(reflectBody.contains("\"tool_choice\":\"auto\""))

        val thinkingPreset = preset.copy(thinking = ThinkingMode.MEDIUM)
        val thinkingBody = client.buildRequestBodyJson(thinkingPreset, env, useTools = true, enableParallel = false, includeStreamOptions = true)
        assertTrue(thinkingBody.contains("\"parallel_tool_calls\":false"))
        assertTrue(thinkingBody.contains("\"tool_choice\":\"auto\""))

        // When endpoint rejects parallel_tool_calls, omitting it keeps payload valid.
        val fallbackBody = client.buildRequestBodyJson(
            thinkingPreset, env, useTools = true, enableParallel = false, includeStreamOptions = true, includeParallelToolCalls = false
        )
        assertFalse(fallbackBody.contains("\"parallel_tool_calls\""))
    }

    @Test
    fun streamTurnThrowsRetryableTransportErrorOnPrematureEofWithoutFinishReason() = runBlocking {
        val ssePayload = "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"c1\",\"function\":{\"name\":\"operate\",\"arguments\":\"{\\\"kind\\\":\\\"click\\\"\"}}]}}]}\n\n"
        val fakeHttp = okhttp3.OkHttpClient.Builder()
            .addInterceptor { chain ->
                okhttp3.Response.Builder()
                    .request(chain.request())
                    .protocol(okhttp3.Protocol.HTTP_1_1)
                    .code(200)
                    .message("OK")
                    .body(ssePayload.toResponseBody("text/event-stream".toMediaType()))
                    .build()
            }
            .build()
        val client = OpenAiCompatibleClient(httpClient = fakeHttp)
        val profile = ModelProfile(
            name = "test",
            providers = listOf(
                ProviderPreset(
                    id = "p",
                    name = "Local",
                    baseUrl = "http://127.0.0.1:8080/v1",
                    apiProtocol = ApiProtocol.CHAT,
                    model = "test-vl",
                    thinking = ThinkingMode.OFF
                )
            ),
            activeProviderId = "p"
        )
        val env = ModelRequestEnvelope(
            immutableSystemPrompt = "sys",
            immutableToolsJson = "[]",
            committedTurns = emptyList(),
            probeTurn = ProbeTurn(text = "go"),
            coordinateMode = CoordinateMode.NORMALIZED_1000
        )
        var thrown: ModelTransportException? = null
        try {
            client.streamTurn(profile = profile, apiKey = "", envelope = env)
        } catch (e: ModelTransportException) {
            thrown = e
        }
        assertNotNull("Expected ModelTransportException on premature EOF", thrown)
        assertTrue("Expected retryable=true", thrown!!.retryable)
        assertTrue(thrown.message.orEmpty().contains("流式响应未完整结束"))
    }

    @Test
    fun streamTurnAcceptsDoneMarkerWithVisibleContentAndRetriesPrematureEofOnce() = runBlocking {
        // 1) [DONE] with visible content and no finish_reason completes via markSseDone().
        val doneWithContent = "data: {\"choices\":[{\"delta\":{\"content\":\"hi\"}}]}\n\ndata: [DONE]\n\n"
        val okHttp = okhttp3.OkHttpClient.Builder()
            .addInterceptor { chain ->
                okhttp3.Response.Builder()
                    .request(chain.request())
                    .protocol(okhttp3.Protocol.HTTP_1_1)
                    .code(200)
                    .message("OK")
                    .body(doneWithContent.toResponseBody("text/event-stream".toMediaType()))
                    .build()
            }
            .build()
        val profile = ModelProfile(
            name = "test",
            providers = listOf(
                ProviderPreset(
                    id = "p",
                    name = "Local",
                    baseUrl = "http://127.0.0.1:8080/v1",
                    apiProtocol = ApiProtocol.CHAT,
                    model = "test-vl",
                    thinking = ThinkingMode.OFF
                )
            ),
            activeProviderId = "p"
        )
        val env = ModelRequestEnvelope(
            immutableSystemPrompt = "sys",
            immutableToolsJson = "[]",
            committedTurns = emptyList(),
            probeTurn = ProbeTurn(text = "go"),
            coordinateMode = CoordinateMode.NORMALIZED_1000
        )
        val completed = OpenAiCompatibleClient(httpClient = okHttp).streamTurn(profile = profile, apiKey = "", envelope = env)
        assertEquals("stop", completed.finishReason)
        assertEquals("hi", completed.text)

        // 2) [DONE] with empty output still throws retryable transport exception.
        val emptyDone = "data: [DONE]\n\n"
        val emptyAttempts = java.util.concurrent.atomic.AtomicInteger(0)
        val sleepDelays = mutableListOf<Long>()
        val emptyHttp = okhttp3.OkHttpClient.Builder()
            .addInterceptor { chain ->
                emptyAttempts.incrementAndGet()
                okhttp3.Response.Builder()
                    .request(chain.request())
                    .protocol(okhttp3.Protocol.HTTP_1_1)
                    .code(200)
                    .message("OK")
                    .body(emptyDone.toResponseBody("text/event-stream".toMediaType()))
                    .build()
            }
            .build()
        var emptyThrown: ModelTransportException? = null
        try {
            OpenAiCompatibleClient(httpClient = emptyHttp, sleepFn = { sleepDelays.add(it) })
                .streamTurn(profile = profile, apiKey = "", envelope = env)
        } catch (e: ModelTransportException) {
            emptyThrown = e
        }
        assertNotNull(emptyThrown)
        assertTrue(emptyThrown!!.retryable)
        assertEquals("Expected 1 retry (2 total attempts)", 2, emptyAttempts.get())
        assertEquals(listOf(OpenAiCompatibleClient.TRANSPORT_RETRY_BACKOFF_MS), sleepDelays)

        // 3) Premature EOF on attempt 1 retries once after 300ms and succeeds on attempt 2.
        val recoverAttempts = java.util.concurrent.atomic.AtomicInteger(0)
        val recoverDelays = mutableListOf<Long>()
        val partialEof = "data: {\"choices\":[{\"delta\":{\"content\":\"part\"}}]}\n\n"
        val recoverHttp = okhttp3.OkHttpClient.Builder()
            .addInterceptor { chain ->
                val payload = if (recoverAttempts.incrementAndGet() == 1) partialEof else doneWithContent
                okhttp3.Response.Builder()
                    .request(chain.request())
                    .protocol(okhttp3.Protocol.HTTP_1_1)
                    .code(200)
                    .message("OK")
                    .body(payload.toResponseBody("text/event-stream".toMediaType()))
                    .build()
            }
            .build()
        val recovered = OpenAiCompatibleClient(httpClient = recoverHttp, sleepFn = { recoverDelays.add(it) })
            .streamTurn(profile = profile, apiKey = "", envelope = env)
        assertEquals(2, recoverAttempts.get())
        assertEquals(listOf(OpenAiCompatibleClient.TRANSPORT_RETRY_BACKOFF_MS), recoverDelays)
        assertEquals("hi", recovered.text)
    }

    @Test
    fun streamTurnDoesNotRetryNonRetryable401() = runBlocking {
        val attempts = java.util.concurrent.atomic.AtomicInteger(0)
        val fakeHttp = okhttp3.OkHttpClient.Builder()
            .addInterceptor { chain ->
                attempts.incrementAndGet()
                okhttp3.Response.Builder()
                    .request(chain.request())
                    .protocol(okhttp3.Protocol.HTTP_1_1)
                    .code(401)
                    .message("Unauthorized")
                    .body("unauthorized".toResponseBody("text/plain".toMediaType()))
                    .build()
            }
            .build()
        val profile = ModelProfile(
            name = "test",
            providers = listOf(
                ProviderPreset(
                    id = "p",
                    name = "Local",
                    baseUrl = "http://127.0.0.1:8080/v1",
                    apiProtocol = ApiProtocol.CHAT,
                    model = "test-vl",
                    thinking = ThinkingMode.OFF
                )
            ),
            activeProviderId = "p"
        )
        val env = ModelRequestEnvelope(
            immutableSystemPrompt = "sys",
            immutableToolsJson = "[]",
            committedTurns = emptyList(),
            probeTurn = ProbeTurn(text = "go"),
            coordinateMode = CoordinateMode.NORMALIZED_1000
        )
        var thrown: ModelTransportException? = null
        try {
            OpenAiCompatibleClient(httpClient = fakeHttp).streamTurn(profile = profile, apiKey = "", envelope = env)
        } catch (e: ModelTransportException) {
            thrown = e
        }
        assertNotNull(thrown)
        assertFalse(thrown!!.retryable)
        assertEquals(1, attempts.get())
    }

    @Test
    fun defaultFrameImageEncoderReturnsScaledDimensions() {
        val fakeFrame = object : com.aircue.android.safety.PlatformFrame {
            override val width: Int = 1080
            override val height: Int = 2400
            override val geometry = com.aircue.android.safety.ScreenGeometry(
                captureWidth = 1080,
                captureHeight = 2400,
                sourceWidth = 1080,
                sourceHeight = 2400,
                screenWidth = 1080,
                screenHeight = 2400,
                contentRect = com.aircue.android.safety.IntRect(0, 0, 1080, 2400),
                rotation = 0,
                geometryEpoch = 1L
            )
            override val captureNanos: Long = 0L
            override val generation: Long = 1L
            override val source: String = "media_projection"
            override fun computeDownsampledLuma(gridW: Int, gridH: Int): ByteArray = ByteArray(0)
            override fun cropAndAnnotateToJpeg(
                maxEdge: Int,
                quality: Int,
                redCross: com.aircue.android.safety.RedCrossSpec?
            ): ByteArray = byteArrayOf(1, 2, 3)
            override fun close() = Unit
        }
        val encoded = DefaultFrameImageEncoder.encode(fakeFrame, null, 1120, 72, 1_000_000)
        assertEquals(504, encoded.width)
        assertEquals(1120, encoded.height)
        assertEquals(3, encoded.jpegBytes.size)
    }

    @Test
    fun streamOptionsAllowlistResponsesPromptCacheKeyThinkingDisableAndDynamicMaxTokens() = runBlocking {
        assertTrue(OpenAiCompatibleClient.supportsChatStreamIncludeUsage("https://api.openai.com/v1"))
        assertTrue(OpenAiCompatibleClient.supportsChatStreamIncludeUsage("https://api.deepseek.com/v1"))
        assertTrue(OpenAiCompatibleClient.supportsChatStreamIncludeUsage("https://dashscope.aliyuncs.com/compatible-mode/v1"))
        assertTrue(OpenAiCompatibleClient.supportsChatStreamIncludeUsage("https://ark.cn-beijing.volces.com/api/v3"))
        assertTrue(OpenAiCompatibleClient.supportsChatStreamIncludeUsage("https://open.bigmodel.cn/api/paas/v4"))
        assertTrue(OpenAiCompatibleClient.supportsChatStreamIncludeUsage("https://api.siliconflow.cn/v1"))
        assertFalse(OpenAiCompatibleClient.supportsChatStreamIncludeUsage("https://evilopenai.com/v1"))
        assertFalse(OpenAiCompatibleClient.supportsChatStreamIncludeUsage("https://relay.example.com/v1"))
        assertFalse(OpenAiCompatibleClient.supportsChatStreamIncludeUsage("http://127.0.0.1:8080/v1"))

        val client = OpenAiCompatibleClient()
        val env = ModelRequestEnvelope(
            immutableSystemPrompt = "immutable-sys",
            immutableToolsJson = "[]",
            committedTurns = emptyList(),
            probeTurn = ProbeTurn(text = "go"),
            coordinateMode = CoordinateMode.NORMALIZED_1000
        )
        val chatPreset = ProviderPreset(
            id = "p",
            name = "OpenAI",
            baseUrl = "https://api.openai.com/v1",
            apiProtocol = ApiProtocol.CHAT,
            model = "gpt-4.1-mini",
            thinking = ThinkingMode.OFF
        )
        val chatBody = client.buildRequestBodyJson(chatPreset, env, useTools = true, enableParallel = false, includeStreamOptions = true)
        assertTrue(chatBody.contains("\"max_tokens\":512"))
        assertTrue(chatBody.contains("\"reasoning_effort\":\"none\""))

        val reflectBody = client.buildRequestBodyJson(chatPreset, env.copy(isReflection = true), useTools = true, enableParallel = false, includeStreamOptions = true)
        assertTrue(reflectBody.contains("\"max_tokens\":1024"))

        val thinkingBody = client.buildRequestBodyJson(chatPreset.copy(thinking = ThinkingMode.MEDIUM), env, useTools = true, enableParallel = false, includeStreamOptions = true)
        assertTrue(thinkingBody.contains("\"max_tokens\":4096"))

        val respPreset = chatPreset.copy(apiProtocol = ApiProtocol.RESPONSES)
        val respBody1 = client.buildRequestBodyJson(respPreset, env, useTools = true, enableParallel = false, includeStreamOptions = false)
        val respBody2 = client.buildRequestBodyJson(respPreset, env.copy(probeTurn = ProbeTurn(text = "next")), useTools = true, enableParallel = false, includeStreamOptions = false)
        assertTrue(respBody1.contains("\"store\":false"))
        assertTrue(respBody1.contains("\"reasoning\":{\"effort\":\"none\"}"))
        assertTrue(respBody1.contains("\"max_output_tokens\":512"))
        assertTrue(respBody1.contains("\"prompt_cache_key\":\"aircue-"))
        val keyRegex = Regex("\"prompt_cache_key\":\"(aircue-[0-9a-f]+)\"")
        assertEquals(keyRegex.find(respBody1)!!.groupValues[1], keyRegex.find(respBody2)!!.groupValues[1])

        // Non-whitelisted relay must NOT receive stream_options, and HTTP 400 downgrades strip store/cache_key/reasoning_effort.
        val capturedBodies = mutableListOf<String>()
        val downgradeHttp = okhttp3.OkHttpClient.Builder()
            .addInterceptor { chain ->
                val buf = okio.Buffer()
                chain.request().body?.writeTo(buf)
                val bodyStr = buf.readUtf8()
                capturedBodies.add(bodyStr)
                val code = if (capturedBodies.size == 1) 400 else 200
                val payload = if (code == 400) {
                    """{"error":{"message":"unknown parameter prompt_cache_key"}}"""
                } else {
                    "data: {\"type\":\"response.completed\",\"response\":{\"status\":\"completed\",\"output\":[{\"type\":\"message\",\"status\":\"completed\",\"content\":[{\"type\":\"output_text\",\"text\":\"ok\"}]}]}}\n\n"
                }
                okhttp3.Response.Builder()
                    .request(chain.request())
                    .protocol(okhttp3.Protocol.HTTP_1_1)
                    .code(code)
                    .message(if (code == 400) "Bad Request" else "OK")
                    .body(payload.toResponseBody((if (code == 400) "application/json" else "text/event-stream").toMediaType()))
                    .build()
            }
            .build()
        val downgradeProfile = ModelProfile(
            name = "resp-relay",
            providers = listOf(respPreset.copy(baseUrl = "http://127.0.0.1:8080/v1")),
            activeProviderId = "p"
        )
        val completed = OpenAiCompatibleClient(httpClient = downgradeHttp).streamTurn(downgradeProfile, "", env)
        assertEquals("ok", completed.text)
        assertEquals(2, capturedBodies.size)
        assertTrue(capturedBodies[0].contains("\"prompt_cache_key\""))
        assertFalse(capturedBodies[1].contains("\"prompt_cache_key\""))
        assertTrue(capturedBodies[1].contains("\"store\":false"))
    }

    @Test
    fun sseEarlyExitAndTruncationExpansionAndWarmUpBehavior() = runBlocking {
        // 1) SSE early exit on /responses stops before reading trailing invalid chunk (no [DONE] needed).
        val earlySse =
            "data: {\"type\":\"response.completed\",\"response\":{\"status\":\"completed\",\"output\":[{\"type\":\"message\",\"status\":\"completed\",\"content\":[{\"type\":\"output_text\",\"text\":\"done\"}]}]}}\n\n" +
                "data: {not-valid-json-must-not-be-read\n\n"
        val earlyHttp = okhttp3.OkHttpClient.Builder()
            .addInterceptor { chain ->
                okhttp3.Response.Builder()
                    .request(chain.request())
                    .protocol(okhttp3.Protocol.HTTP_1_1)
                    .code(200)
                    .message("OK")
                    .body(earlySse.toResponseBody("text/event-stream".toMediaType()))
                    .build()
            }
            .build()
        val env = ModelRequestEnvelope(
            immutableSystemPrompt = "sys",
            immutableToolsJson = "[]",
            committedTurns = emptyList(),
            probeTurn = ProbeTurn(text = "go"),
            coordinateMode = CoordinateMode.NORMALIZED_1000
        )
        val respProfile = ModelProfile(
            name = "early",
            providers = listOf(
                ProviderPreset(
                    id = "p",
                    name = "Local",
                    baseUrl = "http://127.0.0.1:8080/v1",
                    apiProtocol = ApiProtocol.RESPONSES,
                    model = "test-vl",
                    thinking = ThinkingMode.OFF
                )
            ),
            activeProviderId = "p"
        )
        val earlyCompleted = OpenAiCompatibleClient(httpClient = earlyHttp).streamTurn(respProfile, "", env)
        assertEquals("done", earlyCompleted.text)

        // 2) Truncated non-thinking reply expands max_tokens once (512 -> 1536).
        val seenBodies = mutableListOf<String>()
        val truncHttp = okhttp3.OkHttpClient.Builder()
            .addInterceptor { chain ->
                val buf = okio.Buffer()
                chain.request().body?.writeTo(buf)
                seenBodies.add(buf.readUtf8())
                val sse = if (seenBodies.size == 1) {
                    "data: {\"choices\":[{\"delta\":{\"content\":\"{\\\"kind\\\":\"},\"finish_reason\":\"length\"}]}\n\n"
                } else {
                    "data: {\"choices\":[{\"delta\":{\"content\":\"ok\"},\"finish_reason\":\"stop\"}]}\n\n"
                }
                okhttp3.Response.Builder()
                    .request(chain.request())
                    .protocol(okhttp3.Protocol.HTTP_1_1)
                    .code(200)
                    .message("OK")
                    .body(sse.toResponseBody("text/event-stream".toMediaType()))
                    .build()
            }
            .build()
        val chatProfile = respProfile.copy(
            providers = listOf(respProfile.activeProvider.copy(apiProtocol = ApiProtocol.CHAT))
        )
        val expanded = OpenAiCompatibleClient(httpClient = truncHttp).streamTurn(chatProfile, "", env)
        assertEquals("ok", expanded.text)
        assertEquals(2, seenBodies.size)
        assertFalse("local relay must not send stream_options", seenBodies[0].contains("stream_options"))
        assertTrue(seenBodies[0].contains("\"max_tokens\":512"))
        assertTrue(seenBodies[1].contains("\"max_tokens\":1536"))

        // 3) warmUp enforces HEAD /models, 25s cooldown, and 600s 4xx backoff without throwing.
        val clock = AtomicLong(1_000_000_000L)
        val warmHits = java.util.concurrent.atomic.AtomicInteger(0)
        val warmLatch = java.util.concurrent.CountDownLatch(1)
        val warmHttp = okhttp3.OkHttpClient.Builder()
            .addInterceptor { chain ->
                assertEquals("HEAD", chain.request().method)
                assertTrue(chain.request().url.encodedPath.endsWith("/models"))
                val n = warmHits.incrementAndGet()
                warmLatch.countDown()
                okhttp3.Response.Builder()
                    .request(chain.request())
                    .protocol(okhttp3.Protocol.HTTP_1_1)
                    .code(if (n == 1) 404 else 200)
                    .message("Resp")
                    .body(ByteArray(0).toResponseBody(null))
                    .build()
            }
            .build()
        val warmClient = OpenAiCompatibleClient(httpClient = warmHttp, nanoClock = { clock.get() })
        warmClient.warmUp(chatProfile, "sk-warm-test")
        assertTrue(warmLatch.await(3, java.util.concurrent.TimeUnit.SECONDS))
        Thread.sleep(50)
        // Inside 25s cooldown -> ignored
        clock.addAndGet(10_000_000_000L)
        warmClient.warmUp(chatProfile, "sk-warm-test")
        // Past 25s cooldown, still inside 600s 4xx backoff -> ignored
        clock.addAndGet(30_000_000_000L)
        warmClient.warmUp(chatProfile, "sk-warm-test")
        Thread.sleep(50)
        assertEquals(1, warmHits.get())
        // Realtime profile -> skipped safely
        warmClient.warmUp(
            chatProfile.copy(providers = listOf(chatProfile.activeProvider.copy(apiProtocol = ApiProtocol.REALTIME))),
            "sk-warm-test"
        )
        Thread.sleep(50)
        assertEquals(1, warmHits.get())
    }

    @Test
    fun replyAccumulatorOutputIndexCorrelationAndMicroBatchToolNameFallbackWork() = runBlocking {
        // 1) Responses streaming events missing item_id/call_id correlate safely via output_index in micro-batch mode.
        val acc = ReplyAccumulator(allowMicroBatch = true)
        acc.addJsonChunk("""{"type":"response.output_item.added","output_index":1,"item":{"type":"function_call","name":" operate "}}""")
        acc.addJsonChunk("""{"type":"response.function_call_arguments.delta","output_index":1,"delta":"{\"kind\":\"wait\","}""")
        acc.addJsonChunk("""{"type":"response.function_call_arguments.delta","output_index":1,"delta":"\"ms\":200}"}""")
        acc.addJsonChunk("""{"type":"response.function_call_arguments.done","output_index":1,"arguments":"{\"kind\":\"wait\",\"ms\":200}"}""")
        assertEquals(1, acc.toolCalls().size)
        assertEquals("operate", acc.toolCalls()[0].name)
        assertEquals("""{"kind":"wait","ms":200}""", acc.toolCalls()[0].argumentsJson)

        // 2) Undeclared tool name includes sanitized name in exception message for fast diagnosis.
        var badNameErr = ""
        try {
            ReplyAccumulator(allowMicroBatch = true).addJsonChunk(
                """{"type":"response.output_item.added","output_index":0,"item":{"type":"function_call","name":"click_bad!"}}"""
            )
        } catch (e: ModelFormatException) {
            badNameErr = e.message.orEmpty()
        }
        assertTrue("Expected sanitized tool name in error: $badNameErr", badNameErr.contains("click_bad"))

        // 3) Under allowMicroBatch=true, undeclared tool name retries ONCE with forced tool_choice="operate" (parallel off).
        val bodies = mutableListOf<String>()
        val fallbackHttp = okhttp3.OkHttpClient.Builder()
            .addInterceptor { chain ->
                val buf = okio.Buffer()
                chain.request().body?.writeTo(buf)
                bodies.add(buf.readUtf8())
                val sse = if (bodies.size == 1) {
                    "data: {\"type\":\"response.output_item.added\",\"output_index\":0,\"item\":{\"type\":\"function_call\",\"id\":\"fc_1\",\"call_id\":\"call_1\",\"name\":\"click\",\"arguments\":\"{\\\"kind\\\":\\\"click\\\"}\"}}\n\n"
                } else {
                    "data: {\"type\":\"response.completed\",\"response\":{\"status\":\"completed\",\"output\":[{\"type\":\"function_call\",\"status\":\"completed\",\"id\":\"fc_2\",\"call_id\":\"call_2\",\"name\":\"operate\",\"arguments\":\"{\\\"kind\\\":\\\"wait\\\",\\\"ms\\\":100}\"}]}}\n\n"
                }
                okhttp3.Response.Builder()
                    .request(chain.request())
                    .protocol(okhttp3.Protocol.HTTP_1_1)
                    .code(200)
                    .message("OK")
                    .body(sse.toResponseBody("text/event-stream".toMediaType()))
                    .build()
            }
            .build()
        val respProfile = ModelProfile(
            name = "fallback",
            providers = listOf(
                ProviderPreset(
                    id = "p",
                    name = "Local",
                    baseUrl = "http://127.0.0.1:8080/v1",
                    apiProtocol = ApiProtocol.RESPONSES,
                    model = "deepseek-v4.1-flash-1214",
                    thinking = ThinkingMode.OFF
                )
            ),
            activeProviderId = "p"
        )
        val env = ModelRequestEnvelope(
            immutableSystemPrompt = "sys",
            immutableToolsJson = "[]",
            committedTurns = emptyList(),
            probeTurn = ProbeTurn(text = "go"),
            allowMicroBatch = true,
            coordinateMode = CoordinateMode.IMAGE_PIXELS
        )
        val completed = OpenAiCompatibleClient(httpClient = fallbackHttp).streamTurn(respProfile, "", env)
        assertEquals(2, bodies.size)
        assertTrue("1st attempt should enable parallel micro-batch", bodies[0].contains("\"parallel_tool_calls\":true"))
        assertTrue("2nd attempt should force operate tool_choice", bodies[1].contains("\"name\":\"operate\"") && bodies[1].contains("\"type\":\"function\""))
        assertEquals("operate", completed.toolCalls.first().name)
    }

    @Test
    fun http400NeverBlindlyStripsStoreAndScopesThinkingDisablePerEndpointAndModel() = runBlocking {
        val env = ModelRequestEnvelope(
            immutableSystemPrompt = "sys",
            immutableToolsJson = """[{"name":"operate"}]""",
            committedTurns = emptyList(),
            probeTurn = ProbeTurn(text = "go"),
            coordinateMode = CoordinateMode.NORMALIZED_1000
        )

        // 1) computePromptCacheKey incorporates immutableToolsJson.
        val k1 = OpenAiCompatibleClient.computePromptCacheKey("https://api.openai.com/v1", "gpt-4.1-mini", "sys", """[{"a":1}]""")
        val k2 = OpenAiCompatibleClient.computePromptCacheKey("https://api.openai.com/v1", "gpt-4.1-mini", "sys", """[{"a":2}]""")
        assertTrue("cache key must differ when toolsJson changes", k1 != k2)

        // 2) Generic 400 / non-downgradeable 400 / "restore" word must NEVER strip store:false or retry.
        val genericMessages = listOf(
            """{"error":{"message":"malformed request body"}}""",
            """{"error":{"message":"failed to restore session"}}""",
            """{"error":{"message":"context_length exceeded"}}""",
            """{"error":{"message":"invalid_image payload"}}""",
            """{"error":{"message":"model_not_found"}}""",
        )
        for (errBody in genericMessages) {
            val seen = mutableListOf<String>()
            val http = okhttp3.OkHttpClient.Builder()
                .addInterceptor { chain ->
                    val buf = okio.Buffer()
                    chain.request().body?.writeTo(buf)
                    seen.add(buf.readUtf8())
                    okhttp3.Response.Builder()
                        .request(chain.request())
                        .protocol(okhttp3.Protocol.HTTP_1_1)
                        .code(400)
                        .message("Bad Request")
                        .body(errBody.toResponseBody("application/json".toMediaType()))
                        .build()
                }
                .build()
            val timeline = com.aircue.android.telemetry.LatencyTimeline()
            val profile = ModelProfile(
                name = "generic400",
                providers = listOf(
                    ProviderPreset(
                        id = "p",
                        name = "Local",
                        baseUrl = "http://127.0.0.1:8080/v1",
                        apiProtocol = ApiProtocol.RESPONSES,
                        model = "gpt-4.1-mini",
                        thinking = ThinkingMode.OFF
                    )
                ),
                activeProviderId = "p"
            )
            var thrown: HttpStatusRejectedException? = null
            try {
                OpenAiCompatibleClient(httpClient = http, telemetry = timeline).streamTurn(profile, "", env)
            } catch (e: HttpStatusRejectedException) {
                thrown = e
            }
            assertNotNull("Expected 400 fail-fast for $errBody", thrown)
            assertEquals("Must NOT retry blind 400 for $errBody", 1, seen.size)
            assertTrue("Must keep store:false on $errBody", seen[0].contains("\"store\":false"))
            assertEquals(
                "0L error event must NOT pollute T6_MODEL_TOTAL benchmark stats",
                0,
                timeline.report.stageStats().firstOrNull { it.stage == com.aircue.android.telemetry.LatencyStage.T6_MODEL_TOTAL }?.count ?: 0
            )
            timeline.close()
        }

        // 3) thinkingDisableRejectedEndpoints is scoped by endpoint|model.
        val seenByModel = mutableListOf<Pair<String, String>>()
        val scopedHttp = okhttp3.OkHttpClient.Builder()
            .addInterceptor { chain ->
                val buf = okio.Buffer()
                chain.request().body?.writeTo(buf)
                val bodyStr = buf.readUtf8()
                val isModelA = bodyStr.contains("\"model\":\"model-a\"")
                val hasReasoning = bodyStr.contains("\"reasoning\"")
                seenByModel.add((if (isModelA) "a" else "b") to bodyStr)
                val code = if (isModelA && hasReasoning) 400 else 200
                val payload = if (code == 400) {
                    """{"error":{"message":"unsupported parameter: reasoning"}}"""
                } else {
                    "data: {\"type\":\"response.completed\",\"response\":{\"status\":\"completed\",\"output\":[{\"type\":\"message\",\"status\":\"completed\",\"content\":[{\"type\":\"output_text\",\"text\":\"ok\"}]}]}}\n\n"
                }
                okhttp3.Response.Builder()
                    .request(chain.request())
                    .protocol(okhttp3.Protocol.HTTP_1_1)
                    .code(code)
                    .message(if (code == 400) "Bad Request" else "OK")
                    .body(payload.toResponseBody((if (code == 400) "application/json" else "text/event-stream").toMediaType()))
                    .build()
            }
            .build()
        val scopedClient = OpenAiCompatibleClient(httpClient = scopedHttp)
        val capsWithThinking = ProviderCapabilities(
            supportsThinking = true,
            supportsThinkingDisable = true,
            thinkingParameterStyle = ThinkingStyle.REASONING_EFFORT
        )
        val profileA = ModelProfile(
            name = "a",
            providers = listOf(
                ProviderPreset(
                    id = "p",
                    name = "Local",
                    baseUrl = "http://127.0.0.1:8080/v1",
                    apiProtocol = ApiProtocol.RESPONSES,
                    model = "model-a",
                    thinking = ThinkingMode.OFF,
                    capabilities = capsWithThinking
                )
            ),
            activeProviderId = "p"
        )
        val profileB = profileA.copy(
            name = "b",
            providers = listOf(profileA.activeProvider.copy(model = "model-b"))
        )
        scopedClient.streamTurn(profileA, "", env)
        scopedClient.streamTurn(profileB, "", env)
        scopedClient.streamTurn(profileA, "", env)
        assertTrue(seenByModel[0].second.contains("\"reasoning\":{\"effort\":\"none\"}"))
        assertFalse(seenByModel[1].second.contains("\"reasoning\""))
        assertTrue("model-b must still send reasoning.effort=none", seenByModel[2].second.contains("\"reasoning\":{\"effort\":\"none\"}"))
        assertFalse("model-a must remember its own rejection", seenByModel[3].second.contains("\"reasoning\""))

        // 4) Think-Rescue runs inside the same 400 downgrade loop when switching thinking=OFF triggers reasoning error.
        val rescueBodies = mutableListOf<String>()
        val rescueHttp = okhttp3.OkHttpClient.Builder()
            .addInterceptor { chain ->
                val buf = okio.Buffer()
                chain.request().body?.writeTo(buf)
                val bodyStr = buf.readUtf8()
                rescueBodies.add(bodyStr)
                when (rescueBodies.size) {
                    1 -> okhttp3.Response.Builder()
                        .request(chain.request())
                        .protocol(okhttp3.Protocol.HTTP_1_1)
                        .code(200)
                        .message("OK")
                        .body(
                            "data: {\"type\":\"response.incomplete\",\"response\":{\"incomplete_details\":{\"reason\":\"max_output_tokens\"},\"output\":[{\"type\":\"reasoning\",\"summary\":[{\"text\":\"draft plan\"}]}]}}\n\n"
                                .toResponseBody("text/event-stream".toMediaType())
                        )
                        .build()
                    2 -> okhttp3.Response.Builder()
                        .request(chain.request())
                        .protocol(okhttp3.Protocol.HTTP_1_1)
                        .code(400)
                        .message("Bad Request")
                        .body("""{"error":{"message":"reasoning effort none not supported"}}""".toResponseBody("application/json".toMediaType()))
                        .build()
                    else -> okhttp3.Response.Builder()
                        .request(chain.request())
                        .protocol(okhttp3.Protocol.HTTP_1_1)
                        .code(200)
                        .message("OK")
                        .body(
                            "data: {\"type\":\"response.completed\",\"response\":{\"status\":\"completed\",\"output\":[{\"type\":\"message\",\"status\":\"completed\",\"content\":[{\"type\":\"output_text\",\"text\":\"rescued\"}]}]}}\n\n"
                                .toResponseBody("text/event-stream".toMediaType())
                        )
                        .build()
                }
            }
            .build()
        val rescueProfile = profileA.copy(
            providers = listOf(profileA.activeProvider.copy(model = "thinker", thinking = ThinkingMode.MEDIUM))
        )
        val rescued = OpenAiCompatibleClient(httpClient = rescueHttp).streamTurn(rescueProfile, "", env)
        assertEquals("rescued", rescued.text)
        assertEquals(3, rescueBodies.size)
        assertTrue(rescueBodies[1].contains("\"reasoning\":{\"effort\":\"none\"}"))
        assertFalse(rescueBodies[2].contains("\"reasoning\""))
    }

    @Test
    fun isRecoverableToolFormatErrorAndReplyAccumulatorHardening() {
        assertTrue(OpenAiCompatibleClient.isRecoverableToolFormatError("模型返回了未声明的工具名（click）。", true))
        assertFalse(OpenAiCompatibleClient.isRecoverableToolFormatError("模型返回了未声明的工具名（click）。", false))
        assertTrue(OpenAiCompatibleClient.isRecoverableToolFormatError("模型单轮微批动作数超过上限（4），已拒绝。", false))
        assertTrue(OpenAiCompatibleClient.isRecoverableToolFormatError("模型试图在同一轮执行多个动作，已拒绝。", false))
        assertFalse(OpenAiCompatibleClient.isRecoverableToolFormatError("动作槽位 call_id/item_id 冲突，已停止。", true))
        assertFalse(OpenAiCompatibleClient.isRecoverableToolFormatError("终态输出存在重复动作槽位，已拒绝。", true))
        assertFalse(OpenAiCompatibleClient.isRecoverableToolFormatError("模型返回了非法的工具调用序号，已拒绝。", true))

        // 1) Reject negative output_index.
        var negRejected = false
        try {
            ReplyAccumulator(allowMicroBatch = true).addJsonChunk(
                """{"type":"response.output_item.added","output_index":-1,"item":{"type":"function_call","name":"operate"}}"""
            )
        } catch (_: ModelFormatException) {
            negRejected = true
        }
        assertTrue("negative output_index must be rejected", negRejected)

        // 2) Single-action mode rejects changed output_index.
        val singleAcc = ReplyAccumulator(allowMicroBatch = false)
        singleAcc.addJsonChunk("""{"type":"response.output_item.added","output_index":0,"item":{"type":"function_call","name":"operate"}}""")
        var idxChangedRejected = false
        try {
            singleAcc.addJsonChunk("""{"type":"response.function_call_arguments.delta","output_index":1,"delta":"{}"}""")
        } catch (_: ModelFormatException) {
            idxChangedRejected = true
        }
        assertTrue("changed output_index in single-action mode must fail closed", idxChangedRejected)

        // 3) Micro-batch mode rejects different item_id/call_id reusing same output_index.
        val batchAcc = ReplyAccumulator(allowMicroBatch = true)
        batchAcc.addJsonChunk("""{"type":"response.output_item.added","output_index":0,"item":{"type":"function_call","id":"fc_1","call_id":"c1","name":"operate"}}""")
        var reusedIdxRejected = false
        try {
            batchAcc.addJsonChunk("""{"type":"response.output_item.added","output_index":0,"item":{"type":"function_call","id":"fc_2","call_id":"c2","name":"operate"}}""")
        } catch (_: ModelFormatException) {
            reusedIdxRejected = true
        }
        assertTrue("same output_index with different item/call id must fail closed", reusedIdxRejected)

        // 4) addResponsesObject preserves raw output_index across non-tool reasoning items.
        val alignedAcc = ReplyAccumulator(allowMicroBatch = false)
        alignedAcc.addJsonChunk("""{"type":"response.output_item.added","output_index":1,"item":{"type":"function_call","id":"fc_1","call_id":"c1","name":"operate","arguments":"{\"kind\":\"wait\",\"ms\":100}"}}""")
        alignedAcc.addJsonChunk("""{"type":"response.completed","response":{"status":"completed","output":[{"type":"reasoning","summary":[{"text":"ok"}]},{"type":"function_call","status":"completed","id":"fc_1","call_id":"c1","name":"operate","arguments":"{\"kind\":\"wait\",\"ms\":100}"}]}}""")
        assertTrue(alignedAcc.ended)
        assertEquals(1, alignedAcc.toolCalls().size)

        // 5) Chat mergeChatToolCalls rejects "o"+"o"+"perate", accepts repeated full "operate", asserts final name.
        val dupPrefix = ReplyAccumulator()
        dupPrefix.addJsonChunk("""{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"c1","function":{"name":"o"}}]}}]}""")
        var prefixRejected = false
        try {
            dupPrefix.addJsonChunk("""{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"c1","function":{"name":"o"}}]}}]}""")
        } catch (_: ModelFormatException) {
            prefixRejected = true
        }
        assertTrue("repeated partial tool name prefix must be rejected", prefixRejected)

        val repeatFull = ReplyAccumulator()
        repeatFull.addJsonChunk("""{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"c1","function":{"name":"operate","arguments":"{\"kind\":"}}]}}]}""")
        repeatFull.addJsonChunk("""{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"c1","function":{"name":"operate","arguments":"\"wait\"}"}}]},"finish_reason":"tool_calls"}]}""")
        assertTrue(repeatFull.ended)
        assertEquals("operate", repeatFull.toolCalls()[0].name)

        val missingName = ReplyAccumulator()
        missingName.addJsonChunk("""{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"c1","function":{"arguments":"{\"kind\":\"wait\"}"}}]}}]}""")
        var missingRejected = false
        try {
            missingName.markSseDone()
        } catch (_: ModelFormatException) {
            missingRejected = true
        }
        assertTrue("markSseDone must reject slot with missing tool name", missingRejected)

        // 6) response.incomplete with max_output_tokens sets finishReason="length" even when reasoningBuf is empty.
        val incAcc = ReplyAccumulator()
        incAcc.addJsonChunk("""{"type":"response.incomplete","response":{"incomplete_details":{"reason":"max_output_tokens"},"output":[]}}""")
        assertFalse(incAcc.ended)
        assertEquals("length", incAcc.finishReason)

        // 7) sanitizeToolNameForError redacts secret-shaped tool names.
        var secretErr = ""
        try {
            ReplyAccumulator().addJsonChunk(
                """{"type":"response.output_item.added","output_index":0,"item":{"type":"function_call","name":"sk-proj-secret1234567890"}}"""
            )
        } catch (e: ModelFormatException) {
            secretErr = e.message.orEmpty()
        }
        assertFalse("tool error must not leak API key", secretErr.contains("sk-proj-"))
        assertTrue("tool error must mark secret as redacted: $secretErr", secretErr.contains("redacted"))
    }

    @Test
    fun replyAccumulatorGuardsEarlyClickNormalizesPcPrefixAndPreservesErrorCodeParam() {
        // Reject non-operate tool name and drag/path payloads containing from/to/points.
        val dragAcc = ReplyAccumulator(allowMicroBatch = false)
        dragAcc.addJsonChunk("""{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"c1","function":{"name":"operate","arguments":"{\"kind\":\"click\",\"from\":{\"x\":10,\"y\":20},\"x\":30,\"y\":40,"}}]}}]}""")
        assertNull(dragAcc.peekEarlyClick())

        // Mixed pc.operate and operate across SSE events in single-action mode must not throw.
        val mixedAcc = ReplyAccumulator(allowMicroBatch = false, allowPcNamespace = true)
        mixedAcc.addJsonChunk("""{"type":"response.output_item.added","output_index":0,"item":{"type":"function_call","id":"fc_1","call_id":"call_1","name":"pc.operate"}}""")
        mixedAcc.addJsonChunk("""{"type":"response.function_call_arguments.done","output_index":0,"item_id":"fc_1","call_id":"call_1","name":"operate","arguments":"{\"kind\":\"wait\",\"ms\":50}"}""")
        mixedAcc.addJsonChunk("""{"type":"response.completed","response":{"status":"completed","output":[{"type":"function_call","status":"completed","id":"fc_1","call_id":"call_1","name":"pc.operate","arguments":"{\"kind\":\"wait\",\"ms\":50}"}]}}""")
        assertTrue(mixedAcc.ended)
        assertEquals("operate", mixedAcc.toolCalls().single().name)

        // response.incomplete checks explicit error object before max_output_tokens.
        val incErrAcc = ReplyAccumulator()
        var incErr = ""
        try {
            incErrAcc.addJsonChunk("""{"type":"response.incomplete","response":{"error":{"code":"quota_err","param":"model","message":"blocked"},"incomplete_details":{"reason":"max_output_tokens"}}}""")
        } catch (e: ModelTransportException) {
            incErr = e.message.orEmpty()
        }
        assertTrue("Expected error code/param preserved: $incErr", incErr.contains("code=quota_err") && incErr.contains("param=model"))

        // response.failed preserves code and param (redacted).
        var failedErr = ""
        try {
            ReplyAccumulator().addJsonChunk("""{"type":"response.failed","response":{"error":{"code":"invalid_request_error","param":"service_tier","message":"bad sk-proj-secret12345678"}}}""")
        } catch (e: ModelTransportException) {
            failedErr = e.message.orEmpty()
        }
        assertTrue(failedErr.contains("code=invalid_request_error"))
        assertTrue(failedErr.contains("param=service_tier"))
        assertFalse(failedErr.contains("sk-proj-secret12345678"))
    }

    @Test
    fun thinkRescueSumsPriorUsageAndBudgetGateSeparatesAuthScopes() = runBlocking {
        // 1) Think-Rescue sums prompt/completion/cached/miss tokens across pass 1 and pass 2.
        var callCount = 0
        val http = okhttp3.OkHttpClient.Builder()
            .addInterceptor { chain ->
                callCount++
                val body = if (callCount == 1) {
                    "data: {\"type\":\"response.incomplete\",\"response\":{\"usage\":{\"input_tokens\":100,\"output_tokens\":40,\"input_tokens_details\":{\"cached_tokens\":30}},\"incomplete_details\":{\"reason\":\"max_output_tokens\"},\"output\":[{\"type\":\"reasoning\",\"summary\":[{\"text\":\"draft\"}]}]}}\n\n"
                } else {
                    "data: {\"type\":\"response.completed\",\"response\":{\"usage\":{\"input_tokens\":120,\"output_tokens\":20,\"input_tokens_details\":{\"cached_tokens\":80}},\"status\":\"completed\",\"output\":[{\"type\":\"message\",\"status\":\"completed\",\"content\":[{\"type\":\"output_text\",\"text\":\"ok\"}]}]}}\n\n"
                }
                okhttp3.Response.Builder()
                    .request(chain.request())
                    .protocol(okhttp3.Protocol.HTTP_1_1)
                    .code(200)
                    .message("OK")
                    .body(body.toResponseBody("text/event-stream".toMediaType()))
                    .build()
            }
            .build()
        val profile = ModelProfile(
            name = "rescue-usage",
            providers = listOf(
                ProviderPreset(
                    id = "p",
                    name = "Local",
                    baseUrl = "http://127.0.0.1:8080/v1",
                    apiProtocol = ApiProtocol.RESPONSES,
                    model = "thinker",
                    thinking = ThinkingMode.MEDIUM,
                )
            ),
            activeProviderId = "p",
        )
        val env = ModelRequestEnvelope(immutableSystemPrompt = "sys", probeTurn = ProbeTurn(text = "go"))
        val completed = OpenAiCompatibleClient(httpClient = http).streamTurn(profile, "", env)
        assertEquals(220, completed.usage.promptTokens)
        assertEquals(60, completed.usage.completionTokens)
        assertEquals(110, completed.usage.cachedPromptTokens)
        assertEquals(110, completed.usage.cacheMissTokens)
        assertTrue(completed.usage.usageAvailable)

        // 2) ForegroundBudgetGate separates SIWC and api_key buckets on the same endpoint.
        val gate = ForegroundBudgetGate()
        gate.recordRateLimit("https://api.openai.com/v1", authScope = "siwc")
        assertTrue(gate.isRateLimited("https://api.openai.com/v1", authScope = "siwc"))
        assertFalse(gate.isRateLimited("https://api.openai.com/v1", authScope = "api_key"))
        assertFalse(gate.isRateLimited("https://api.openai.com/v1"))
    }
}
