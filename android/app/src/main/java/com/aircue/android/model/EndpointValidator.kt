package com.aircue.android.model

import com.aircue.android.safety.TextSecurity
import java.net.URI
import java.net.URISyntaxException
import java.net.URLDecoder
import java.net.URLEncoder
import java.nio.charset.StandardCharsets
import java.util.Locale

/**
 * Strict endpoint, model ID, and realtime override validator.
 * Mirrors macOS `Endpoint` in `Sources/Connection.swift`:
 * - Requires HTTPS/WSS for public hosts; HTTP/WS allowed only for loopback (`localhost`, `127.0.0.1`, `::1`).
 * - Rejects userinfo, fragments, path traversal (`..`), double slashes, backslashes, whitespace.
 * - Rejects credential-bearing query parameters (`api_key`, `token`, `secret`, `authorization`, etc.).
 * - Never leaks raw secrets into thrown error messages.
 */
object EndpointValidator {

    private val CREDENTIAL_QUERY_KEYS = setOf(
        "api_key", "api-key", "apikey", "key", "access_token", "token", "authorization", "secret"
    )

    private val KNOWN_HTTP_SUFFIXES = listOf(
        "/chat/completions", "/responses", "/models", "/audio/transcriptions"
    )

    fun isLocalHost(host: String): Boolean {
        val h = host.trim().lowercase(Locale.ROOT)
        return h == "localhost" || h == "127.0.0.1" || h == "::1" || h == "[::1]"
    }

    fun isLocalEndpoint(endpoint: String): Boolean {
        val host = runCatching { URI(endpoint.trim()).host }.getOrNull() ?: return false
        return isLocalHost(host)
    }

    fun normalize(raw: String): String {
        val trimmed = raw.trim()
        if (trimmed.isEmpty() ||
            trimmed != TextSecurity.redactSensitive(trimmed) ||
            TextSecurity.containsSecret(trimmed) ||
            trimmed.any { it.isWhitespace() || it == '\n' || it == '\r' }
        ) {
            throw IllegalArgumentException("请填写有效的服务地址（如 https://api.openai.com/v1）。")
        }
        val uri = parseStrictUri(trimmed, "服务地址格式无效。")
        val scheme = uri.scheme?.lowercase(Locale.ROOT) ?: throw IllegalArgumentException("请填写 HTTPS 服务地址。")
        val host = uri.host?.lowercase(Locale.ROOT)?.takeIf { it.isNotEmpty() }
            ?: throw IllegalArgumentException("服务地址缺少主机名。")
        if (uri.rawUserInfo != null ||
            uri.rawAuthority?.contains('@') == true ||
            uri.rawQuery != null ||
            uri.rawFragment != null ||
            host.endsWith(".")
        ) {
            throw IllegalArgumentException("服务地址不允许包含账号信息、尾点主机名、查询参数或锚点。")
        }
        val schemeAllowed = scheme == "https" || (scheme == "http" && isLocalHost(host))
        if (!schemeAllowed) {
            throw IllegalArgumentException("请填写 HTTPS 服务地址。HTTP 仅支持本机回环服务（localhost / 127.0.0.1 / ::1）。")
        }
        val rawPath = uri.rawPath ?: ""
        validatePathSafety(rawPath)
        var path = rawPath
        while (path.endsWith("/")) path = path.dropLast(1)
        for (suffix in KNOWN_HTTP_SUFFIXES) {
            if (path.lowercase(Locale.ROOT).endsWith(suffix)) {
                path = path.dropLast(suffix.length)
                while (path.endsWith("/")) path = path.dropLast(1)
            }
        }
        val normalizedPort = normalizePort(scheme, uri.port)
        return buildUriString(scheme, host, normalizedPort, path, query = null)
    }

    fun httpApiBase(raw: String): String {
        val normalized = normalize(raw)
        val uri = URI(normalized)
        val path = uri.rawPath.orEmpty()
        return if (path.isEmpty()) {
            buildUriString(uri.scheme, uri.host, uri.port, "/v1", query = null)
        } else {
            normalized
        }
    }

    fun validateModelName(model: String): String {
        val clean = model.trim()
        if (clean.isEmpty() ||
            TextSecurity.codePointCount(clean) > 180 ||
            clean.any { it.isWhitespace() || it == '?' || it == '&' || it == '#' || it.code < 0x20 || it.code == 0x7F } ||
            TextSecurity.containsSecret(clean)
        ) {
            throw IllegalArgumentException("模型名称无效，请勿填入空白、查询符或密钥。")
        }
        return clean
    }

