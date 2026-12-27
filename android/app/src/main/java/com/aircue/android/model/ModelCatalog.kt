package com.aircue.android.model

import com.aircue.android.safety.JsonValue
import com.aircue.android.safety.StrictJson
import com.aircue.android.safety.StrictJsonResult
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.suspendCancellableCoroutine
import okhttp3.Call
import okhttp3.Callback
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.Response
import java.io.IOException
import java.util.Locale
import kotlin.coroutines.resume
import kotlin.coroutines.resumeWithException

enum class ModelCapability(val rank: Int, val badge: String) {
    REALTIME(0, "实时流"),
    VISION(1, "视觉"),
    GENERAL(2, "通用"),
    TEXT_ONLY(3, "纯文本");

    val supportsVision: Boolean get() = this == REALTIME || this == VISION
}

enum class ModelCapabilityFilter(val title: String) {
    ALL("全部"),
    VISION_CAPABLE("支持视觉"),
    REALTIME("实时流"),
    VISION("视觉"),
    GENERAL("通用"),
    TEXT_ONLY("纯文本");

    fun matches(capability: ModelCapability): Boolean = when (this) {
        ALL -> true
        VISION_CAPABLE -> capability.supportsVision
        REALTIME -> capability == ModelCapability.REALTIME
        VISION -> capability == ModelCapability.VISION
        GENERAL -> capability == ModelCapability.GENERAL
        TEXT_ONLY -> capability == ModelCapability.TEXT_ONLY
    }
}

data class DiscoveredModel(
    val id: String,
    val capability: ModelCapability
) {
    val isSpeechModel: Boolean get() = ModelCatalog.isSpeechAsr(id) || capability == ModelCapability.REALTIME
    val canImportAsMainBrain: Boolean get() = capability != ModelCapability.TEXT_ONLY
}

data class ThinkingSupportInfo(
    val supported: Boolean,
    val parameterBadge: String,
    val guidance: String
)

/**
 * Multimodal model capability classifier & OpenAI-compatible `GET /models` fetcher.
 * DeepSeek V4+ (`deepseek-v4`, `deepseek-v4.1-flash`, etc.) is classified as natively multimodal [ModelCapability.VISION],
 * while legacy DeepSeek V2/V3/R1/Chat/Coder remain [ModelCapability.TEXT_ONLY] unless `-vl` or `janus`.
 */
object ModelCatalog {
    const val MAX_CATALOG_BYTES = 2 * 1024 * 1024
    const val MAX_CATALOG_ARRAY_ITEMS = 4096

    private val NON_VISION_PREFIXES = listOf(
        "text-embedding", "embedding", "embed", "bge", "rerank", "gte",
        "whisper", "tts", "cosyvoice", "paraformer", "sambert", "qwen-mt",
        "dall-e", "wanx", "flux", "codellama", "starcoder", "asr", "sauc",
        "realtime-asr", "imagen-", "veo-", "gpt-3.5", "o1-", "o3-", "o4-",
        "qwen-max", "qwen-audio", "livetranslate"
    )

    private val VISION_HINTS = listOf(
        "vl", "omni", "qvq", "vision", "gpt-4o", "gpt-4.1", "gpt-5", "gpt-6",
        "gemini", "claude-3", "claude-4", "claude-sonnet-4", "claude-opus-4", "claude-haiku-4",
        "qwen3.5", "qwen3.8", "qwen4", "glm-4v", "glm-5", "doubao-seed",
        "kimi-k2.5", "step-1v", "internvl", "minicpm-v", "pixtral", "llava",
        "gemma-3", "llama-4", "gui-plus"
    )

    val volcesPlanQuickPickModels: List<DiscoveredModel> = listOf(
        "doubao-seed-2.1-lite",
        "doubao-seed-2.0-pro",
        "doubao-seed-2.0-lite",
        "kimi-k2.5",
        "glm-4.7"
    ).map { DiscoveredModel(id = it, capability = classify(it)) }

    fun isVolcesPlanUrl(rawUrl: String): Boolean {
        val l = rawUrl.trim().lowercase(Locale.ROOT)
        return l.contains("volces.com") && l.contains("/plan")
    }

    fun isRealtimeVision(rawId: String): Boolean {
        val m = rawId.trim().lowercase(Locale.ROOT)
        return (m.contains("omni") && m.contains("realtime")) ||
            m.startsWith("gpt-4o-realtime") ||
            m.startsWith("gpt-realtime") ||
            m.contains("gemini-live")
    }

