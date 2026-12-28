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
}