    fun validateRealtimeOverride(raw: String): String {
        val trimmed = raw.trim()
        if (trimmed.isEmpty() ||
            TextSecurity.containsSecret(trimmed) ||
            trimmed.any { it.isWhitespace() || it == '\n' || it == '\r' }
        ) {
            throw IllegalArgumentException("自定义实时流地址无效。")
        }
        val uri = parseStrictUri(trimmed, "自定义实时流地址格式无效。")
        val scheme = uri.scheme?.lowercase(Locale.ROOT) ?: throw IllegalArgumentException("自定义实时流地址缺少协议。")
        val host = uri.host?.lowercase(Locale.ROOT)?.takeIf { it.isNotEmpty() }
            ?: throw IllegalArgumentException("自定义实时流地址缺少主机名。")
        if (uri.rawUserInfo != null ||
            uri.rawAuthority?.contains('@') == true ||
            uri.rawFragment != null ||
            host.endsWith(".")
        ) {
            throw IllegalArgumentException("自定义实时流地址不允许包含账号信息、尾点主机名或锚点。")
        }
        val schemeAllowed = scheme == "wss" || scheme == "https" ||
            ((scheme == "ws" || scheme == "http") && isLocalHost(host))
        if (!schemeAllowed) {
            throw IllegalArgumentException("自定义实时流地址需为 WSS/HTTPS，WS/HTTP 仅支持本机回环服务（localhost / 127.0.0.1 / ::1）。")
        }
        validatePathSafety(uri.rawPath.orEmpty())
        rejectCredentialQueryParams(uri.rawQuery)
        val normalizedPort = normalizePort(scheme, uri.port)
        return buildUriString(scheme, host, normalizedPort, uri.rawPath.orEmpty(), uri.rawQuery)
    }

    fun rejectCredentialQueryParams(rawQuery: String?) {
        if (rawQuery.isNullOrEmpty()) return
        for (pair in rawQuery.split('&')) {
            if (pair.isEmpty()) continue
            val eqIdx = pair.indexOf('=')
            val rawKey = if (eqIdx >= 0) pair.substring(0, eqIdx) else pair
            val decodedKey = runCatching {
                URLDecoder.decode(rawKey, StandardCharsets.UTF_8.name())
            }.getOrDefault(rawKey).lowercase(Locale.ROOT)
            if (decodedKey in CREDENTIAL_QUERY_KEYS) {
                throw IllegalArgumentException("请移除地址中的密钥，改填 API 密钥栏。")
            }
        }
    }

    fun realtimeUrl(baseUrl: String, model: String, override: String? = null): String {
        val cleanModel = validateModelName(model)
        val encodedModel = URLEncoder.encode(cleanModel, StandardCharsets.UTF_8.name())
        if (!override.isNullOrBlank()) {
            val valid = validateRealtimeOverride(override)
            val uri = URI(valid)
            val wsScheme = when (uri.scheme.lowercase(Locale.ROOT)) {
                "https" -> "wss"
                "http" -> "ws"
                else -> uri.scheme.lowercase(Locale.ROOT)
            }
            val filteredQuery = uri.rawQuery
                ?.split('&')
                ?.filter { seg ->
                    seg.isNotEmpty() && seg.substringBefore('=').lowercase(Locale.ROOT) != "model"
                }
                ?.toMutableList()
                ?: mutableListOf()
            filteredQuery.add("model=$encodedModel")
            return buildUriString(
                wsScheme,
                uri.host.lowercase(Locale.ROOT),
                normalizePort(wsScheme, uri.port),
                uri.rawPath.orEmpty(),
                filteredQuery.joinToString("&")
            )
        }
        val normalized = normalize(baseUrl)
        val uri = URI(normalized)
        val host = uri.host.lowercase(Locale.ROOT)
        val wsScheme = if (uri.scheme.lowercase(Locale.ROOT) == "http") "ws" else "wss"
        val path = if (host.contains("aliyuncs.com")) {
            "/api-ws/v1/realtime"
        } else {
            var p = uri.rawPath.orEmpty()
            while (p.endsWith("/")) p = p.dropLast(1)
            if (!p.lowercase(Locale.ROOT).endsWith("/realtime")) p += "/realtime"
            p
        }
        return buildUriString(wsScheme, host, normalizePort(wsScheme, uri.port), path, "model=$encodedModel")
    }

    fun webrtcUrl(baseUrl: String, model: String, override: String? = null): String {
        val cleanModel = validateModelName(model)
        val encodedModel = URLEncoder.encode(cleanModel, StandardCharsets.UTF_8.name())
        if (!override.isNullOrBlank()) {
            val valid = validateRealtimeOverride(override)
            val uri = URI(valid)
            val httpScheme = when (uri.scheme.lowercase(Locale.ROOT)) {
                "wss" -> "https"
                "ws" -> "http"
                else -> uri.scheme.lowercase(Locale.ROOT)
            }
            val filteredQuery = uri.rawQuery
                ?.split('&')
                ?.filter { seg ->
                    seg.isNotEmpty() && seg.substringBefore('=').lowercase(Locale.ROOT) != "model"
                }
                ?.toMutableList()
                ?: mutableListOf()
            filteredQuery.add("model=$encodedModel")
            return buildUriString(
                httpScheme,
                uri.host.lowercase(Locale.ROOT),
                normalizePort(httpScheme, uri.port),
                uri.rawPath.orEmpty(),
                filteredQuery.joinToString("&")
            )
        }
        val normalized = normalize(baseUrl)
        val uri = URI(normalized)
        val host = uri.host.lowercase(Locale.ROOT)
        val scheme = uri.scheme.lowercase(Locale.ROOT)
        val path = if (host.contains("aliyuncs.com")) {
            "/api/v1/webrtc/realtime"
        } else {
            var p = uri.rawPath.orEmpty()
            while (p.endsWith("/")) p = p.dropLast(1)
            if (!p.lowercase(Locale.ROOT).endsWith("/realtime/calls")) p += "/realtime/calls"
            p
        }
        return buildUriString(scheme, host, normalizePort(scheme, uri.port), path, "model=$encodedModel")
    }

