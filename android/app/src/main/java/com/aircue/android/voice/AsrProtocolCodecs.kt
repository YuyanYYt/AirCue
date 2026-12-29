package com.aircue.android.voice

import com.aircue.android.safety.JsonValue
import com.aircue.android.safety.StrictJson
import com.aircue.android.safety.StrictJsonResult
import com.aircue.android.safety.TextSecurity
import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.net.URI
import java.net.URLDecoder
import java.nio.charset.StandardCharsets
import java.util.Base64
import java.util.Locale
import java.util.zip.GZIPInputStream

/**
 * Thrown on non-retryable ASR protocol, configuration, or validation failures.
 */
class AsrProtocolException(message: String, val httpCode: Int = 0) : RuntimeException(message)

/**
 * Shared endpoint security checks preventing credential leaks via URL query params,
 * userinfo injection, or cleartext non-local transport.
 */
object AsrEndpointValidator {
    private val forbiddenQueryKeys = setOf(
        "api_key", "api-key", "apikey", "key", "token", "access_token", "access-token", "secret", "authorization",
    )

    fun isLocalHost(host: String): Boolean {
        val h = host.lowercase(Locale.ROOT).trimEnd('.')
        return h == "localhost" || h == "127.0.0.1" || h == "::1" || h == "[::1]"
    }

    fun parseAndValidate(rawUrl: String, allowedSchemes: Set<String>, allowLocalCleartext: Boolean = true): URI {
        val trimmed = rawUrl.trim()
        if (trimmed.isEmpty() || trimmed.any { it.isWhitespace() }) {
            throw AsrProtocolException("语音服务地址无效。")
        }
        val uri = try {
            URI(trimmed)
        } catch (_: Exception) {
            throw AsrProtocolException("语音服务地址格式错误。")
        }
        val scheme = uri.scheme?.lowercase(Locale.ROOT) ?: throw AsrProtocolException("语音服务缺少协议头。")
        val rawHost = uri.host ?: throw AsrProtocolException("语音服务缺少主机名。")
        if (scheme !in allowedSchemes) {
            throw AsrProtocolException("不支持的语音服务协议：$scheme")
        }
        if (uri.userInfo != null || uri.rawUserInfo != null || uri.rawAuthority?.contains('@') == true) {
            throw AsrProtocolException("语音服务地址禁止包含凭据信息。")
        }
        if (uri.rawFragment != null) {
            throw AsrProtocolException("语音服务地址禁止包含片段标识符。")
        }
        if (rawHost.endsWith(".")) {
            throw AsrProtocolException("语音服务主机名禁止包含尾部点号。")
        }
        val host = rawHost.lowercase(Locale.ROOT).trimEnd('.')
        val isCleartext = scheme == "http" || scheme == "ws"
        if (isCleartext && !(allowLocalCleartext && isLocalHost(host))) {
            throw AsrProtocolException("非本机语音服务必须使用加密协议（HTTPS/WSS）。")
        }
        val query = uri.rawQuery
        if (!query.isNullOrEmpty()) {
            for (pair in query.split('&')) {
                val rawKey = pair.substringBefore('=')
                val decodedKey = try {
                    URLDecoder.decode(rawKey.replace("+", "%2B"), StandardCharsets.UTF_8.name()).lowercase(Locale.ROOT)
                } catch (_: IllegalArgumentException) {
                    throw AsrProtocolException("语音服务查询参数格式无效。")
                }
                if (decodedKey in forbiddenQueryKeys || decodedKey.replace('-', '_') in forbiddenQueryKeys) {
                    throw AsrProtocolException("禁止在 URL 查询参数中携带密钥。")
                }
            }
        }
        return uri
    }

    fun validateApiKey(key: String, required: Boolean) {
        if (key.isEmpty()) {
            if (required) throw AsrProtocolException("缺少语音服务 API 密钥。")
            return
        }
        if (key.any { it.isWhitespace() }) {
            throw AsrProtocolException("语音服务 API 密钥包含非法空白字符。")
        }
    }
}