    fun isSpeechAsr(rawId: String): Boolean {
        val m = rawId.trim().lowercase(Locale.ROOT)
        return m.contains("asr") || m.contains("whisper") || m.contains("transcribe") ||
            m.contains("sensevoice") || m.contains("paraformer") ||
            m.contains("qwen-audio") || m.contains("sauc")
    }

    fun classify(rawId: String): ModelCapability {
        val m = rawId.trim().lowercase(Locale.ROOT)
        if (m.isEmpty()) return ModelCapability.GENERAL
        if (m.contains("-translation") || m.contains("livetranslate") ||
            m.contains("-asr") || m.contains("-tts") || m.contains("-s2s") ||
            NON_VISION_PREFIXES.any { hasBoundaryPrefix(m, it) }
        ) {
            return ModelCapability.TEXT_ONLY
        }
        if (isQwenCoderOrDense(m)) return ModelCapability.TEXT_ONLY
        if (hasBoundaryPrefix(m, "deepseek") && !m.contains("vl") && !m.contains("janus") && !isDeepSeekV4OrNewer(m)) {
            return ModelCapability.TEXT_ONLY
        }
        if (hasBoundaryPrefix(m, "kimi-k2") && !m.contains("kimi-k2.5") && !m.contains("vl")) {
            return ModelCapability.TEXT_ONLY
        }
        if (isRealtimeVision(m)) return ModelCapability.REALTIME
        if (isDeepSeekV4OrNewer(m) || VISION_HINTS.any { m.contains(it) } || hasGlm4DotV(m)) {
            return ModelCapability.VISION
        }
        return ModelCapability.GENERAL
    }

    fun isDeepSeekV4OrNewer(mLower: String): Boolean {
        var idx = 0
        while (idx < mLower.length) {
            val atBoundary = idx == 0 || mLower[idx - 1] in "-_/"
            if (atBoundary && mLower.startsWith("deepseek-v", startIndex = idx)) {
                val afterIdx = idx + "deepseek-v".length
                val digits = mLower.substring(afterIdx).takeWhile { it.isDigit() }
                val major = digits.toIntOrNull()
                if (major != null && major >= 4) {
                    return true
                }
            }
            idx++
        }
        return false
    }

    fun thinkingSupport(
        preset: ProviderPreset,
        groundingPreset: ProviderPreset? = null,
        groundingModel: String = ""
    ): ThinkingSupportInfo {
        if (preset.apiProtocol.isRealtimeProtocol) {
            val cleanGrounding = groundingModel.trim()
            if (cleanGrounding.isNotEmpty() && !isRealtimeVision(cleanGrounding)) {
                val target = groundingPreset ?: preset
                val style = ProviderCapabilities.inferredThinkingStyle(target.baseUrl, cleanGrounding, target.id)
                return ThinkingSupportInfo(
                    supported = target.capabilities.supportsThinking && target.capabilities.thinkingParameterStyle != ThinkingStyle.NONE,
                    parameterBadge = "定位模型支持思考 · ${style.shortLabel}",
                    guidance = "实时主模型负责低延迟听音，思考等级将作用于定位模型（$cleanGrounding）。"
                )
            }
            return ThinkingSupportInfo(
                supported = false,
                parameterBadge = "实时流直出 · 无独立思考开关",
                guidance = "纯实时音视频模型为低延迟直出，不支持推理思考等级；如需深度思考可配置独立定位模型。"
            )
        }
        val m = preset.model.trim().lowercase(Locale.ROOT)
        if (isSpeechAsr(m) || m.startsWith("gpt-3.5") || m.contains("embedding")) {
            return ThinkingSupportInfo(
                supported = false,
                parameterBadge = "该模型不支持思考等级",
                guidance = "当前模型不支持深度思考参数。"
            )
        }
        if (!preset.capabilities.supportsThinking || preset.capabilities.thinkingParameterStyle == ThinkingStyle.NONE) {
            return ThinkingSupportInfo(
                supported = false,
                parameterBadge = "思考参数已禁用",
                guidance = "当前接口不附带思考字段，兼容严格中转。"
            )
        }
        val style = preset.capabilities.thinkingParameterStyle
        val fieldDesc = when (style) {
            ThinkingStyle.ENABLE_THINKING -> "enable_thinking + reasoning_effort"
            ThinkingStyle.THINKING_OBJECT -> "thinking.type"
            ThinkingStyle.REASONING_EFFORT -> "reasoning_effort / reasoning.effort"
            ThinkingStyle.NONE -> "无"
        }
        return ThinkingSupportInfo(
            supported = true,
            parameterBadge = "可设置思考等级 · ${style.shortLabel}",
            guidance = "请求将自动携带 $fieldDesc 参数（默认关闭以降低延迟）。"
        )
    }