    fun sameEndpoint(lhs: String, rhs: String): Boolean {
        val a = runCatching { normalize(lhs) }.getOrNull() ?: return false
        val b = runCatching { normalize(rhs) }.getOrNull() ?: return false
        return a == b
    }

    /**
     * Strict same-origin check across HTTP/WS pairs:
     * - `https` / `wss` map to scheme group `"https"` (default port 443).
     * - Loopback `http` / `ws` map to scheme group `"http"` (default port 80).
     * - Rejects userinfo, `@`, `#`, fragments, trailing dot hosts, and non-loopback cleartext.
     */
    fun sameOrigin(lhs: String, rhs: String): Boolean {
        val a = parseOrigin(lhs) ?: return false
        val b = parseOrigin(rhs) ?: return false
        return a == b
    }

    private data class NormalizedOrigin(
        val schemeGroup: String,
        val host: String,
        val effectivePort: Int,
    )

    private fun parseOrigin(raw: String): NormalizedOrigin? {
        val trimmed = raw.trim()
        if (trimmed.isEmpty() ||
            trimmed.any { it.isWhitespace() || it == '\n' || it == '\r' } ||
            TextSecurity.containsSecret(trimmed)
        ) {
            return null
        }
        val uri = runCatching { URI(trimmed) }.getOrNull() ?: return null
        if (uri.rawUserInfo != null || uri.rawAuthority?.contains('@') == true || uri.rawFragment != null) {
            return null
        }
        val rawScheme = uri.scheme?.lowercase(Locale.ROOT) ?: return null
        val host = uri.host?.lowercase(Locale.ROOT)?.takeIf { it.isNotEmpty() } ?: return null
        if (host.endsWith(".")) return null
        val schemeGroup = when (rawScheme) {
            "https", "wss" -> "https"
            "http", "ws" -> if (isLocalHost(host)) "http" else return null
            else -> return null
        }
        val effectivePort = when {
            uri.port > 0 -> uri.port
            schemeGroup == "https" -> 443
            else -> 80
        }
        return NormalizedOrigin(schemeGroup, host, effectivePort)
    }

    fun candidateVaultKeys(normalizedEndpoint: String): List<String> {
        val keys = mutableListOf(normalizedEndpoint)
        val uri = runCatching { URI(normalizedEndpoint) }.getOrNull() ?: return keys
        val path = uri.rawPath.orEmpty()
        val alt = when {
            path.isEmpty() -> buildUriString(uri.scheme, uri.host, uri.port, "/v1", null)
            path == "/v1" -> buildUriString(uri.scheme, uri.host, uri.port, "", null)
            else -> null
        }
        if (alt != null && alt != normalizedEndpoint) {
            keys.add(alt)
        }
        return keys
    }

    fun redactErrorSnippet(raw: String, maxCodePoints: Int = 200): String {
        val compact = TextSecurity.redactSensitive(raw)
            .replace(Regex("\\s+"), " ")
            .trim()
        return TextSecurity.truncateCodePoints(compact, maxCodePoints)
    }

    private fun parseStrictUri(raw: String, errorMsg: String): URI {
        return try {
            URI(raw)
        } catch (_: URISyntaxException) {
            throw IllegalArgumentException(errorMsg)
        }
    }

    private fun validatePathSafety(path: String) {
        if (path.contains("..") || path.contains("//") || path.contains('\\')) {
            throw IllegalArgumentException("服务地址路径包含非法片段。")
        }
    }

    private fun normalizePort(scheme: String, port: Int): Int {
        if (port == -1) return -1
        return when {
            (scheme == "https" || scheme == "wss") && port == 443 -> -1
            (scheme == "http" || scheme == "ws") && port == 80 -> -1
            else -> port
        }
    }

    private fun buildUriString(
        scheme: String,
        host: String,
        port: Int,
        path: String,
        query: String?
    ): String {
        val sb = StringBuilder()
        sb.append(scheme).append("://").append(host)
        if (port > 0) sb.append(':').append(port)
        if (path.isNotEmpty()) {
            if (!path.startsWith('/')) sb.append('/')
            sb.append(path)
        }
        if (!query.isNullOrEmpty()) {
            sb.append('?').append(query)
        }
        return sb.toString()
    }
}