internal fun sanitizeCloudSafeHotwords(raw: List<String>, limit: Int = 32): List<String> {
    val cap = limit.coerceIn(0, 32)
    if (cap == 0 || raw.isEmpty()) return emptyList()
    val seen = HashSet<String>()
    val out = ArrayList<String>(minOf(raw.size, cap))
    for (item in raw) {
        val trimmed = item.trim()
        if (trimmed.isEmpty()) continue
        if (TextSecurity.redactSensitive(trimmed) != trimmed || TextSecurity.containsSecret(trimmed)) continue
        val cpCount = TextSecurity.codePointCount(trimmed)
        if (cpCount !in 2..16) continue
        if (trimmed.contains("［已隐藏］")) continue
        var hasLetterOrHan = false
        var hasControlOrNewline = false
        var idx = 0
        while (idx < trimmed.length) {
            val cp = trimmed.codePointAt(idx)
            if (Character.isISOControl(cp) || cp == '\n'.code || cp == '\r'.code) {
                hasControlOrNewline = true
                break
            }
            if (Character.isLetter(cp) || Character.UnicodeScript.of(cp) == Character.UnicodeScript.HAN) {
                hasLetterOrHan = true
            }
            idx += Character.charCount(cp)
        }
        if (hasControlOrNewline || !hasLetterOrHan) continue
        val key = trimmed.lowercase(Locale.ROOT)
        if (seen.add(key)) {
            out.add(trimmed)
            if (out.size >= cap) break
        }
    }
    return out
}

/**
 * DashScope Bailian duplex ASR protocol codec (`qwen-audio-3.1-asr-flash-streaming` / `fun-asr-realtime`).
 */
object BailianProtocolCodec {
    sealed interface ParsedEvent {
        data object Started : ParsedEvent
        data object Skipped : ParsedEvent
        data class Update(val packet: SpeechPacket) : ParsedEvent
    }

    const val MODEL_QWEN = "qwen-audio-3.1-asr-flash-streaming"
    const val MODEL_FUN = "fun-asr-realtime"

    fun isValidMaasHost(host: String): Boolean {
        if (!host.startsWith("ws-")) return false
        val suffix = when {
            host.endsWith(".cn-beijing.maas.aliyuncs.com") -> ".cn-beijing.maas.aliyuncs.com"
            host.endsWith(".ap-southeast-1.maas.aliyuncs.com") -> ".ap-southeast-1.maas.aliyuncs.com"
            else -> return false
        }
        val middle = host.substring(3, host.length - suffix.length)
        if (middle.isEmpty()) return false
        return middle.all { ch -> ch in 'a'..'z' || ch in '0'..'9' || ch == '-' }
    }

    fun isValidErrorCode(value: String): Boolean {
        if (value.length !in 1..60) return false
        return value.all { ch ->
            ch in 'a'..'z' || ch in 'A'..'Z' || ch in '0'..'9' || ch == '.' || ch == '_'
        }
    }

    fun hostFromEndpoint(endpoint: String): String {
        val uri = AsrEndpointValidator.parseAndValidate(endpoint, setOf("https"), allowLocalCleartext = false)
        val host = uri.host?.lowercase(Locale.ROOT)?.trimEnd('.') ?: throw AsrProtocolException("百炼兼容模式地址无效。")
        val normalizedPath = (uri.path ?: "").trimEnd('/')
        val validHost = isValidMaasHost(host) || host == "dashscope.aliyuncs.com" || host == "dashscope-intl.aliyuncs.com"
        if (uri.port != -1 || normalizedPath != "/compatible-mode/v1" || !validHost || !uri.rawQuery.isNullOrEmpty()) {
            throw AsrProtocolException("请在百炼连接中填写北京或新加坡业务空间的兼容模式地址。")
        }
        return host
    }

    fun inferenceWsUrl(endpoint: String): String = "wss://${hostFromEndpoint(endpoint)}/api-ws/v1/inference"

