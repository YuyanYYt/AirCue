package com.aircue.android.model

import com.aircue.android.safety.CoordinateMode
import com.aircue.android.safety.JsonValue
import com.aircue.android.safety.PlatformFrame
import com.aircue.android.safety.RedCrossSpec
import com.aircue.android.safety.StrictJson
import com.aircue.android.safety.StrictJsonResult
import com.aircue.android.telemetry.LatencyStage
import com.aircue.android.telemetry.LatencyTimeline
import com.aircue.android.telemetry.NanoClock
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.withContext
import okhttp3.Call
import okhttp3.Callback
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import okhttp3.Response
import java.io.ByteArrayOutputStream
import java.io.IOException
import java.io.InputStreamReader
import java.net.URI
import java.nio.charset.StandardCharsets
import java.security.MessageDigest
import java.time.ZonedDateTime
import java.time.format.DateTimeFormatter
import java.util.Base64
import java.util.Locale
import java.util.concurrent.ConcurrentHashMap
import kotlin.coroutines.resume
import kotlin.coroutines.resumeWithException

/**
 * Dual-protocol streaming OpenAI-compatible HTTP client supporting both
 * `/chat/completions` and `/responses` with strict SSE parsing, SharedKV immutable prefix
 * assembly, bounded 429 Retry-After backoff, Think-Rescue on truncated reasoning,
 * and exact cancellation propagation.
 */