    /**
     * Parses OpenAI-compatible `/models` response strictly via [StrictJson] (no `org.json`).
     * Supports larger byte/array bounds than action payloads so large catalogs (e.g. OpenRouter) succeed.
     */
    fun parseModels(rawJson: String): List<DiscoveredModel> {
        val parsed = when (
            val res = StrictJson.parse(
                raw = rawJson,
                maxBytes = MAX_CATALOG_BYTES,
                maxDepth = 32,
                maxArrayElements = MAX_CATALOG_ARRAY_ITEMS
            )
        ) {
            is StrictJsonResult.Success -> res.value
            is StrictJsonResult.Failure -> throw ModelFormatException("模型列表格式无法识别：${EndpointValidator.redactErrorSnippet(res.error)}")
        }
        fun extractIds(arr: JsonValue.Arr): List<String> = arr.items.mapNotNull { entry ->
            when (entry) {
                is JsonValue.Str -> entry.value
                is JsonValue.Obj -> entry["id"]?.asStringOrNull() ?: entry["name"]?.asStringOrNull()
                else -> null
            }
        }
        val rawIds = when (parsed) {
            is JsonValue.Arr -> extractIds(parsed)
            is JsonValue.Obj -> {
                val dataIds = parsed["data"]?.asArrOrNull()?.let(::extractIds).orEmpty()
                if (dataIds.isNotEmpty()) dataIds else parsed["models"]?.asArrOrNull()?.let(::extractIds).orEmpty()
            }
            else -> throw ModelFormatException("模型列表格式无法识别。")
        }
        val seen = HashSet<String>()
        return rawIds.mapNotNull { raw ->
            val id = raw.trim()
            val hasControl = id.any { it.code < 0x20 || it.code == 0x7F }
            if (id.isEmpty() || id.length > 180 || hasControl || !seen.add(id)) {
                null
            } else {
                DiscoveredModel(id = id, capability = classify(id))
            }
        }.sortedWith(compareBy<DiscoveredModel> { it.capability.rank }.thenBy { it.id.lowercase(Locale.ROOT) })
    }

    fun filter(
        query: String,
        capability: ModelCapabilityFilter = ModelCapabilityFilter.ALL,
        catalog: List<DiscoveredModel>
    ): List<DiscoveredModel> {
        val tokens = query.trim().lowercase(Locale.ROOT)
            .split(Regex("[\\s,]+"))
            .filter { it.isNotEmpty() }
        return catalog.filter { model ->
            if (!capability.matches(model.capability)) return@filter false
            if (tokens.isEmpty()) return@filter true
            val lowerId = model.id.lowercase(Locale.ROOT)
            val lowerBadge = model.capability.badge.lowercase(Locale.ROOT)
            tokens.all { tok -> lowerId.contains(tok) || lowerBadge.contains(tok) }
        }
    }

    private fun hasBoundaryPrefix(s: String, prefix: String): Boolean {
        var idx = 0
        while (idx < s.length) {
            val atBoundary = idx == 0 || s[idx - 1] in "-_/"
            if (atBoundary && s.startsWith(prefix, startIndex = idx)) return true
            idx++
        }
        return false
    }

    private fun isQwenCoderOrDense(m: String): Boolean {
        var idx = 0
        while (idx < m.length) {
            val atBoundary = idx == 0 || m[idx - 1] in "-_/"
            if (atBoundary) {
                val tail = m.substring(idx)
                if (tail.startsWith("qwen")) {
                    val after = tail.substring(4).dropWhile { it.isDigit() || it == '.' }
                    if (after.startsWith("-coder")) return true
                }
                if (tail.startsWith("qwen3-")) {
                    val digits = tail.substring(6).takeWhile { it.isDigit() }
                    if (digits.isNotEmpty() && tail.substring(6 + digits.length).startsWith("b") && !m.contains("vl")) {
                        return true
                    }
                }
            }
            idx++
        }
        return false
    }