    fun buildCommandJson(
        model: String,
        taskId: String,
        finish: Boolean,
        maxSentenceSilenceMs: Int = 320,
        hotwords: List<String> = emptyList(),
    ): String {
        val header = StrictJson.objOf(
            "action" to JsonValue.Str(if (finish) "finish-task" else "run-task"),
            "streaming" to JsonValue.Str("duplex"),
            "task_id" to JsonValue.Str(taskId),
        )
        val payload = if (finish) {
            StrictJson.objOf("input" to StrictJson.objOf())
        } else {
            val paramPairs = mutableListOf<Pair<String, JsonValue>>(
                "format" to JsonValue.Str("pcm"),
                "heartbeat" to JsonValue.Bool(true),
                "language_hints" to StrictJson.arrOf(JsonValue.Str("zh")),
                "max_sentence_silence" to JsonValue.NumInt(maxSentenceSilenceMs.toLong()),
                "sample_rate" to JsonValue.NumInt(16_000L),
            )
            if (model == MODEL_QWEN) {
                paramPairs.add("vad_model" to JsonValue.Str("near_meeting_16k"))
            } else if (!model.contains("qwen", ignoreCase = true) && model.startsWith("fun", ignoreCase = true)) {
                val cleanHotwords = sanitizeCloudSafeHotwords(hotwords, limit = 32)
                if (cleanHotwords.isNotEmpty()) {
                    val vocabFields = LinkedHashMap<String, JsonValue>(cleanHotwords.size)
                    for (word in cleanHotwords) {
                        vocabFields[word] = JsonValue.NumInt(4L)
                    }
                    paramPairs.add("vocabulary" to JsonValue.Obj(vocabFields))
                }
            }
            StrictJson.objOf(
                "function" to JsonValue.Str("recognition"),
                "input" to StrictJson.objOf(),
                "model" to JsonValue.Str(model),
                "parameters" to StrictJson.objOf(*paramPairs.toTypedArray()),
                "task" to JsonValue.Str("asr"),
                "task_group" to JsonValue.Str("audio"),
            )
        }
        return StrictJson.stringify(
            StrictJson.objOf("header" to header, "payload" to payload),
            sortObjectKeys = true,
        )
    }

    fun parseResponse(
        data: ByteArray,
        expectedTaskId: String,
        maxBytes: Int = 1_048_576,
    ): ParsedEvent {
        if (data.size > maxBytes) throw AsrProtocolException("百炼识别事件体积超出上限。")
        val text = String(data, StandardCharsets.UTF_8)
        val root = when (val parsed = StrictJson.parse(text, maxBytes = maxBytes, maxDepth = 64, maxArrayElements = 256)) {
            is StrictJsonResult.Success -> parsed.value.asObjOrNull()
            is StrictJsonResult.Failure -> throw AsrProtocolException("百炼识别事件格式错误。")
        } ?: throw AsrProtocolException("百炼识别事件格式错误。")

        val header = root["header"]?.asObjOrNull() ?: throw AsrProtocolException("百炼识别事件缺少 header。")
        val event = header["event"]?.asStringOrNull() ?: throw AsrProtocolException("百炼识别事件缺少 event。")
        val taskId = header["task_id"]?.asStringOrNull()
        if (taskId != expectedTaskId) {
            throw AsrProtocolException("百炼识别任务编号不匹配。")
        }
        return when (event) {
            "task-started" -> ParsedEvent.Started
            "task-failed" -> {
                val rawCode = header["error_code"]?.asStringOrNull().orEmpty()
                val code = if (isValidErrorCode(rawCode)) rawCode else "服务异常"
                throw AsrProtocolException("百炼语音识别失败（$code），请检查该模型权限和额度。")
            }
            "task-finished" -> ParsedEvent.Update(SpeechPacket(text = "", parts = emptyList(), last = true))
            "result-generated" -> {
                val sentence = root["payload"]?.asObjOrNull()
                    ?.get("output")?.asObjOrNull()
                    ?.get("sentence")?.asObjOrNull()
                    ?: throw AsrProtocolException("百炼识别结果结构错误。")
                if (sentence["heartbeat"]?.asBoolOrNull() == true) return ParsedEvent.Skipped
                val sentenceText = sentence["text"]?.asStringOrNull() ?: return ParsedEvent.Skipped
                if (sentenceText.isBlank()) return ParsedEvent.Skipped
                val sequence = sentence["sentence_id"]?.asExactLongOrNull()
                val beginTime = sentence["begin_time"]?.asExactLongOrNull()
                val number = sequence ?: beginTime ?: throw AsrProtocolException("百炼识别结果缺少有效句编号。")
                if (number < 0L) throw AsrProtocolException("百炼识别结果句编号无效。")
                val ended = sentence["sentence_end"]?.asBoolOrNull() ?: (sentence["end_time"]?.asExactLongOrNull() != null)
                ParsedEvent.Update(
                    SpeechPacket(
                        text = sentenceText,
                        parts = emptyList(),
                        last = false,
                        sentenceId = number,
                        sentenceEnded = ended,
                        sentenceIdIsTimestamp = sequence == null,
                    ),
                )
            }
            else -> ParsedEvent.Skipped
        }
    }
}