class OpenAiCompatibleClient(
    httpClient: OkHttpClient = AirCueHttpClient.shared,
    private val budgetGate: ForegroundBudgetGate = ForegroundBudgetGate(),
    private val telemetry: LatencyTimeline? = null,
    private val nanoClock: NanoClock = NanoClock.SYSTEM,
    private val frameEncoder: FrameImageEncoder = DefaultFrameImageEncoder,
    private val sleepFn: suspend (Long) -> Unit = { kotlinx.coroutines.delay(it) },
    private val onDiagnosticEvent: ((LatencyStage, String, Map<String, String>) -> Unit)? = null
) {
    private val client: OkHttpClient = AirCueHttpClient.withTimeouts(
        base = httpClient,
        connectTimeoutSec = 15,
        readTimeoutSec = 60,
        writeTimeoutSec = 30,
        callTimeoutSec = 90
    )

    private val warmUpClient: OkHttpClient = AirCueHttpClient.withTimeouts(
        base = httpClient,
        connectTimeoutSec = 4,
        readTimeoutSec = 4,
        writeTimeoutSec = 4,
        callTimeoutSec = 4
    )

    private val streamOptionsRejectedEndpoints = ConcurrentHashMap.newKeySet<String>()
    private val parallelToolCallsRejectedEndpoints = ConcurrentHashMap.newKeySet<String>()
    private val responsesStoreRejectedEndpoints = ConcurrentHashMap.newKeySet<String>()
    private val responsesCacheKeyRejectedEndpoints = ConcurrentHashMap.newKeySet<String>()
    private val thinkingDisableRejectedEndpoints = ConcurrentHashMap.newKeySet<String>()
    private val lastHttpWarmAtNanos = ConcurrentHashMap<String, Long>()
    private val blockedHttpWarmUntilNanos = ConcurrentHashMap<String, Long>()

    /**
     * Lightweight HTTP/TLS connection-pool warm-up (`HEAD /models`, zero tokens, zero quota).
     * Enforces a 25s cooldown and a 600s backoff after 4xx responses. Never throws or logs secrets.
     */
    fun warmUp(profile: ModelProfile, apiKey: String) {
        try {
            val preset = profile.activeProvider
            if (preset.apiProtocol.isRealtimeProtocol || preset.baseUrl.isBlank()) return
            val normalizedEndpoint = EndpointValidator.normalize(preset.baseUrl)
            val apiBase = EndpointValidator.httpApiBase(normalizedEndpoint)
            if (apiBase.lowercase(Locale.ROOT).contains("/plan")) return
            val url = "$apiBase/models"
            val cleanKey = apiKey.trim()
            if (cleanKey.any { it.isWhitespace() }) return
            val now = nanoClock.nowNanos()
            val blockedUntil = blockedHttpWarmUntilNanos[url]
            if (blockedUntil != null && blockedUntil - now > 0L) return
            var shouldProbe = false
            lastHttpWarmAtNanos.compute(url) { _, prev ->
                if (prev != null && now - prev < WARM_UP_COOLDOWN_NANOS) {
                    prev
                } else {
                    shouldProbe = true
                    now
                }
            }
            if (!shouldProbe) return
            val reqBuilder = Request.Builder()
                .url(url)
                .head()
            if (cleanKey.isNotEmpty()) {
                reqBuilder.header("Authorization", "Bearer $cleanKey")
            }
            warmUpClient.newCall(reqBuilder.build()).enqueue(object : Callback {
                override fun onFailure(call: Call, e: IOException) = Unit
                override fun onResponse(call: Call, response: Response) {
                    try {
                        if (response.code in 400..499) {
                            blockedHttpWarmUntilNanos[url] = nanoClock.nowNanos() + WARM_UP_4XX_BACKOFF_NANOS
                        }
                    } finally {
                        response.close()
                    }
                }
            })
        } catch (_: Throwable) {
            // Best-effort warm-up must never throw or leak secrets/URLs.
        }
    }

    /**
     * Single-pass resize + optional offscreen red-cross + JPEG encode helper timed under T5.
     */
    fun encodeFrame(
        frame: PlatformFrame,
        pace: Pace,
        redCross: RedCrossSpec? = null,
        maxRawBytes: Int = DEFAULT_MAX_HTTP_IMAGE_BYTES
    ): EncodedFrame {
        val anchor = telemetry?.startAnchor()
        val encoded = frameEncoder.encode(frame, redCross, pace.imageLimit, pace.jpegQuality, maxRawBytes)
        if (anchor != null) {
            telemetry?.record(
                stage = LatencyStage.T5_RESIZE_ANNOTATE_ENCODE,
                anchor = anchor,
                outcome = "${encoded.width}x${encoded.height}:${encoded.jpegBytes.size}B"
            )
        }
        return encoded
    }

    /**
     * Streams one turn against an OpenAI-compatible Chat Completions or Responses endpoint.
     *
     * Guaranteed invariants:
     * - Never modifies [ModelRequestEnvelope.immutableSystemPrompt] or `immutableToolsJson` with dynamic timestamps.
     * - Never follows HTTP redirects (prevents Authorization leak).
     * - Cancels the underlying OkHttp [Call] immediately on coroutine cancellation and rethrows [CancellationException].
     * - Redacts secrets from all error messages and caps server error snippets to 200 chars.
     */
    suspend fun streamTurn(
        profile: ModelProfile,
        apiKey: String,
        envelope: ModelRequestEnvelope,
        onEvent: suspend (ModelStreamEvent) -> Unit = {}
    ): ModelStreamEvent.Completed {
        val preset = profile.activeProvider
        require(!preset.apiProtocol.isRealtimeProtocol) { "实时流 / WebRTC 模式不走 HTTP 请求。" }
        val normalizedEndpoint = EndpointValidator.normalize(preset.baseUrl)
        val cleanKey = apiKey.trim()
        if (!EndpointValidator.isLocalEndpoint(normalizedEndpoint)) {
            require(cleanKey.isNotEmpty() && cleanKey.none { it.isWhitespace() }) {
                "请提供当前供应商的有效 API 密钥。"
            }
        }
        val apiBase = EndpointValidator.httpApiBase(normalizedEndpoint)
        val targetUrl = apiBase + preset.apiProtocol.pathSuffix
        val useTools = envelope.useTools && preset.useToolCalls && preset.capabilities.supportsToolCalls
        val enableParallel = useTools && envelope.allowMicroBatch && !envelope.guideMode &&
            !envelope.isReflection && preset.thinking == ThinkingMode.OFF
        val includeStreamOptions = preset.apiProtocol == ApiProtocol.CHAT &&
            supportsChatStreamIncludeUsage(normalizedEndpoint) &&
            normalizedEndpoint !in streamOptionsRejectedEndpoints
        val includeParallelField = normalizedEndpoint !in parallelToolCallsRejectedEndpoints
        val includeResponsesStore = preset.apiProtocol == ApiProtocol.RESPONSES &&
            normalizedEndpoint !in responsesStoreRejectedEndpoints
        val includePromptCacheKey = preset.apiProtocol == ApiProtocol.RESPONSES &&
            normalizedEndpoint !in responsesCacheKeyRejectedEndpoints
        val thinkingKey = thinkingDisableKey(normalizedEndpoint, preset.model)
        val includeThinkingDisable = thinkingKey !in thinkingDisableRejectedEndpoints
        val cacheKey = if (preset.apiProtocol == ApiProtocol.RESPONSES) {
            computePromptCacheKey(
                endpointKey = normalizedEndpoint,
                model = preset.model,
                systemPrompt = envelope.immutableSystemPrompt,
                toolsJson = envelope.immutableToolsJson.orEmpty()
            )
        } else {
            null
        }

        return budgetGate.withForeground(normalizedEndpoint) {
            val downgradeState = DowngradeState(
                usedStreamOptions = includeStreamOptions,
                usedParallelField = includeParallelField,
                usedResponsesStore = includeResponsesStore,
                usedPromptCacheKey = includePromptCacheKey,
                usedThinkingDisable = includeThinkingDisable
            )
            val initialAttempt = executeWithDowngradeLoop(
                targetUrl = targetUrl,
                apiKey = cleanKey,
                normalizedEndpoint = normalizedEndpoint,
                thinkingKey = thinkingKey,
                preset = preset,
                envelope = envelope,
                useTools = useTools,
                initialEnableParallel = enableParallel,
                cacheKey = cacheKey,
                rescueReasoningText = null,
                allowParallelFormatFallback = true,
                state = downgradeState,
                onEvent = onEvent
            )
            var initial = initialAttempt.result
            val effectiveEnableParallel = initialAttempt.effectiveEnableParallel

            // Think-Rescue: never execute truncated output; run one non-thinking rescue pass
            // inside the same HTTP 400 downgrade loop so newly added thinking-disable fields downgrade cleanly.
            val needsRescue = initial.reasoningText.isNotBlank() &&
                (initial.finishReason == "length" || !initial.hasVisibleActionOrText)
            if (needsRescue) {
                val rescueEnvelope = envelope.copy(
                    allowMicroBatch = false,
                    maxOutputTokens = THINK_RESCUE_MAX_TOKENS
                )
                initial = executeWithDowngradeLoop(
                    targetUrl = targetUrl,
                    apiKey = cleanKey,
                    normalizedEndpoint = normalizedEndpoint,
                    thinkingKey = thinkingKey,
                    preset = preset.copy(thinking = ThinkingMode.OFF),
                    envelope = rescueEnvelope,
                    useTools = useTools,
                    initialEnableParallel = false,
                    cacheKey = cacheKey,
                    rescueReasoningText = initial.reasoningText,
                    allowParallelFormatFallback = false,
                    state = downgradeState,
                    onEvent = onEvent
                ).result
            } else if (initial.finishReason == "length") {
                val currentLimit = defaultMaxOutputTokens(preset, envelope)
                val expandedLimit = if (preset.thinking != ThinkingMode.OFF) 6144 else 1536
                if (expandedLimit > currentLimit) {
                    initial = executeWithDowngradeLoop(
                        targetUrl = targetUrl,
                        apiKey = cleanKey,
                        normalizedEndpoint = normalizedEndpoint,
                        thinkingKey = thinkingKey,
                        preset = preset,
                        envelope = envelope.copy(maxOutputTokens = expandedLimit),
                        useTools = useTools,
                        initialEnableParallel = effectiveEnableParallel,
                        cacheKey = cacheKey,
                        rescueReasoningText = null,
                        allowParallelFormatFallback = false,
                        state = downgradeState,
                        onEvent = onEvent
                    ).result
                }
            }

            if (initial.usage.usageAvailable) {
                onEvent(ModelStreamEvent.Usage(initial.usage))
                telemetry?.recordTokenUsage(
                    promptTokens = initial.usage.promptTokens.toLong(),
                    completionTokens = initial.usage.completionTokens.toLong(),
                    cachedTokens = initial.usage.cachedPromptTokens.toLong(),
                    cacheMissTokens = initial.usage.cacheMissTokens.toLong(),
                    isVoiceChannel = false,
                    usageAvailable = true
                )
            }
            if (envelope.siteEvidence) {
                initial.siteStatus?.let { onEvent(ModelStreamEvent.SiteStatus(it)) }
            }
            val (intent, thought, target) = initial.thinkingMeta
            if (intent != null || thought != null || target != null) {
                onEvent(ModelStreamEvent.ThinkingMeta(intent, thought, target))
            }
            val completed = ModelStreamEvent.Completed(
                rawAssistantReply = initial.rawAssistantReply,
                toolCalls = initial.toolCalls,
                text = initial.text,
                reasoningText = initial.reasoningText,
                finishReason = initial.finishReason ?: if (initial.ended) "stop" else "incomplete",
                usage = initial.usage,
                ttftMs = initial.ttftMs,
                totalMs = initial.totalMs
            )
            onEvent(completed)
            completed
        }
    }

    /**
     * Builds the deterministic request JSON payload (exposed internally for SharedKV prefix unit tests).
     */
    internal fun buildRequestBodyJson(
        preset: ProviderPreset,
        envelope: ModelRequestEnvelope,
        useTools: Boolean,
        enableParallel: Boolean,
        includeStreamOptions: Boolean,
        rescueReasoningText: String? = null,
        includeParallelToolCalls: Boolean = true,
        includeResponsesStore: Boolean = true,
        includePromptCacheKey: Boolean = true,
        promptCacheKey: String? = null,
        includeThinkingDisable: Boolean = true,
    ): String {
        val obj = when (preset.apiProtocol) {
            ApiProtocol.CHAT -> buildChatBody(
                preset, envelope, useTools, enableParallel, includeStreamOptions,
                includeParallelToolCalls, includeThinkingDisable, rescueReasoningText
            )
            ApiProtocol.RESPONSES -> {
                val resolvedCacheKey = if (includePromptCacheKey) {
                    promptCacheKey ?: computePromptCacheKey(
                        endpointKey = runCatching { EndpointValidator.normalize(preset.baseUrl) }.getOrDefault(preset.baseUrl),
                        model = preset.model,
                        systemPrompt = envelope.immutableSystemPrompt,
                        toolsJson = envelope.immutableToolsJson.orEmpty()
                    )
                } else {
                    null
                }
                buildResponsesBody(
                    preset, envelope, useTools, enableParallel, includeParallelToolCalls,
                    includeResponsesStore, resolvedCacheKey, includeThinkingDisable, rescueReasoningText
                )
            }
            ApiProtocol.REALTIME, ApiProtocol.WEBRTC -> throw IllegalArgumentException("实时协议不走 HTTP 请求。")
        }
        return StrictJson.stringify(obj, sortObjectKeys = true)
    }

    private fun defaultMaxOutputTokens(preset: ProviderPreset, envelope: ModelRequestEnvelope): Int =
        envelope.maxOutputTokens ?: when {
            preset.thinking != ThinkingMode.OFF -> 4096
            envelope.isReflection -> 1024
            envelope.allowMicroBatch -> 1024
            else -> 512
        }

    private fun buildChatBody(
        preset: ProviderPreset,
        envelope: ModelRequestEnvelope,
        useTools: Boolean,
        enableParallel: Boolean,
        includeStreamOptions: Boolean,
        includeParallelToolCalls: Boolean,
        includeThinkingDisable: Boolean,
        rescueReasoningText: String?
    ): JsonValue.Obj {
        val messages = mutableListOf<JsonValue>()
        messages.add(
            StrictJson.objOf(
                "role" to JsonValue.Str("system"),
                "content" to JsonValue.Str(envelope.immutableSystemPrompt)
            )
        )
        for (turn in envelope.committedTurns) {
            messages.add(
                StrictJson.objOf(
                    "role" to JsonValue.Str(if (turn.role == TurnRole.USER) "user" else "assistant"),
                    "content" to JsonValue.Str(turn.text)
                )
            )
        }
        messages.add(buildChatProbeMessage(envelope.probeTurn, envelope.coordinateMode))
        if (!rescueReasoningText.isNullOrBlank()) {
            messages.add(
                StrictJson.objOf(
                    "role" to JsonValue.Str("assistant"),
                    "content" to JsonValue.Str("（已完成的推理草稿）\n${rescueReasoningText.takeLast(1800)}")
                )
            )
            messages.add(
                StrictJson.objOf(
                    "role" to JsonValue.Str("user"),
                    "content" to JsonValue.Str("请直接依据上述推理输出唯一合法动作，不再展开思考。")
                )
            )
        }
        val fields = LinkedHashMap<String, JsonValue>()
        fields["model"] = JsonValue.Str(preset.model)
        fields["messages"] = JsonValue.Arr(messages)
        fields["stream"] = JsonValue.Bool(true)
        fields["temperature"] = JsonValue.NumDouble(preset.capabilities.fixedTemperature ?: 0.0)
        val maxTok = defaultMaxOutputTokens(preset, envelope)
        fields["max_tokens"] = JsonValue.NumInt(maxTok.toLong())
        if (includeStreamOptions) {
            fields["stream_options"] = StrictJson.objOf("include_usage" to JsonValue.Bool(true))
        }
        attachChatThinking(preset, fields, includeThinkingDisable)
        if (useTools) {
            val toolsArr = parseOrBuildTools(
                rawToolsJson = envelope.immutableToolsJson,
                apiProtocol = ApiProtocol.CHAT,
                envelope = envelope
            )
            fields["tools"] = toolsArr
            when {
                envelope.isReflection -> {
                    if (includeParallelToolCalls) fields["parallel_tool_calls"] = JsonValue.Bool(false)
                    fields["tool_choice"] = JsonValue.Str("auto")
                }
                enableParallel -> {
                    if (includeParallelToolCalls) fields["parallel_tool_calls"] = JsonValue.Bool(true)
                    fields["tool_choice"] = JsonValue.Str("auto")
                }
                preset.thinking == ThinkingMode.OFF && preset.capabilities.forcedToolChoiceSupported -> {
                    fields["tool_choice"] = StrictJson.objOf(
                        "type" to JsonValue.Str("function"),
                        "function" to StrictJson.objOf("name" to JsonValue.Str(ModelPromptBuilder.TOOL_NAME))
                    )
                }
                else -> {
                    if (includeParallelToolCalls) fields["parallel_tool_calls"] = JsonValue.Bool(false)
                    fields["tool_choice"] = JsonValue.Str("auto")
                }
            }
        } else if (envelope.requireStructuredJsonOutput || !envelope.useTools) {
            fields["response_format"] = StrictJson.objOf("type" to JsonValue.Str("json_object"))
        }
        return JsonValue.Obj(fields)
    }

    private fun buildResponsesBody(
        preset: ProviderPreset,
        envelope: ModelRequestEnvelope,
        useTools: Boolean,
        enableParallel: Boolean,
        includeParallelToolCalls: Boolean,
        includeResponsesStore: Boolean,
        promptCacheKey: String?,
        includeThinkingDisable: Boolean,
        rescueReasoningText: String?
    ): JsonValue.Obj {
        val input = mutableListOf<JsonValue>()
        for (turn in envelope.committedTurns) {
            input.add(
                StrictJson.objOf(
                    "role" to JsonValue.Str(if (turn.role == TurnRole.USER) "user" else "assistant"),
                    "content" to JsonValue.Str(turn.text)
                )
            )
        }
        input.add(buildResponsesProbeMessage(envelope.probeTurn, envelope.coordinateMode))
        if (!rescueReasoningText.isNullOrBlank()) {
            input.add(
                StrictJson.objOf(
                    "role" to JsonValue.Str("assistant"),
                    "content" to JsonValue.Str("（已完成的推理草稿）\n${rescueReasoningText.takeLast(1800)}")
                )
            )
            input.add(
                StrictJson.objOf(
                    "role" to JsonValue.Str("user"),
                    "content" to JsonValue.Str("请直接依据上述推理输出唯一合法动作，不再展开思考。")
                )
            )
        }
        val fields = LinkedHashMap<String, JsonValue>()
        fields["model"] = JsonValue.Str(preset.model)
        fields["instructions"] = JsonValue.Str(envelope.immutableSystemPrompt)
        fields["input"] = JsonValue.Arr(input)
        fields["stream"] = JsonValue.Bool(true)
        if (includeResponsesStore) {
            fields["store"] = JsonValue.Bool(false)
        }
        if (!promptCacheKey.isNullOrEmpty()) {
            fields["prompt_cache_key"] = JsonValue.Str(promptCacheKey)
        }
        fields["temperature"] = JsonValue.NumDouble(preset.capabilities.fixedTemperature ?: 0.0)
        val maxTok = defaultMaxOutputTokens(preset, envelope)
        fields["max_output_tokens"] = JsonValue.NumInt(maxTok.toLong())
        attachResponsesThinking(preset, fields, includeThinkingDisable)
        if (useTools) {
            fields["tools"] = parseOrBuildTools(
                rawToolsJson = envelope.immutableToolsJson,
                apiProtocol = ApiProtocol.RESPONSES,
                envelope = envelope
            )
            when {
                envelope.isReflection -> {
                    if (includeParallelToolCalls) fields["parallel_tool_calls"] = JsonValue.Bool(false)
                    fields["tool_choice"] = JsonValue.Str("auto")
                }
                enableParallel -> {
                    if (includeParallelToolCalls) fields["parallel_tool_calls"] = JsonValue.Bool(true)
                    fields["tool_choice"] = JsonValue.Str("auto")
                }
                preset.thinking == ThinkingMode.OFF && preset.capabilities.forcedToolChoiceSupported -> {
                    fields["tool_choice"] = StrictJson.objOf(
                        "type" to JsonValue.Str("function"),
                        "name" to JsonValue.Str(ModelPromptBuilder.TOOL_NAME)
                    )
                }
                else -> {
                    if (includeParallelToolCalls) fields["parallel_tool_calls"] = JsonValue.Bool(false)
                    fields["tool_choice"] = JsonValue.Str("auto")
                }
            }
        } else {
            fields["text"] = StrictJson.objOf(
                "format" to StrictJson.objOf("type" to JsonValue.Str("json_object"))
            )
        }
        return JsonValue.Obj(fields)
    }

    private fun buildChatProbeMessage(probe: ProbeTurn, coordinateMode: CoordinateMode): JsonValue.Obj {
        val items = mutableListOf<JsonValue>()
        val dimHint = probe.imageWidth?.let { w ->
            probe.imageHeight?.let { h -> ModelPromptBuilder.probeDimensionHint(w, h, coordinateMode) }
        }
        val effectiveText = if (dimHint != null && !probe.text.contains(dimHint)) {
            "${probe.text}\n$dimHint"
        } else {
            probe.text
        }
        items.add(StrictJson.objOf("type" to JsonValue.Str("text"), "text" to JsonValue.Str(effectiveText)))
        probe.extraImages.forEachIndexed { idx, img ->
            val label = img.label.trim().ifEmpty { "【回顾历史参考帧 #${idx + 1}】" }
            items.add(StrictJson.objOf("type" to JsonValue.Str("text"), "text" to JsonValue.Str(label)))
            items.add(chatImagePart(img.jpegBytes))
        }
        if (probe.previousImageJpeg != null) {
            items.add(StrictJson.objOf("type" to JsonValue.Str("text"), "text" to JsonValue.Str("【上一帧画面（动作前对比）】")))
            items.add(chatImagePart(probe.previousImageJpeg))
            items.add(StrictJson.objOf("type" to JsonValue.Str("text"), "text" to JsonValue.Str("【当前最新画面（请以此帧坐标为准）】")))
        } else if (probe.extraImages.isNotEmpty() && probe.latestImageJpeg != null) {
            items.add(StrictJson.objOf("type" to JsonValue.Str("text"), "text" to JsonValue.Str("【当前最新画面（请以此帧坐标为准）】")))
        }
        probe.latestImageJpeg?.let { items.add(chatImagePart(it)) }
        return StrictJson.objOf("role" to JsonValue.Str("user"), "content" to JsonValue.Arr(items))
    }

    private fun buildResponsesProbeMessage(probe: ProbeTurn, coordinateMode: CoordinateMode): JsonValue.Obj {
        val items = mutableListOf<JsonValue>()
        val dimHint = probe.imageWidth?.let { w ->
            probe.imageHeight?.let { h -> ModelPromptBuilder.probeDimensionHint(w, h, coordinateMode) }
        }
        val effectiveText = if (dimHint != null && !probe.text.contains(dimHint)) {
            "${probe.text}\n$dimHint"
        } else {
            probe.text
        }
        items.add(StrictJson.objOf("type" to JsonValue.Str("input_text"), "text" to JsonValue.Str(effectiveText)))
        probe.extraImages.forEachIndexed { idx, img ->
            val label = img.label.trim().ifEmpty { "【回顾历史参考帧 #${idx + 1}】" }
            items.add(StrictJson.objOf("type" to JsonValue.Str("input_text"), "text" to JsonValue.Str(label)))
            items.add(responsesImagePart(img.jpegBytes))
        }
        if (probe.previousImageJpeg != null) {
            items.add(StrictJson.objOf("type" to JsonValue.Str("input_text"), "text" to JsonValue.Str("【上一帧画面（动作前对比）】")))
            items.add(responsesImagePart(probe.previousImageJpeg))
            items.add(StrictJson.objOf("type" to JsonValue.Str("input_text"), "text" to JsonValue.Str("【当前最新画面（请以此帧坐标为准）】")))
        } else if (probe.extraImages.isNotEmpty() && probe.latestImageJpeg != null) {
            items.add(StrictJson.objOf("type" to JsonValue.Str("input_text"), "text" to JsonValue.Str("【当前最新画面（请以此帧坐标为准）】")))
        }
        probe.latestImageJpeg?.let { items.add(responsesImagePart(it)) }
        return StrictJson.objOf("role" to JsonValue.Str("user"), "content" to JsonValue.Arr(items))
    }

    private fun chatImagePart(jpeg: ByteArray): JsonValue.Obj = StrictJson.objOf(
        "type" to JsonValue.Str("image_url"),
        "image_url" to StrictJson.objOf(
            "url" to JsonValue.Str("data:image/jpeg;base64," + Base64.getEncoder().encodeToString(jpeg))
        )
    )

    private fun responsesImagePart(jpeg: ByteArray): JsonValue.Obj = StrictJson.objOf(
        "type" to JsonValue.Str("input_image"),
        "image_url" to JsonValue.Str("data:image/jpeg;base64," + Base64.getEncoder().encodeToString(jpeg))
    )

    private fun parseOrBuildTools(
        rawToolsJson: String?,
        apiProtocol: ApiProtocol,
        envelope: ModelRequestEnvelope
    ): JsonValue.Arr {
        if (!rawToolsJson.isNullOrBlank()) {
            val res = StrictJson.parse(rawToolsJson, maxBytes = 65_536, maxDepth = 24, maxArrayElements = 32)
            if (res is StrictJsonResult.Success) {
                val arr = res.value.asArrOrNull()
                if (arr != null) return arr
            }
        }
        val tool = when (apiProtocol) {
            ApiProtocol.CHAT -> ModelPromptBuilder.buildChatToolJson(
                guideMode = envelope.guideMode,
                withElements = true,
                siteEvidence = envelope.siteEvidence,
                coordinateMode = envelope.coordinateMode
            )
            ApiProtocol.RESPONSES -> ModelPromptBuilder.buildResponsesToolJson(
                guideMode = envelope.guideMode,
                withElements = true,
                siteEvidence = envelope.siteEvidence,
                coordinateMode = envelope.coordinateMode
            )
            else -> throw IllegalArgumentException("Unsupported HTTP tool protocol")
        }
        return JsonValue.Arr(listOf(tool))
    }

    private fun attachChatThinking(
        preset: ProviderPreset,
        fields: LinkedHashMap<String, JsonValue>,
        includeThinkingDisable: Boolean
    ) {
        if (!preset.capabilities.supportsThinking) return
        val style = preset.capabilities.thinkingParameterStyle
        if (style == ThinkingStyle.NONE) return
        when (preset.thinking) {
            ThinkingMode.PROVIDER_DEFAULT -> Unit
            ThinkingMode.OFF -> if (preset.capabilities.supportsThinkingDisable) {
                when (style) {
                    ThinkingStyle.THINKING_OBJECT -> fields["thinking"] = StrictJson.objOf("type" to JsonValue.Str("disabled"))
                    ThinkingStyle.ENABLE_THINKING -> fields["enable_thinking"] = JsonValue.Bool(false)
                    ThinkingStyle.REASONING_EFFORT -> if (includeThinkingDisable) {
                        fields["reasoning_effort"] = JsonValue.Str("none")
                    }
                    ThinkingStyle.NONE -> Unit
                }
            }
            ThinkingMode.ON -> when (style) {
                ThinkingStyle.THINKING_OBJECT -> fields["thinking"] = StrictJson.objOf("type" to JsonValue.Str("enabled"))
                ThinkingStyle.ENABLE_THINKING -> fields["enable_thinking"] = JsonValue.Bool(true)
                ThinkingStyle.REASONING_EFFORT, ThinkingStyle.NONE -> Unit
            }
            ThinkingMode.LOW, ThinkingMode.MEDIUM, ThinkingMode.HIGH -> {
                fields["reasoning_effort"] = JsonValue.Str(preset.thinking.wireName)
                when (style) {
                    ThinkingStyle.ENABLE_THINKING -> fields["enable_thinking"] = JsonValue.Bool(true)
                    ThinkingStyle.THINKING_OBJECT -> fields["thinking"] = StrictJson.objOf("type" to JsonValue.Str("enabled"))
                    ThinkingStyle.REASONING_EFFORT, ThinkingStyle.NONE -> Unit
                }
            }
        }
    }

    private fun attachResponsesThinking(
        preset: ProviderPreset,
        fields: LinkedHashMap<String, JsonValue>,
        includeThinkingDisable: Boolean
    ) {
        if (!preset.capabilities.supportsThinking) return
        val style = preset.capabilities.thinkingParameterStyle
        if (style == ThinkingStyle.NONE) return
        when (preset.thinking) {
            ThinkingMode.PROVIDER_DEFAULT -> Unit
            ThinkingMode.OFF -> if (preset.capabilities.supportsThinkingDisable) {
                when (style) {
                    ThinkingStyle.THINKING_OBJECT -> fields["thinking"] = StrictJson.objOf("type" to JsonValue.Str("disabled"))
                    ThinkingStyle.ENABLE_THINKING, ThinkingStyle.REASONING_EFFORT -> if (includeThinkingDisable) {
                        fields["reasoning"] = StrictJson.objOf("effort" to JsonValue.Str("none"))
                    }
                    ThinkingStyle.NONE -> Unit
                }
            }
            ThinkingMode.ON -> when (style) {
                ThinkingStyle.THINKING_OBJECT -> fields["thinking"] = StrictJson.objOf("type" to JsonValue.Str("enabled"))
                ThinkingStyle.ENABLE_THINKING, ThinkingStyle.REASONING_EFFORT ->
                    fields["reasoning"] = StrictJson.objOf("effort" to JsonValue.Str("medium"))
                ThinkingStyle.NONE -> Unit
            }
            ThinkingMode.LOW, ThinkingMode.MEDIUM, ThinkingMode.HIGH -> {
                fields["reasoning"] = StrictJson.objOf("effort" to JsonValue.Str(preset.thinking.wireName))
                if (style == ThinkingStyle.THINKING_OBJECT) {
                    fields["thinking"] = StrictJson.objOf("type" to JsonValue.Str("enabled"))
                }
            }
        }
    }

    private data class StreamResult(
        val rawAssistantReply: String,
        val toolCalls: List<ToolCallPayload>,
        val text: String,
        val reasoningText: String,
        val finishReason: String?,
        val ended: Boolean,
        val hasVisibleActionOrText: Boolean,
        val usage: TokenUsage,
        val thinkingMeta: Triple<String?, String?, String?>,
        val siteStatus: String?,
        val ttftMs: Long,
        val totalMs: Long
    )

    private data class DowngradeState(
        var usedStreamOptions: Boolean,
        var usedParallelField: Boolean,
        var usedResponsesStore: Boolean,
        var usedPromptCacheKey: Boolean,
        var usedThinkingDisable: Boolean
    )

    private data class AttemptResult(
        val result: StreamResult,
        val effectiveEnableParallel: Boolean
    )

    private suspend fun executeWithDowngradeLoop(
        targetUrl: String,
        apiKey: String,
        normalizedEndpoint: String,
        thinkingKey: String,
        preset: ProviderPreset,
        envelope: ModelRequestEnvelope,
        useTools: Boolean,
        initialEnableParallel: Boolean,
        cacheKey: String?,
        rescueReasoningText: String?,
        allowParallelFormatFallback: Boolean,
        state: DowngradeState,
        onEvent: suspend (ModelStreamEvent) -> Unit
    ): AttemptResult {
        var downgradedStreamOptions = false
        var downgradedParallelField = false
        var downgradedResponsesStore = false
        var downgradedPromptCacheKey = false
        var downgradedThinkingDisable = false
        var effectiveEnableParallel = initialEnableParallel
        var didParallelFormatFallback = false
        var attemptsLeft = 4
        while (true) {
            val sentParallelField = useTools && state.usedParallelField && (
                effectiveEnableParallel ||
                    envelope.isReflection ||
                    !(preset.thinking == ThinkingMode.OFF && preset.capabilities.forcedToolChoiceSupported)
                )
            val sentResponsesStore = preset.apiProtocol == ApiProtocol.RESPONSES && state.usedResponsesStore
            val sentPromptCacheKey = preset.apiProtocol == ApiProtocol.RESPONSES && state.usedPromptCacheKey && cacheKey != null
            val style = preset.capabilities.thinkingParameterStyle
            val sentThinkingDisable = state.usedThinkingDisable &&
                preset.capabilities.supportsThinking &&
                preset.thinking == ThinkingMode.OFF &&
                preset.capabilities.supportsThinkingDisable &&
                (style == ThinkingStyle.REASONING_EFFORT ||
                    (preset.apiProtocol == ApiProtocol.RESPONSES && style == ThinkingStyle.ENABLE_THINKING))
            try {
                val result = executeWithRetry(
                    url = targetUrl,
                    apiKey = apiKey,
                    endpointKey = normalizedEndpoint,
                    preset = preset,
                    envelope = envelope,
                    useTools = useTools,
                    enableParallel = effectiveEnableParallel,
                    includeStreamOptions = state.usedStreamOptions,
                    includeParallelToolCalls = state.usedParallelField,
                    includeResponsesStore = state.usedResponsesStore,
                    includePromptCacheKey = state.usedPromptCacheKey,
                    promptCacheKey = cacheKey,
                    includeThinkingDisable = state.usedThinkingDisable,
                    rescueReasoningText = rescueReasoningText,
                    onEvent = onEvent
                )
                // Only persist the specific explicitly-named field(s) that recovered a successful request.
                if (downgradedStreamOptions) streamOptionsRejectedEndpoints.add(normalizedEndpoint)
                if (downgradedParallelField) parallelToolCallsRejectedEndpoints.add(normalizedEndpoint)
                if (downgradedResponsesStore) responsesStoreRejectedEndpoints.add(normalizedEndpoint)
                if (downgradedPromptCacheKey) responsesCacheKeyRejectedEndpoints.add(normalizedEndpoint)
                if (downgradedThinkingDisable) thinkingDisableRejectedEndpoints.add(thinkingKey)
                return AttemptResult(result = result, effectiveEnableParallel = effectiveEnableParallel)
            } catch (e: ModelFormatException) {
                val safeMsg = EndpointValidator.redactErrorSnippet(e.message ?: "format_error", 96)
                if (allowParallelFormatFallback && effectiveEnableParallel && !didParallelFormatFallback &&
                    isRecoverableToolFormatError(e.message, preset.capabilities.forcedToolChoiceSupported)
                ) {
                    val fallbackDetails = mapOf("msg" to safeMsg)
                    telemetry?.recordEvent(stage = LatencyStage.T6_MODEL_TOTAL, outcome = "tool_format_fallback", details = fallbackDetails)
                    onDiagnosticEvent?.invoke(LatencyStage.T6_MODEL_TOTAL, "tool_format_fallback", fallbackDetails)
                    effectiveEnableParallel = false
                    didParallelFormatFallback = true
                    continue
                }
                val errDetails = mapOf("msg" to safeMsg)
                telemetry?.recordEvent(stage = LatencyStage.T6_MODEL_TOTAL, outcome = "format_error", details = errDetails)
                onDiagnosticEvent?.invoke(LatencyStage.T6_MODEL_TOTAL, "format_error", errDetails)
                throw e
            } catch (e: HttpStatusRejectedException) {
                val msg = e.message.orEmpty().lowercase(Locale.ROOT)
                val nonDowngradeable = isNonDowngradeableHttp400(msg)
                if (e.httpStatus != 400 || attemptsLeft <= 0 || nonDowngradeable) {
                    val httpDetails = mapOf("msg" to EndpointValidator.redactErrorSnippet(e.message ?: "http_${e.httpStatus}", 96))
                    telemetry?.recordEvent(stage = LatencyStage.T6_MODEL_TOTAL, outcome = "http_${e.httpStatus}", details = httpDetails)
                    onDiagnosticEvent?.invoke(LatencyStage.T6_MODEL_TOTAL, "http_${e.httpStatus}", httpDetails)
                    throw e
                }
                when {
                    state.usedStreamOptions && ("stream_options" in msg || "include_usage" in msg) -> {
                        state.usedStreamOptions = false
                        downgradedStreamOptions = true
                    }
                    sentParallelField && "parallel_tool_calls" in msg -> {
                        state.usedParallelField = false
                        downgradedParallelField = true
                    }
                    sentPromptCacheKey && ("prompt_cache_key" in msg || "cache_key" in msg) -> {
                        state.usedPromptCacheKey = false
                        downgradedPromptCacheKey = true
                    }
                    sentResponsesStore && STORE_PARAM_REGEX.containsMatchIn(msg) -> {
                        state.usedResponsesStore = false
                        downgradedResponsesStore = true
                    }
                    sentThinkingDisable && (
                        "reasoning" in msg ||
                            "reasoning_effort" in msg ||
                            "enable_thinking" in msg ||
                            "\"none\"" in msg ||
                            "'none'" in msg
                        ) -> {
                        state.usedThinkingDisable = false
                        downgradedThinkingDisable = true
                    }
                    else -> {
                        // Never blindly strip `store: false` or poison caches on generic HTTP 400s.
                        val httpDetails = mapOf("msg" to EndpointValidator.redactErrorSnippet(e.message ?: "http_${e.httpStatus}", 96))
                        telemetry?.recordEvent(stage = LatencyStage.T6_MODEL_TOTAL, outcome = "http_${e.httpStatus}", details = httpDetails)
                        onDiagnosticEvent?.invoke(LatencyStage.T6_MODEL_TOTAL, "http_${e.httpStatus}", httpDetails)
                        throw e
                    }
                }
                attemptsLeft--
            }
        }
    }

    private suspend fun executeWithRetry(
        url: String,
        apiKey: String,
        endpointKey: String,
        preset: ProviderPreset,
        envelope: ModelRequestEnvelope,
        useTools: Boolean,
        enableParallel: Boolean,
        includeStreamOptions: Boolean,
        includeParallelToolCalls: Boolean = true,
        includeResponsesStore: Boolean = true,
        includePromptCacheKey: Boolean = true,
        promptCacheKey: String? = null,
        includeThinkingDisable: Boolean = true,
        rescueReasoningText: String? = null,
        onEvent: suspend (ModelStreamEvent) -> Unit
    ): StreamResult {
        var transportRetriesLeft = 1
        while (true) {
            try {
                return budgetGate.withForeground429Retry(
                    allowRetry = true,
                    maxRetries = 2,
                    budgetMs = 4_000L,
                    sleepFn = sleepFn
                ) {
                    val bodyJson = buildRequestBodyJson(
                        preset = preset,
                        envelope = envelope,
                        useTools = useTools,
                        enableParallel = enableParallel,
                        includeStreamOptions = includeStreamOptions,
                        rescueReasoningText = rescueReasoningText,
                        includeParallelToolCalls = includeParallelToolCalls,
                        includeResponsesStore = includeResponsesStore,
                        includePromptCacheKey = includePromptCacheKey,
                        promptCacheKey = promptCacheKey,
                        includeThinkingDisable = includeThinkingDisable,
                    )
                    executeSingleStream(
                        url = url,
                        apiKey = apiKey,
                        endpointKey = endpointKey,
                        bodyJson = bodyJson,
                        envelope = envelope,
                        allowMicroBatch = enableParallel,
                        sentIncludeStreamOptions = includeStreamOptions,
                        onEvent = onEvent
                    )
                }
            } catch (e: ModelTransportException) {
                if (!e.retryable || transportRetriesLeft <= 0) throw e
                transportRetriesLeft--
                currentCoroutineContext().ensureActive()
                sleepFn(TRANSPORT_RETRY_BACKOFF_MS)
                currentCoroutineContext().ensureActive()
            }
        }
    }

    private suspend fun executeSingleStream(
        url: String,
        apiKey: String,
        endpointKey: String,
        bodyJson: String,
        envelope: ModelRequestEnvelope,
        allowMicroBatch: Boolean,
        sentIncludeStreamOptions: Boolean,
        onEvent: suspend (ModelStreamEvent) -> Unit
    ): StreamResult {
        val reqBuilder = Request.Builder()
            .url(url)
            .header("Accept", "text/event-stream, application/json")
            .header("Content-Type", "application/json")
            .post(bodyJson.toRequestBody(JSON_MEDIA_TYPE))
        if (apiKey.isNotEmpty()) {
            reqBuilder.header("Authorization", "Bearer $apiKey")
        }
        val call = client.newCall(reqBuilder.build())
        val startNanos = nanoClock.nowNanos()
        val ttftAnchor = telemetry?.startAnchor()
        val totalAnchor = telemetry?.startAnchor()

        val response = awaitCallResponse(call)
        return try {
            withContext(Dispatchers.IO) {
                response.use { resp ->
                    currentCoroutineContext().ensureActive()
                    val status = resp.code
                    when (status) {
                        in 200..299 -> Unit
                        401, 403 -> throw ModelTransportException(
                            "密钥无效或没有该模型权限（$status）。",
                            httpStatus = status,
                            retryable = false
                        )
                        429 -> {
                            val retryAfter = parseRetryAfterSeconds(resp.header("Retry-After"))
                            budgetGate.recordRateLimit(endpointKey)
                            throw RateLimitException(endpointKey, retryAfter)
                        }
                        400, 404, 422 -> {
                            val snippet = readErrorSnippet(resp)
                            val detail = if (snippet.isNotEmpty()) "：$snippet" else ""
                            throw HttpStatusRejectedException(
                                status,
                                "服务拒绝了请求（HTTP $status）$detail"
                            )
                        }
                        else -> {
                            val snippet = readErrorSnippet(resp)
                            val detail = if (snippet.isNotEmpty()) "：$snippet" else ""
                            throw ModelTransportException(
                                "模型服务返回 HTTP $status$detail",
                                httpStatus = status,
                                retryable = LiveModelRouting.isRetryableHttpStatus(status)
                            )
                        }
                    }

                    val body = resp.body ?: throw ModelFormatException("模型服务响应体为空。")
                    val acc = ReplyAccumulator(
                        allowMicroBatch = allowMicroBatch,
                        coordinateMode = envelope.coordinateMode,
                        imageWidth = envelope.probeTurn.imageWidth,
                        imageHeight = envelope.probeTurn.imageHeight
                    )
                    var ttftRecorded = false
                    var ttftMs = 0L

                    suspend fun markFirstToken() {
                        if (!ttftRecorded) {
                            ttftRecorded = true
                            ttftMs = ((nanoClock.nowNanos() - startNanos).coerceAtLeast(0L)) / 1_000_000L
                            if (ttftAnchor != null) {
                                telemetry?.record(LatencyStage.T6_MODEL_TTFT, ttftAnchor)
                            }
                        }
                    }

                    var sawDone = false
                    var trailingAfterEnd = 0
                    val contentType = resp.header("Content-Type")?.lowercase(Locale.ROOT).orEmpty()
                    if (contentType.contains("application/json")) {
                        val bytes = readBoundedBytes(body.byteStream(), ReplyAccumulator.MAX_TOTAL_BYTES)
                        currentCoroutineContext().ensureActive()
                        markFirstToken()
                        acc.addJsonChunk(String(bytes, StandardCharsets.UTF_8))
                        if (envelope.speakWhileExecuting) {
                            acc.drainSpokenDelta()?.takeIf { it.isNotEmpty() }?.let { onEvent(ModelStreamEvent.SpokenDelta(it)) }
                        }
                    } else {
                        val parser = SseParser()
                        InputStreamReader(body.byteStream(), StandardCharsets.UTF_8).use { reader ->
                            val buf = CharArray(4096)
                            while (!sawDone) {
                                currentCoroutineContext().ensureActive()
                                val n = reader.read(buf)
                                if (n < 0) break
                                val events = parser.feedChunk(String(buf, 0, n))
                                for (ev in events) {
                                    currentCoroutineContext().ensureActive()
                                    val payload = ev.data.trim()
                                    if (payload.isEmpty()) continue
                                    if (payload == "[DONE]") {
                                        sawDone = true
                                        break
                                    }
                                    val wasFinished = acc.ended || acc.finishReason == "length"
                                    markFirstToken()
                                    acc.addJsonChunk(payload)
                                    if (!wasFinished) {
                                        acc.peekEarlyClick()?.let { (x, y) ->
                                            onEvent(ModelStreamEvent.EarlyClickPreview(x, y))
                                        }
                                        if (envelope.speakWhileExecuting) {
                                            acc.drainSpokenDelta()?.takeIf { it.isNotEmpty() }?.let {
                                                onEvent(ModelStreamEvent.SpokenDelta(it))
                                            }
                                        }
                                    }
                                    if (acc.ended || acc.finishReason == "length") {
                                        if (acc.usage.usageAvailable || !sentIncludeStreamOptions) {
                                            sawDone = true
                                            break
                                        }
                                        if (wasFinished) {
                                            trailingAfterEnd += 1
                                            if (trailingAfterEnd >= 2) {
                                                sawDone = true
                                                break
                                            }
                                        }
                                    }
                                }
                            }
                            if (!sawDone) {
                                for (ev in parser.finish()) {
                                    currentCoroutineContext().ensureActive()
                                    val payload = ev.data.trim()
                                    if (payload.isEmpty()) continue
                                    if (payload == "[DONE]") {
                                        sawDone = true
                                        break
                                    }
                                    markFirstToken()
                                    acc.addJsonChunk(payload)
                                }
                            }
                        }
                        if (envelope.speakWhileExecuting) {
                            acc.drainSpokenDelta()?.takeIf { it.isNotEmpty() }?.let {
                                onEvent(ModelStreamEvent.SpokenDelta(it))
                            }
                        }
                    }
                    currentCoroutineContext().ensureActive()
                    if (sawDone && !acc.ended && acc.finishReason == null && acc.hasVisibleActionOrText) {
                        acc.markSseDone()
                    }
                    if (!acc.ended && acc.finishReason == null) {
                        throw ModelTransportException("流式响应未完整结束", retryable = true)
                    }
                    if (sawDone && acc.finishReason == "stop" && !acc.hasVisibleActionOrText && acc.reasoningText.isBlank()) {
                        throw ModelTransportException("流式响应为空", retryable = true)
                    }
                    val totalMs = ((nanoClock.nowNanos() - startNanos).coerceAtLeast(0L)) / 1_000_000L
                    if (totalAnchor != null) {
                        telemetry?.record(LatencyStage.T6_MODEL_TOTAL, totalAnchor)
                    }
                    StreamResult(
                        rawAssistantReply = acc.rawAssistantReply,
                        toolCalls = acc.toolCalls(),
                        text = acc.text,
                        reasoningText = acc.reasoningText,
                        finishReason = acc.finishReason,
                        ended = acc.ended,
                        hasVisibleActionOrText = acc.hasVisibleActionOrText,
                        usage = acc.usage,
                        thinkingMeta = acc.thinkingMetadata(),
                        siteStatus = acc.siteStatus(),
                        ttftMs = ttftMs,
                        totalMs = totalMs
                    )
                }
            }
        } catch (e: CancellationException) {
            call.cancel()
            throw e
        } catch (e: IOException) {
            if (call.isCanceled()) throw CancellationException("Request cancelled", e)
            throw ModelTransportException(
                "模型网络传输中断：${EndpointValidator.redactErrorSnippet(e.message ?: "IO 错误")}",
                retryable = LiveModelRouting.isRetryableTransportError(e),
                cause = e
            )
        } finally {
            // Idempotent safety close in case cancellation struck before withContext(IO) entered response.use.
            response.close()
            if (!call.isExecuted() || currentCoroutineContext()[kotlinx.coroutines.Job]?.isCancelled == true) {
                call.cancel()
            }
        }
    }

    private suspend fun awaitCallResponse(call: Call): Response =
        suspendCancellableCoroutine { cont ->
            val responseHolder = java.util.concurrent.atomic.AtomicReference<Response?>(null)
            cont.invokeOnCancellation {
                call.cancel()
                responseHolder.getAndSet(null)?.close()
            }
            call.enqueue(object : Callback {
                override fun onFailure(call: Call, e: IOException) {
                    if (cont.isCancelled) return
                    val msg = EndpointValidator.redactErrorSnippet(e.message ?: "连接失败")
                    cont.resumeWithException(
                        ModelTransportException(
                            "模型请求失败：$msg",
                            retryable = LiveModelRouting.isRetryableTransportError(e),
                            cause = e
                        )
                    )
                }

                override fun onResponse(call: Call, response: Response) {
                    if (!cont.isActive) {
                        response.close()
                        return
                    }
                    responseHolder.set(response)
                    if (cont.isCancelled) {
                        responseHolder.getAndSet(null)?.close()
                        return
                    }
                    cont.resume(response)
                }
            })
        }

    private fun readBoundedBytes(stream: java.io.InputStream, maxBytes: Int): ByteArray {
        val out = ByteArrayOutputStream()
        val buf = ByteArray(8192)
        var total = 0
        stream.use { input ->
            while (true) {
                val n = input.read(buf)
                if (n < 0) break
                total += n
                if (total > maxBytes) {
                    throw ModelFormatException("模型响应体超过上限（${maxBytes}B）。")
                }
                out.write(buf, 0, n)
            }
        }
        return out.toByteArray()
    }

    private fun readErrorSnippet(response: Response): String {
        val body = response.body ?: return ""
        return try {
            val out = ByteArrayOutputStream()
            val buf = ByteArray(1024)
            var total = 0
            body.byteStream().use { input ->
                while (total < 2048) {
                    val n = input.read(buf, 0, minOf(buf.size, 2048 - total))
                    if (n < 0) break
                    out.write(buf, 0, n)
                    total += n
                }
            }
            EndpointValidator.redactErrorSnippet(String(out.toByteArray(), StandardCharsets.UTF_8), 200)
        } catch (_: Exception) {
            ""
        }
    }

    internal fun parseRetryAfterSeconds(raw: String?): Double? {
        val clean = raw?.trim()?.takeIf { it.isNotEmpty() } ?: return null
        clean.toDoubleOrNull()?.takeIf { it.isFinite() && it >= 0.0 }?.let { return it }
        return try {
            val dt = ZonedDateTime.parse(clean, DateTimeFormatter.RFC_1123_DATE_TIME)
            val diffSec = (dt.toInstant().toEpochMilli() - System.currentTimeMillis()) / 1000.0
            diffSec.coerceAtLeast(0.0)
        } catch (_: Exception) {
            null
        }
    }

    companion object {
        private val JSON_MEDIA_TYPE = "application/json; charset=utf-8".toMediaType()
        const val DEFAULT_MAX_HTTP_IMAGE_BYTES = 2 * 1024 * 1024
        const val THINK_RESCUE_MAX_TOKENS = 600
        const val TRANSPORT_RETRY_BACKOFF_MS = 300L
        const val WARM_UP_COOLDOWN_NANOS = 25_000_000_000L
        const val WARM_UP_4XX_BACKOFF_NANOS = 600_000_000_000L

        private val STREAM_INCLUDE_USAGE_DOMAINS = listOf(
            "openai.com",
            "deepseek.com",
            "aliyuncs.com",
            "volces.com",
            "bigmodel.cn",
            "siliconflow.cn",
        )

        fun supportsChatStreamIncludeUsage(endpoint: String): Boolean {
            val host = runCatching { URI(endpoint).host?.lowercase(Locale.ROOT)?.trimEnd('.') }
                .getOrNull()?.takeIf { it.isNotEmpty() } ?: return false
            return STREAM_INCLUDE_USAGE_DOMAINS.any { domain ->
                host == domain || host.endsWith(".$domain")
            }
        }

        private val STORE_PARAM_REGEX = Regex("""(?<![a-z0-9_])store(?![a-z0-9_])""")

        private val NON_DOWNGRADEABLE_400_MARKERS = listOf(
            "context_length",
            "model_not_found",
            "invalid_image",
            "image_url",
            "quota",
            "content_policy",
            "rate_limit",
        )

        internal fun isNonDowngradeableHttp400(lowerMessage: String): Boolean =
            NON_DOWNGRADEABLE_400_MARKERS.any { it in lowerMessage }

        internal fun thinkingDisableKey(endpointKey: String, model: String): String =
            "$endpointKey|${model.trim()}"

        internal fun isRecoverableToolFormatError(
            message: String?,
            forcedToolChoiceSupported: Boolean = true
        ): Boolean {
            val m = message.orEmpty()
            if (m.contains("call_id") || m.contains("item_id") || m.contains("冲突") ||
                m.contains("重复") || m.contains("非法") || m.contains("越界") || m.contains("变更")
            ) {
                return false
            }
            if (m.contains("未声明的工具名")) return forcedToolChoiceSupported
            return m.contains("微批动作数超过上限") || m.contains("试图在同一轮执行多个动作")
        }

        internal fun computePromptCacheKey(
            endpointKey: String,
            model: String,
            systemPrompt: String,
            toolsJson: String = ""
        ): String {
            val digest = MessageDigest.getInstance("SHA-256")
                .digest("$endpointKey\u0000$model\u0000$systemPrompt\u0000$toolsJson".toByteArray(StandardCharsets.UTF_8))
            val hex = StringBuilder(24)
            for (i in 0 until 12) {
                val b = digest[i].toInt() and 0xFF
                hex.append(Character.forDigit(b ushr 4, 16))
                hex.append(Character.forDigit(b and 0x0F, 16))
            }
            return "aircue-$hex"
        }
    }
}