    private fun hasGlm4DotV(m: String): Boolean {
        val idx = m.indexOf("glm-4.")
        if (idx < 0) return false
        val after = m.substring(idx + 6).dropWhile { it.isDigit() }
        return after.startsWith("v")
    }
}

sealed class CatalogFetchException(message: String) : RuntimeException(message) {
    class AuthRejected(val statusCode: Int, val volcesPlan: Boolean) : CatalogFetchException(
        if (volcesPlan) {
            "该 Volces Plan 接口不支持 /models 列表鉴权（$statusCode），可直接选择常用模型或手动填写模型 ID。"
        } else {
            "鉴权失败（$statusCode），请检查 API 密钥。"
        }
    )
}

class ModelCatalogClient(
    httpClient: OkHttpClient = AirCueHttpClient.shared
) {
    private val client: OkHttpClient = AirCueHttpClient.withTimeouts(
        base = httpClient,
        connectTimeoutSec = 14,
        readTimeoutSec = 20,
        writeTimeoutSec = 14,
        callTimeoutSec = 22
    )

    suspend fun fetch(baseUrl: String, apiKey: String): List<DiscoveredModel> {
        val apiBase = EndpointValidator.httpApiBase(baseUrl)
        val reqBuilder = Request.Builder()
            .url("$apiBase/models")
            .get()
            .header("Accept", "application/json")
        val cleanKey = apiKey.trim()
        if (cleanKey.isNotEmpty()) {
            reqBuilder.header("Authorization", "Bearer $cleanKey")
        }
        val call = client.newCall(reqBuilder.build())
        return suspendCancellableCoroutine { cont ->
            cont.invokeOnCancellation { call.cancel() }
            call.enqueue(object : Callback {
                override fun onFailure(call: Call, e: IOException) {
                    if (cont.isCancelled) return
                    val msg = EndpointValidator.redactErrorSnippet(e.message ?: "网络请求失败")
                    cont.resumeWithException(ModelTransportException("获取模型列表失败：$msg", retryable = true, cause = e))
                }

                override fun onResponse(call: Call, response: Response) {
                    response.use { resp ->
                        if (cont.isCancelled) return
                        val code = resp.code
                        when (code) {
                            in 200..299 -> {
                                val bytes = try {
                                    readBoundedBytes(resp, ModelCatalog.MAX_CATALOG_BYTES)
                                } catch (e: CancellationException) {
                                    cont.resumeWithException(e)
                                    return
                                } catch (t: Throwable) {
                                    cont.resumeWithException(t)
                                    return
                                }
                                try {
                                    cont.resume(ModelCatalog.parseModels(String(bytes, Charsets.UTF_8)))
                                } catch (t: Throwable) {
                                    cont.resumeWithException(t)
                                }
                            }
                            401, 403 -> cont.resumeWithException(
                                CatalogFetchException.AuthRejected(
                                    statusCode = code,
                                    volcesPlan = ModelCatalog.isVolcesPlanUrl(baseUrl)
                                )
                            )
                            404 -> cont.resumeWithException(
                                HttpStatusRejectedException(404, "该接口未提供 /models 列表（404），请手动填写模型名。")
                            )
                            else -> cont.resumeWithException(
                                ModelTransportException(
                                    "获取模型列表失败（HTTP $code）。",
                                    httpStatus = code,
                                    retryable = LiveModelRouting.isRetryableHttpStatus(code)
                                )
                            )
                        }
                    }
                }
            })
        }
    }

    private fun readBoundedBytes(response: Response, maxBytes: Int): ByteArray {
        val body = response.body ?: throw ModelFormatException("模型列表响应为空。")
        val declaredLen = body.contentLength()
        if (declaredLen > maxBytes) {
            throw ModelFormatException("模型列表响应过大。")
        }
        body.byteStream().use { input ->
            val buf = ByteArray(8192)
            val out = java.io.ByteArrayOutputStream()
            var total = 0
            while (true) {
                val n = input.read(buf)
                if (n < 0) break
                total += n
                if (total > maxBytes) {
                    throw ModelFormatException("模型列表响应过大。")
                }
                out.write(buf, 0, n)
            }
            return out.toByteArray()
        }
    }
}