/**
 * Volcano Engine SeedASR 2.0 binary WebSocket frame codec (`volc.seedasr.sauc.duration`).
 *
 * Includes strict header bounds checks and bounded gzip inflation (default 2MB cap) to block zip bombs.
 */
object ArkSeedProtocolCodec {
    const val ENDPOINT = "wss://openspeech.bytedance.com/api/v3/plan/sauc/bigmodel_async"
    const val RESOURCE_ID = "volc.seedasr.sauc.duration"
    const val MODEL_NAME = "bigmodel"

    const val TYPE_FULL_CLIENT_REQUEST: Byte = 0x10
    const val TYPE_AUDIO_ONLY_CHUNK: Byte = 0x20
    const val TYPE_AUDIO_ONLY_LAST: Byte = 0x22

    fun buildConnectMetaJson(
        endWindowSizeMs: Int = 320,
        hotwords: List<String> = emptyList(),
    ): String {
        val requestPairs = mutableListOf<Pair<String, JsonValue>>(
            "enable_itn" to JsonValue.Bool(true),
            "enable_nonstream" to JsonValue.Bool(true),
            "enable_punc" to JsonValue.Bool(true),
            "end_window_size" to JsonValue.NumInt(endWindowSizeMs.toLong()),
            "model_name" to JsonValue.Str(MODEL_NAME),
            "result_type" to JsonValue.Str("full"),
            "show_utterances" to JsonValue.Bool(true),
        )
        val cleanHotwords = sanitizeCloudSafeHotwords(hotwords, limit = 32)
        if (cleanHotwords.isNotEmpty()) {
            val contextJson = StrictJson.stringify(
                StrictJson.objOf(
                    "hotwords" to JsonValue.Arr(
                        cleanHotwords.map { word -> StrictJson.objOf("word" to JsonValue.Str(word)) }
                    )
                ),
                sortObjectKeys = true,
            )
            requestPairs.add("corpus" to StrictJson.objOf("context" to JsonValue.Str(contextJson)))
        }
        val meta = StrictJson.objOf(
            "audio" to StrictJson.objOf(
                "bits" to JsonValue.NumInt(16L),
                "channel" to JsonValue.NumInt(1L),
                "codec" to JsonValue.Str("raw"),
                "format" to JsonValue.Str("pcm"),
                "rate" to JsonValue.NumInt(16_000L),
            ),
            "request" to StrictJson.objOf(*requestPairs.toTypedArray()),
            "user" to StrictJson.objOf(
                "uid" to JsonValue.Str("AirCue"),
            ),
        )
        return StrictJson.stringify(meta, sortObjectKeys = true)
    }

    fun encodePacket(type: Byte, payload: ByteArray): ByteArray {
        val out = ByteArray(8 + payload.size)
        out[0] = 0x11
        out[1] = type
        out[2] = if (type == TYPE_FULL_CLIENT_REQUEST) 0x10 else 0x00
        out[3] = 0x00
        val len = payload.size
        out[4] = ((len ushr 24) and 0xFF).toByte()
        out[5] = ((len ushr 16) and 0xFF).toByte()
        out[6] = ((len ushr 8) and 0xFF).toByte()
        out[7] = (len and 0xFF).toByte()
        if (payload.isNotEmpty()) {
            System.arraycopy(payload, 0, out, 8, payload.size)
        }
        return out
    }

    fun unpackPacket(
        data: ByteArray,
        maxPayloadBytes: Int = 1_048_576,
        maxGunzipBytes: Int = 2_097_152,
    ): SpeechPacket {
        val malformed = { msg: String -> AsrProtocolException(msg) }
        if (data.size < 8) throw malformed("火山语音响应不完整。")
        val version = (data[0].toInt() and 0xFF) ushr 4
        if (version != 1) throw malformed("火山语音协议版本不支持。")
        var offset = (data[0].toInt() and 0x0F) * 4
        if (offset < 4 || offset > data.size) throw malformed("火山语音协议头长度无效。")

        val type = (data[1].toInt() and 0xFF) ushr 4
        val flags = data[1].toInt() and 0x0F

        fun readU32(): Long {
            if (offset > data.size - 4) throw malformed("火山语音响应字段截断。")
            val value = ((data[offset].toLong() and 0xFF) shl 24) or
                ((data[offset + 1].toLong() and 0xFF) shl 16) or
                ((data[offset + 2].toLong() and 0xFF) shl 8) or
                (data[offset + 3].toLong() and 0xFF)
            offset += 4
            return value
        }

        if ((flags and 1) != 0) readU32()
        if ((flags and 4) != 0) readU32()
        if (type == 15) {
            val code = readU32()
            throw AsrProtocolException("火山识别返回 $code，请检查套餐权限和额度。")
        }
        if (type != 9) throw malformed("火山语音帧类型不支持：$type")

        val payloadLenLong = readU32()
        if (payloadLenLong <= 0L || payloadLenLong > maxPayloadBytes.toLong() || payloadLenLong > (data.size - offset).toLong()) {
            throw malformed("火山语音负载长度无效。")
        }
        val payloadLen = payloadLenLong.toInt()
        val rawPayload = ByteArray(payloadLen)
        System.arraycopy(data, offset, rawPayload, 0, payloadLen)

        val compression = data[2].toInt() and 0x0F
        val jsonBytes = when (compression) {
            0 -> rawPayload
            1 -> gunzipBounded(rawPayload, maxGunzipBytes)
            else -> throw malformed("火山语音压缩格式不支持：$compression")
        }

        val jsonText = String(jsonBytes, StandardCharsets.UTF_8)
        val root = when (
            val parsed = StrictJson.parse(jsonText, maxBytes = maxGunzipBytes, maxDepth = 64, maxArrayElements = 512)
        ) {
            is StrictJsonResult.Success -> parsed.value.asObjOrNull()
            is StrictJsonResult.Failure -> throw malformed("火山语音 JSON 解析失败。")
        } ?: throw malformed("火山语音 JSON 结构无效。")

        val code = root["code"]?.asExactLongOrNull()
        if (code != null && code != 0L && code != 1000L && code != 20_000_000L) {
            throw AsrProtocolException("火山语音识别错误 $code。")
        }
        val resultObj = root["result"]?.asObjOrNull()
            ?: root["result"]?.asArrOrNull()?.items?.firstOrNull()?.asObjOrNull()
        val utterances = resultObj?.get("utterances")?.asArrOrNull()?.items.orEmpty()
        val parts = ArrayList<SpeechPart>(utterances.size)
        for (item in utterances) {
            val obj = item.asObjOrNull() ?: continue
            val t = obj["text"]?.asStringOrNull() ?: continue
            if (t.isBlank()) continue
            parts.add(
                SpeechPart(
                    text = t,
                    startMs = obj["start_time"]?.asExactIntOrNull() ?: -1,
                    endMs = obj["end_time"]?.asExactIntOrNull() ?: -1,
                    final = obj["definite"]?.asBoolOrNull() ?: false,
                ),
            )
        }
        val sentenceId = parts.firstOrNull { !it.final && it.startMs >= 0 }?.startMs?.toLong()
            ?: parts.lastOrNull { it.startMs >= 0 }?.startMs?.toLong()
        val sentenceEnded = parts.isNotEmpty() && parts.all { it.final }
        return SpeechPacket(
            text = resultObj?.get("text")?.asStringOrNull().orEmpty(),
            parts = parts,
            last = (flags and 2) != 0,
            sentenceId = sentenceId,
            sentenceEnded = sentenceEnded,
            sentenceIdIsTimestamp = sentenceId != null,
        )
    }

    /**
     * Inflates gzip bytes strictly capping output at [maxOutputBytes] to block zip-bomb OOMs.
     */
    internal fun gunzipBounded(compressed: ByteArray, maxOutputBytes: Int): ByteArray {
        return try {
            GZIPInputStream(ByteArrayInputStream(compressed)).use { gzip ->
                val out = ByteArrayOutputStream(minOf(compressed.size * 4, maxOutputBytes).coerceAtLeast(256))
                val buffer = ByteArray(8_192)
                var total = 0
                while (true) {
                    val read = gzip.read(buffer)
                    if (read < 0) break
                    total += read
                    if (total > maxOutputBytes) {
                        throw AsrProtocolException("火山语音解压数据超出安全上限。")
                    }
                    out.write(buffer, 0, read)
                }
                if (total == 0) throw AsrProtocolException("火山语音解压内容为空。")
                out.toByteArray()
            }
        } catch (e: AsrProtocolException) {
            throw e
        } catch (_: Exception) {
            throw AsrProtocolException("火山语音 gzip 解压失败。")
        }
    }
}

/**
 * Pure-Kotlin WAV encoder & custom OpenAI-compatible HTTP/Realtime WS codecs.
 */
object CustomAsrCodec {
    sealed interface RealtimeEvent {
        data object Ignored : RealtimeEvent
        data class SpeechActivity(val active: Boolean) : RealtimeEvent
        data class Delta(val text: String) : RealtimeEvent
        data class Completed(val transcript: String) : RealtimeEvent
    }

    fun encodeWavPcm16Mono16k(pcm: ByteArray): ByteArray {
        require(pcm.size <= Int.MAX_VALUE - 44) { "PCM buffer too large for WAV container" }
        val sampleRate = 16_000
        val channels = 1
        val bitsPerSample = 16
        val byteRate = sampleRate * channels * (bitsPerSample / 8)
        val blockAlign = channels * (bitsPerSample / 8)
        val dataSize = pcm.size
        val riffSize = 36 + dataSize

        val out = ByteArray(44 + dataSize)
        fun writeAscii(pos: Int, s: String) {
            for (i in s.indices) out[pos + i] = s[i].code.toByte()
        }
        fun writeU32LE(pos: Int, v: Int) {
            out[pos] = (v and 0xFF).toByte()
            out[pos + 1] = ((v ushr 8) and 0xFF).toByte()
            out[pos + 2] = ((v ushr 16) and 0xFF).toByte()
            out[pos + 3] = ((v ushr 24) and 0xFF).toByte()
        }
        fun writeU16LE(pos: Int, v: Int) {
            out[pos] = (v and 0xFF).toByte()
            out[pos + 1] = ((v ushr 8) and 0xFF).toByte()
        }

        writeAscii(0, "RIFF")
        writeU32LE(4, riffSize)
        writeAscii(8, "WAVE")
        writeAscii(12, "fmt ")
        writeU32LE(16, 16)
        writeU16LE(20, 1) // PCM
        writeU16LE(22, channels)
        writeU32LE(24, sampleRate)
        writeU32LE(28, byteRate)
        writeU16LE(32, blockAlign)
        writeU16LE(34, bitsPerSample)
        writeAscii(36, "data")
        writeU32LE(40, dataSize)
        if (dataSize > 0) {
            System.arraycopy(pcm, 0, out, 44, dataSize)
        }
        return out
    }

    fun transcriptionUrl(baseUrl: String): String {
        val uri = AsrEndpointValidator.parseAndValidate(baseUrl, setOf("http", "https"), allowLocalCleartext = true)
        val cleanPath = (uri.path ?: "").trimEnd('/')
        val fullPath = if (cleanPath.lowercase().endsWith("/audio/transcriptions")) {
            cleanPath
        } else if (cleanPath.lowercase().endsWith("/v1")) {
            "$cleanPath/audio/transcriptions"
        } else {
            "$cleanPath/v1/audio/transcriptions"
        }
        val portPart = if (uri.port != -1) ":${uri.port}" else ""
        return "${uri.scheme.lowercase()}://${uri.host}$portPart$fullPath"
    }

    fun realtimeWsUrl(baseUrl: String, model: String, overrideUrl: String? = null): String {
        val cleanModel = model.trim()
        if (cleanModel.isEmpty() || cleanModel.length > 120 ||
            cleanModel.any { it.isWhitespace() || it == '/' || it == '?' || it == '&' || it == '#' }
        ) {
            throw AsrProtocolException("实时流式模型名称无效。")
        }
        if (!overrideUrl.isNullOrBlank()) {
            AsrEndpointValidator.parseAndValidate(overrideUrl, setOf("ws", "wss"), allowLocalCleartext = true)
            return overrideUrl.trim()
        }
        val uri = AsrEndpointValidator.parseAndValidate(baseUrl, setOf("http", "https", "ws", "wss"), allowLocalCleartext = true)
        val wsScheme = when (uri.scheme.lowercase()) {
            "http", "ws" -> "ws"
            else -> "wss"
        }
        val portPart = if (uri.port != -1) ":${uri.port}" else ""
        val basePath = (uri.path ?: "").trimEnd('/')
        val path = if (basePath.lowercase().endsWith("/realtime")) basePath else "$basePath/realtime"
        return "$wsScheme://${uri.host}$portPart$path?model=$cleanModel"
    }

    fun extractTranscribedText(rawBytes: ByteArray, maxBytes: Int = 1_048_576): String {
        if (rawBytes.size > maxBytes) throw AsrProtocolException("转写响应体积超出上限。")
        val text = String(rawBytes, StandardCharsets.UTF_8)
        val parsed = StrictJson.parse(text, maxBytes = maxBytes, maxDepth = 32, maxArrayElements = 256)
        if (parsed is StrictJsonResult.Success) {
            val obj = parsed.value.asObjOrNull()
            val direct = obj?.get("text")?.asStringOrNull()
            if (direct != null) return direct.trim()
            val nested = obj?.get("result")?.asObjOrNull()?.get("text")?.asStringOrNull()
            if (nested != null) return nested.trim()
        }
        return text.trim()
    }

    /**
     * Builds Realtime WS `session.update` forcing `modalities: ["text"]` for zero speaker self-echo.
     */
    fun buildRealtimeSessionUpdateJson(
        eventId: String,
        transcriptionModel: String,
        prefixPaddingMs: Int = 140,
        silenceDurationMs: Int = 240,
    ): String {
        val root = StrictJson.objOf(
            "event_id" to JsonValue.Str(eventId),
            "session" to StrictJson.objOf(
                "input_audio_format" to JsonValue.Str("pcm16"),
                "input_audio_transcription" to StrictJson.objOf(
                    "model" to JsonValue.Str(transcriptionModel),
                ),
                "instructions" to JsonValue.Str("你是实时语音转写通道，只忠实识别用户语音。"),
                "modalities" to StrictJson.arrOf(JsonValue.Str("text")),
                "turn_detection" to StrictJson.objOf(
                    "prefix_padding_ms" to JsonValue.NumInt(prefixPaddingMs.toLong()),
                    "silence_duration_ms" to JsonValue.NumInt(silenceDurationMs.toLong()),
                    "threshold" to JsonValue.NumDouble(0.4),
                    "type" to JsonValue.Str("server_vad"),
                ),
            ),
            "type" to JsonValue.Str("session.update"),
        )
        return StrictJson.stringify(root, sortObjectKeys = true)
    }

    fun buildRealtimeAudioAppendJson(pcm16: ByteArray): String {
        val encoded = Base64.getEncoder().encodeToString(pcm16)
        return StrictJson.stringify(
            StrictJson.objOf(
                "audio" to JsonValue.Str(encoded),
                "type" to JsonValue.Str("input_audio_buffer.append"),
            ),
            sortObjectKeys = true,
        )
    }

    fun buildRealtimeCommitJson(): String = """{"type":"input_audio_buffer.commit"}"""

    fun parseRealtimeEvent(data: ByteArray, maxBytes: Int = 1_048_576): RealtimeEvent {
        if (data.size > maxBytes) throw AsrProtocolException("自定义实时语音事件超出上限。")
        val text = String(data, StandardCharsets.UTF_8)
        val obj = when (val parsed = StrictJson.parse(text, maxBytes = maxBytes, maxDepth = 64, maxArrayElements = 256)) {
            is StrictJsonResult.Success -> parsed.value.asObjOrNull()
            is StrictJsonResult.Failure -> return RealtimeEvent.Ignored
        } ?: return RealtimeEvent.Ignored
        return when (obj["type"]?.asStringOrNull()) {
            "error" -> {
                val msg = obj["error"]?.asObjOrNull()?.get("message")?.asStringOrNull()
                    ?: "自定义实时语音返回错误。"
                val safe = UnicodeCodePointUtils.takeCodePoints(TextSecurity.redactSensitive(msg), 200)
                throw AsrProtocolException(safe)
            }
            "input_audio_buffer.speech_started" -> RealtimeEvent.SpeechActivity(true)
            "input_audio_buffer.speech_stopped" -> RealtimeEvent.SpeechActivity(false)
            "conversation.item.input_audio_transcription.delta" -> {
                val delta = obj["delta"]?.asStringOrNull() ?: obj["stash"]?.asStringOrNull().orEmpty()
                if (delta.isEmpty()) RealtimeEvent.Ignored else RealtimeEvent.Delta(delta)
            }
            "conversation.item.input_audio_transcription.completed" -> {
                val transcript = obj["transcript"]?.asStringOrNull().orEmpty().trim()
                RealtimeEvent.Completed(transcript)
            }
            else -> RealtimeEvent.Ignored
        }
    }
}
