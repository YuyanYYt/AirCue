package com.aircue.android.model

import com.aircue.android.safety.JsonValue
import com.aircue.android.safety.StrictJson
import com.aircue.android.safety.StrictJsonResult
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeout
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import java.io.ByteArrayOutputStream
import java.io.Closeable
import java.io.File
import java.io.FileOutputStream
import java.io.IOException
import java.math.BigInteger
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.ServerSocket
import java.net.Socket
import java.net.SocketTimeoutException
import java.net.URI
import java.net.URLDecoder
import java.nio.charset.StandardCharsets
import java.nio.file.AtomicMoveNotSupportedException
import java.nio.file.Files
import java.nio.file.LinkOption
import java.nio.file.Path
import java.nio.file.StandardCopyOption
import java.nio.file.attribute.PosixFilePermission
import java.nio.file.attribute.PosixFilePermissions
import java.security.KeyFactory
import java.security.MessageDigest
import java.security.SecureRandom
import java.security.Signature
import java.security.spec.RSAPublicKeySpec
import java.time.Instant
import java.util.Base64
import java.util.EnumSet
import java.util.Locale
import java.util.UUID
import java.util.concurrent.Executors
import java.util.concurrent.Semaphore
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicReference

/**
 * Native Android Sign-in-with-ChatGPT (SIWC) OAuth 2.0 + PKCE (S256) + Dynamic Agent Registration + JWKS RS256 manager.
 *
 * Parity with macOS `ChatGPTSubscriptionManager` (`Sources/ChatGPTSubscription.swift`), with stronger at-rest encryption:
 * - Zero extra Gradle dependencies (pure JDK/Android stdlib + existing OkHttp + StrictJson + SecretCipher).
 * - Hard-pinned official `auth.openai.com` / `api.openai.com` HTTPS port-443 endpoints (zero redirects, zero cookies, zero cache).
 * - Loopback `127.0.0.1:0` RFC 8252 callback server with `reuseAddress = false`, single-use constant-time `state`, strict `Host`, CSP.
 * - Encrypted session file (`chatgpt_siwc.enc.json`) sealed via [SecretCipher] with AAD `"aircue:siwc:v1:session"`.
 * - Single-flight [Mutex] renewal coordinator; persists rotating refresh tokens BEFORE updating in-memory state.
 * - Zero tokens, emails (in logs), or JWTs ever leak via `toString()`, exceptions, or [redact].
 */
class ChatGptSubscriptionManager(
    private val directory: File,
    private val cipher: SecretCipher,
    httpClient: OkHttpClient = AirCueHttpClient.shared,
    private val browserOpener: ((String) -> Boolean)? = null,
    private val clockSeconds: () -> Long = { System.currentTimeMillis() / 1000L },
    private val overrideTokenEndpointForTesting: String? = null,
    private val overrideJwksEndpointForTesting: String? = null,
    private val overrideModelsEndpointForTesting: String? = null,
    private val overrideResponsesEndpointForTesting: String? = null,
    private val overrideRevokeEndpointForTesting: String? = null,
    private val loginTimeoutSeconds: Long = LOGIN_TIMEOUT_SECONDS,
) {
    private val http: OkHttpClient = AirCueHttpClient.withTimeouts(
        base = httpClient,
        connectTimeoutSec = 15,
        readTimeoutSec = 25,
        writeTimeoutSec = 20,
        callTimeoutSec = 30,
    ).newBuilder()
        .cache(null)
        .cookieJar(okhttp3.CookieJar.NO_COOKIES)
        .followRedirects(false)
        .followSslRedirects(false)
        .build()

    private val sessionFile = File(directory, SESSION_FILE_NAME)
    private val stateLock = Any()
    private val fileLock = Mutex()
    private val renewMutex = Mutex()
    private val quietScope = CoroutineScope(SupervisorJob() + Dispatchers.IO)

    private var lastQuietAttemptNanos: Long? = null

    private var saved: SavedSession = SavedSession()
    private var hasLoadedDisk: Boolean = false
    private var stoppedReason: String? = null
    private var plainTier: Boolean = false
    private var plainReasoning: Boolean = false
    private var activeLoginId: String? = null
    private var activeLoginServer: LoopbackCallbackServer? = null

    data class SavedSession(
        val host: String = "",
        val client: String = "",
        val subject: String = "",
        val email: String = "",
        val scopes: List<String> = emptyList(),
        val access: String = "",
        val refresh: String = "",
        val until: Long = 0L,
        val renewFrom: Long = 0L,
    ) {
        val isSignedIn: Boolean get() = refresh.isNotEmpty()
        val hasDirectScope: Boolean get() = scopes.contains(DIRECT_SCOPE)

        fun remainingSeconds(now: Long): Long = if (access.isEmpty()) 0L else (until - now)

        fun signedOut(): SavedSession = SavedSession(host = host, client = client)

        fun withTokenResponse(json: JsonValue.Obj, now: Long): SavedSession {
            val accessToken = json["access_token"]?.asStringOrNull().orEmpty()
            val refreshToken = json["refresh_token"]?.asStringOrNull().orEmpty()
            val expiresIn = jsonLong(json["expires_in"])
            val tokenType = json["token_type"]?.asStringOrNull().orEmpty()
            if (accessToken.isEmpty() || refreshToken.isEmpty() || expiresIn == null || expiresIn <= 0L) {
                throw SiwcException("登录服务返回的内容不完整。")
            }
            if (accessToken.any { it.isWhitespace() } || refreshToken.any { it.isWhitespace() }) {
                throw SiwcException("登录服务返回的凭据含有无效字符。")
            }
            if (!tokenType.equals("bearer", ignoreCase = true)) {
                throw SiwcException("登录服务返回了未知的凭据类型。")
            }
            val parsedScopes = json["scope"]?.asStringOrNull()
                ?.trim()
                ?.takeIf { it.isNotEmpty() }
                ?.split(Regex("\\s+"))
                ?: scopes
            val parsedRenewFrom = parseEarliestRefreshAt(json["earliest_refresh_at"]) ?: 0L
            val newUntil = if (Long.MAX_VALUE - now < expiresIn) Long.MAX_VALUE else now + expiresIn
            return copy(
                scopes = parsedScopes,
                access = accessToken,
                refresh = refreshToken,
                until = newUntil,
                renewFrom = parsedRenewFrom,
            )
        }

        override fun toString(): String =
            "SavedSession(signedIn=$isSignedIn, hasClient=${client.isNotEmpty()}, hasDirectScope=$hasDirectScope, scopesCount=${scopes.size}, until=$until)"
    }

    data class Status(
        val signedIn: Boolean,
        val hasDirectScope: Boolean,
        val email: String,
        val stoppedReason: String?,
        val isAuthenticating: Boolean,
    ) {
        val ready: Boolean get() = signedIn && hasDirectScope && stoppedReason == null

        override fun toString(): String =
            "ChatGptSubscriptionStatus(signedIn=$signedIn, hasDirectScope=$hasDirectScope, ready=$ready, isAuthenticating=$isAuthenticating, halted=${stoppedReason != null})"
    }

    data class LoginAttempt(
        val state: String,
        val nonce: String,
        val codeVerifier: String,
    ) {
        override fun toString(): String = "LoginAttempt(redacted)"

        companion object {
            fun generate(): LoginAttempt = LoginAttempt(
                state = randomBase64Url(32),
                nonce = randomBase64Url(32),
                codeVerifier = randomBase64Url(32),
            )
        }
    }

    data class SiwcTrouble(
        val code: String,
        val param: String,
        val text: String,
    )

    data class SiwcModelEntry(
        val slug: String,
        val displayName: String,
    )

    data class VerifiedIdToken(
        val subject: String,
        val email: String,
        val issuer: String,
        val expiresAt: Long,
        val issuedAt: Long,
    ) {
        override fun toString(): String =
            "VerifiedIdToken(hasSubject=${subject.isNotEmpty()}, hasEmail=${email.isNotEmpty()}, expiresAt=$expiresAt)"
    }

    sealed interface CallbackParseResult {
        data class Ignored(val reason: String) : CallbackParseResult
        data class Failed(val reason: String) : CallbackParseResult
        data class Code(val code: String, val clientId: String) : CallbackParseResult {
            override fun toString(): String = "CallbackParseResult.Code(redacted, hasClientId=${clientId.isNotEmpty()})"
        }
    }

    enum class RefusalResolution { RETRY, NOT_HANDLED }

    val currentStatus: Status
        get() {
            ensureLoadedFromDiskIfNeeded()
            return synchronized(stateLock) { buildStatusLocked() }
        }

    val isSignedInAndAuthorized: Boolean
        get() = currentStatus.let { it.signedIn && it.hasDirectScope }

    fun reloadFromDisk(): Status {
        val loaded = runCatching { loadSessionFromDisk() }.getOrNull()
        return synchronized(stateLock) {
            saved = loaded ?: SavedSession()
            hasLoadedDisk = true
            buildStatusLocked()
        }
    }

    fun resetHalt() {
        synchronized(stateLock) { stoppedReason = null }
    }

    fun redact(text: String): String {
        if (text.isEmpty()) return text
        val (access, refresh) = synchronized(stateLock) { saved.access to saved.refresh }
        var out = text
        if (access.isNotEmpty()) {
            out = out.replace("Bearer $access", "[token]")
            out = out.replace(access, "[token]")
        }
        if (refresh.isNotEmpty()) {
            out = out.replace(refresh, "[token]")
        }
        return JWT_REGEX.replace(out, "[token]")
    }

    fun resolvedResponsesEndpoint(): String =
        resolveInferenceEndpoint(RESPONSES_URL, overrideResponsesEndpointForTesting)

    suspend fun bearerHeaderValue(): String {
        ensureLoadedFromDiskIfNeeded()
        val snap = synchronized(stateLock) {
            Quad(stoppedReason, saved.isSignedIn, saved.hasDirectScope, saved.remainingSeconds(clockSeconds()) to saved.renewFrom)
        }
        snap.stopped?.let { throw SiwcException(it) }
        if (!snap.signedIn) throw SiwcException("未登录 ChatGPT，请先在「模型方案 → 视觉」中登录。")
        if (!snap.hasDirect) throw SiwcException("登录时未授权使用 ChatGPT 订阅，请重新登录并在网页上同意。")

        val (left, renewFrom) = snap.timing
        if (left < LAST_SECONDS) {
            renewSingleFlight(badToken = "", enoughSeconds = LAST_SECONDS)
        } else if (left < SOON_SECONDS && clockSeconds() >= renewFrom) {
            val shouldQuietRenew = synchronized(stateLock) {
                val nowNanos = System.nanoTime()
                val prev = lastQuietAttemptNanos
                if (prev == null || nowNanos - prev >= QUIET_RETRY_COOLDOWN_NANOS) {
                    lastQuietAttemptNanos = nowNanos
                    true
                } else {
                    false
                }
            }
            if (shouldQuietRenew) {
                quietScope.launch {
                    runCatching { renewSingleFlight(badToken = "", enoughSeconds = SOON_SECONDS) }
                }
            }
        }

        val (stoppedAfter, access) = synchronized(stateLock) { stoppedReason to saved.access }
        stoppedAfter?.let { throw SiwcException(it) }
        if (access.isEmpty() || access.any { it.isWhitespace() || it.code < 0x20 || it.code == 0x7F }) {
            throw SiwcException("ChatGPT 凭据无效，请重新登录。")
        }
        return "Bearer $access"
    }

    suspend fun login(fresh: Boolean = false): Status {
        var session = fileLock.withLock {
            var existing = loadSessionFromDiskOrEmpty()
            if (existing.host.isEmpty()) {
                existing = existing.copy(host = "urn:uuid:${UUID.randomUUID().toString().lowercase(Locale.ROOT)}")
                saveSessionAtomically(existing)
            }
            existing
        }
        if (fresh) {
            session = SavedSession(host = session.host)
        }

        val attempt = LoginAttempt.generate()
        val server = LoopbackCallbackServer(
            expectedState = attempt.state,
            existingClientId = session.client,
        )
        val redirectUri = "http://127.0.0.1:${server.port}$CALLBACK_PATH"
        val authUrl = buildAuthorizeUrl(session, attempt, redirectUri)

        val loginId = UUID.randomUUID().toString()
        val prior = synchronized(stateLock) {
            val old = activeLoginServer
            activeLoginId = loginId
            activeLoginServer = server
            old
        }
        prior?.cancel()

        return try {
            server.start()
            val opener = browserOpener ?: throw SiwcException("无法打开系统浏览器完成 ChatGPT 登录。")
            val opened = try {
                opener(authUrl)
            } catch (ce: CancellationException) {
                throw ce
            } catch (_: Exception) {
                false
            }
            if (!opened) throw SiwcException("无法打开系统浏览器完成 ChatGPT 登录。")

            val (code, returnedClientId) = withTimeout(loginTimeoutSeconds * 1000L) {
                server.awaitCallback()
            }

            fileLock.withLock {
                val diskSnapshot = runCatching { loadSessionFromDisk() }.getOrNull()
                if (!fresh && diskSnapshot != null) {
                    val priorHost = session.host
                    session = diskSnapshot
                    if (session.host.isEmpty()) {
                        session = session.copy(
                            host = priorHost.ifEmpty { "urn:uuid:${UUID.randomUUID().toString().lowercase(Locale.ROOT)}" },
                        )
                    }
                }
                if (session.client.isEmpty()) {
                    session = session.copy(client = returnedClientId)
                    if (diskSnapshot?.isSignedIn != true) {
                        saveSessionAtomically(session)
                    }
                }

                val tokenEndpoint = resolveAuthEndpoint(TOKEN_URL, overrideTokenEndpointForTesting)
                val (tokenStatus, tokenBytes) = postForm(
                    tokenEndpoint,
                    listOf(
                        "grant_type" to "authorization_code",
                        "client_id" to returnedClientId,
                        "code" to code,
                        "code_verifier" to attempt.codeVerifier,
                        "redirect_uri" to redirectUri,
                        "resource" to RESOURCE,
                    ),
                )
                if (tokenStatus !in 200..299) {
                    val trouble = parseTrouble(tokenBytes)
                    val suffix = if (trouble.code.isEmpty()) "" else " ${trouble.code}"
                    throw SiwcException("换取 ChatGPT 凭据失败（HTTP $tokenStatus$suffix）。")
                }
                val tokenObj = parseJsonObject(tokenBytes)
                    ?: throw SiwcException("换取凭据返回格式无法解析。")

                val jwksEndpoint = resolveAuthEndpoint(JWKS_URL, overrideJwksEndpointForTesting)
                val (jwksStatus, jwksBytes) = getData(jwksEndpoint, bearer = null)
                if (jwksStatus !in 200..299) {
                    throw SiwcException("无法获取登录服务公钥（HTTP $jwksStatus）。")
                }

                val idToken = tokenObj["id_token"]?.asStringOrNull().orEmpty()
                val verified = verifyIdToken(
                    token = idToken,
                    jwksBytes = jwksBytes,
                    clientId = returnedClientId,
                    expectedNonce = attempt.nonce,
                    now = clockSeconds(),
                )
                if (session.isSignedIn && session.subject.isNotEmpty() && session.subject != verified.subject) {
                    throw SiwcException("登录的是另一个 ChatGPT 账号，原登录保持不变。如需更换请使用「切换账号」。")
                }

                val updated = session.copy(
                    client = returnedClientId,
                    subject = verified.subject,
                    email = verified.email,
                    scopes = emptyList(),
                ).withTokenResponse(tokenObj, now = clockSeconds())

                if (!updated.hasDirectScope) {
                    if (diskSnapshot?.isSignedIn != true) {
                        val cleared = updated.signedOut()
                        saveSessionAtomically(cleared)
                        synchronized(stateLock) {
                            saved = cleared
                            hasLoadedDisk = true
                        }
                    }
                    throw SiwcException("登录时未授权使用 ChatGPT 订阅，请重新登录并在网页上同意。")
                }

                saveSessionAtomically(updated)
                synchronized(stateLock) {
                    saved = updated
                    hasLoadedDisk = true
                    stoppedReason = null
                    plainTier = false
                    plainReasoning = false
                    buildStatusLocked()
                }
            }
        } catch (ce: CancellationException) {
            server.cancel()
            throw ce
        } finally {
            server.close()
            synchronized(stateLock) {
                if (activeLoginId == loginId) {
                    activeLoginId = null
                    activeLoginServer = null
                }
            }
        }
    }

    fun cancelLogin() {
        val current = synchronized(stateLock) {
            val s = activeLoginServer
            activeLoginServer = null
            activeLoginId = null
            s
        }
        current?.cancel()
    }

    suspend fun logout(): Pair<Boolean, Boolean> {
        cancelLogin()
        return try {
            fileLock.withLock {
                val diskSession = loadSessionFromDisk()
                if (diskSession == null || !diskSession.isSignedIn) {
                    synchronized(stateLock) {
                        saved = saved.signedOut()
                        hasLoadedDisk = true
                        stoppedReason = null
                        plainTier = false
                        plainReasoning = false
                    }
                    return@withLock true to false
                }
                var remoteRevoked = false
                val revokeUrl = runCatching { resolveAuthEndpoint(REVOKE_URL, overrideRevokeEndpointForTesting) }.getOrNull()
                if (revokeUrl != null) {
                    val res = runCatching {
                        postForm(
                            revokeUrl,
                            listOf(
                                "token" to diskSession.refresh,
                                "token_type_hint" to "refresh_token",
                                "client_id" to diskSession.client,
                            ),
                        )
                    }.getOrNull()
                    if (res != null && res.first in 200..299) {
                        remoteRevoked = true
                    }
                }
                val cleared = diskSession.signedOut()
                saveSessionAtomically(cleared)
                synchronized(stateLock) {
                    saved = cleared
                    hasLoadedDisk = true
                    stoppedReason = null
                    plainTier = false
                    plainReasoning = false
                }
                true to remoteRevoked
            }
        } catch (_: Exception) {
            synchronized(stateLock) {
                saved = saved.signedOut()
                stoppedReason = null
                plainTier = false
                plainReasoning = false
            }
            false to false
        }
    }

    suspend fun fetchModelEntries(): List<SiwcModelEntry> {
        val endpoint = resolveInferenceEndpoint(MODELS_URL, overrideModelsEndpointForTesting)
        var renewed = false
        while (true) {
            val bearer = bearerHeaderValue()
            val (status, bytes) = getData(endpoint, bearer = bearer)
            if (status !in 200..299) {
                val trouble = parseTrouble(bytes)
                terminalMessage(trouble.code)?.let {
                    halt(it)
                    throw SiwcException(it)
                }
                if (status == 401 && !renewed) {
                    renewed = true
                    renewSingleFlight(bearer.removePrefix("Bearer "), LAST_SECONDS)
                    continue
                }
                val safeDetail = redact(trouble.text)
                val codePart = if (trouble.code.isEmpty()) "" else " ${trouble.code}"
                val detailPart = if (safeDetail.isEmpty()) "" else "：$safeDetail"
                throw SiwcException("无法获取 ChatGPT 模型列表（HTTP $status$codePart）$detailPart")
            }
            return parseSiwcModelEntries(bytes)
        }
    }

    /**
     * Shapes an OpenAI Responses request body map for strict SIWC compatibility:
     * - Strips all 19 forbidden keys.
     * - Forces `store = false`, `stream = true`, `parallel_tool_calls`, `tool_choice = "required"`.
     * - Wraps tool definitions inside the `pc` namespace (matching macOS `ChatGPTSubscription.swift`).
     */
    fun fitResponsesBody(
        fields: LinkedHashMap<String, JsonValue>,
        enableParallelToolCalls: Boolean,
        isStructuredJson: Boolean,
        usePriorityTier: Boolean = false,
    ) {
        val (stopped, usePlainTier, usePlainReasoning) = synchronized(stateLock) {
            Triple(stoppedReason, plainTier, plainReasoning)
        }
        stopped?.let { throw SiwcException(it) }

        val existingTools = fields["tools"]?.asArrOrNull()?.items?.mapNotNull { it.asObjOrNull() }
        val toolChoiceIsNone = fields["tool_choice"]?.asStringOrNull()?.equals("none", ignoreCase = true) == true
        val useRespondJson = isStructuredJson || existingTools.isNullOrEmpty() || toolChoiceIsNone

        val existingTier = fields["service_tier"]?.asStringOrNull()?.lowercase(Locale.ROOT)
        val wantsPriority = usePriorityTier || existingTier == "fast" || existingTier == "priority"
        fields.remove("service_tier")

        for (key in FORBIDDEN_RESPONSES_KEYS) {
            fields.remove(key)
        }

        fields["store"] = JsonValue.Bool(false)
        fields["stream"] = JsonValue.Bool(true)
        fields["parallel_tool_calls"] = JsonValue.Bool(enableParallelToolCalls)

        when (val existingInput = fields["input"]) {
            is JsonValue.Str -> fields["input"] = JsonValue.Arr(
                listOf(
                    StrictJson.objOf(
                        "role" to JsonValue.Str("user"),
                        "content" to existingInput,
                    ),
                ),
            )
            is JsonValue.Obj -> fields["input"] = JsonValue.Arr(listOf(existingInput))
            null -> fields["input"] = JsonValue.Arr(emptyList())
            else -> Unit
        }

        if (useRespondJson) {
            fields["tools"] = JsonValue.Arr(
                listOf(
                    StrictJson.objOf(
                        "type" to JsonValue.Str("namespace"),
                        "name" to JsonValue.Str(PC_NAMESPACE),
                        "description" to JsonValue.Str("Everything you can do on the user's phone."),
                        "tools" to JsonValue.Arr(listOf(RESPOND_JSON_TOOL)),
                    ),
                ),
            )
        } else if (!existingTools.isNullOrEmpty()) {
            val alreadyWrapped = existingTools.size == 1 &&
                existingTools[0]["type"]?.asStringOrNull() == "namespace" &&
                existingTools[0]["name"]?.asStringOrNull() == PC_NAMESPACE &&
                existingTools[0]["tools"] != null
            if (!alreadyWrapped) {
                fields["tools"] = JsonValue.Arr(
                    listOf(
                        StrictJson.objOf(
                            "type" to JsonValue.Str("namespace"),
                            "name" to JsonValue.Str(PC_NAMESPACE),
                            "description" to JsonValue.Str("Everything you can do on the user's phone."),
                            "tools" to JsonValue.Arr(existingTools),
                        ),
                    ),
                )
            }
        }
        fields["tool_choice"] = JsonValue.Str("required")

        if (wantsPriority && !usePlainTier) {
            fields["service_tier"] = JsonValue.Str("priority")
        }
        if (usePlainReasoning) {
            fields.remove("reasoning")
            fields.remove("reasoning_effort")
        }
    }

    suspend fun handleHttpRefusal(
        statusCode: Int,
        responseBytes: ByteArray,
        usedBearer: String,
        alreadyRenewed: Boolean,
        sentServiceTier: Boolean,
        sentReasoning: Boolean,
    ): Pair<RefusalResolution, Boolean> {
        val trouble = parseTrouble(responseBytes)
        terminalMessage(trouble.code)?.let {
            halt(it)
            throw SiwcException(it)
        }
        if (statusCode == 400) {
            if (trouble.param.contains("service_tier", ignoreCase = true) && sentServiceTier) {
                synchronized(stateLock) { plainTier = true }
                return RefusalResolution.RETRY to alreadyRenewed
            }
            if (trouble.param.contains("reasoning", ignoreCase = true) && sentReasoning) {
                synchronized(stateLock) { plainReasoning = true }
                return RefusalResolution.RETRY to alreadyRenewed
            }
        }
        if (statusCode == 401) {
            if (alreadyRenewed) {
                val label = trouble.code.ifEmpty { "401" }
                val why = "ChatGPT 登录被拒绝（$label），请重新登录。"
                halt(why)
                throw SiwcException(why)
            }
            renewSingleFlight(usedBearer.removePrefix("Bearer "), LAST_SECONDS)
            return RefusalResolution.RETRY to true
        }
        return RefusalResolution.NOT_HANDLED to alreadyRenewed
    }

    fun recordStreamError(code: String, param: String) {
        if (param.contains("service_tier", ignoreCase = true)) {
            synchronized(stateLock) { plainTier = true }
        }
        if (param.contains("reasoning", ignoreCase = true)) {
            synchronized(stateLock) { plainReasoning = true }
        }
        terminalMessage(code)?.let {
            halt(it)
            throw SiwcException(it)
        }
        if (isSignedOutCode(code)) {
            val why = "ChatGPT 登录已失效（$code），请重新登录。"
            halt(why)
            throw SiwcException(why)
        }
    }

    private suspend fun renewSingleFlight(badToken: String, enoughSeconds: Long) {
        renewMutex.withLock {
            synchronized(stateLock) { stoppedReason }?.let { throw SiwcException(it) }
            if (hasSufficientToken(badToken, enoughSeconds)) return
            fileLock.withLock {
                synchronized(stateLock) { stoppedReason }?.let { throw SiwcException(it) }
                val diskSession = loadSessionFromDisk() ?: run {
                    synchronized(stateLock) {
                        saved = SavedSession()
                        hasLoadedDisk = true
                    }
                    throw SiwcException("ChatGPT 登录信息不存在，请重新登录。")
                }
                val diskGood = diskSession.access.isNotEmpty() &&
                    diskSession.remainingSeconds(clockSeconds()) >= enoughSeconds &&
                    (badToken.isEmpty() || diskSession.access != badToken)
                if (diskGood) {
                    synchronized(stateLock) {
                        saved = diskSession
                        hasLoadedDisk = true
                    }
                    return@withLock
                }
                if (!diskSession.isSignedIn) {
                    synchronized(stateLock) {
                        saved = diskSession
                        hasLoadedDisk = true
                    }
                    throw SiwcException("已退出 ChatGPT 登录，请重新登录。")
                }
                if (diskSession.client.isEmpty()) {
                    throw SiwcException("ChatGPT 客户端注册信息缺失，请重新登录。")
                }
                val tokenEndpoint = resolveAuthEndpoint(TOKEN_URL, overrideTokenEndpointForTesting)
                val (status, bytes) = postForm(
                    tokenEndpoint,
                    listOf(
                        "grant_type" to "refresh_token",
                        "client_id" to diskSession.client,
                        "refresh_token" to diskSession.refresh,
                        "resource" to RESOURCE,
                    ),
                )
                if (status !in 200..299) {
                    val trouble = parseTrouble(bytes)
                    if (isSignedOutCode(trouble.code)) {
                        val signedOut = diskSession.signedOut()
                        saveSessionAtomically(signedOut)
                        val why = "ChatGPT 登录已失效（${trouble.code}），请重新登录。"
                        synchronized(stateLock) {
                            saved = signedOut
                            hasLoadedDisk = true
                            if (stoppedReason == null) stoppedReason = why
                        }
                        throw SiwcException(why)
                    }
                    terminalMessage(trouble.code)?.let {
                        halt(it)
                        throw SiwcException(it)
                    }
                    val suffix = if (trouble.code.isEmpty()) "" else " ${trouble.code}"
                    throw SiwcException("ChatGPT 凭据续期失败（HTTP $status$suffix）。")
                }
                val json = parseJsonObject(bytes)
                    ?: throw SiwcException("登录服务返回的数据无法解析。")
                val updated = diskSession.withTokenResponse(json, now = clockSeconds())
                // Persist BEFORE updating memory: rotating refresh tokens are single-use.
                saveSessionAtomically(updated)
                synchronized(stateLock) {
                    saved = updated
                    hasLoadedDisk = true
                    lastQuietAttemptNanos = System.nanoTime()
                }
            }
        }
    }

    private fun hasSufficientToken(badToken: String, minRemaining: Long): Boolean = synchronized(stateLock) {
        if (stoppedReason != null) return@synchronized false
        if (!saved.isSignedIn || saved.access.isEmpty()) return@synchronized false
        if (badToken.isNotEmpty() && saved.access == badToken) return@synchronized false
        saved.remainingSeconds(clockSeconds()) >= minRemaining
    }

    private fun ensureLoadedFromDiskIfNeeded() {
        val needs = synchronized(stateLock) { !hasLoadedDisk }
        if (!needs) return
        val loaded = runCatching { loadSessionFromDisk() }.getOrNull()
        synchronized(stateLock) {
            if (!hasLoadedDisk) {
                saved = loaded ?: SavedSession()
                hasLoadedDisk = true
            }
        }
    }

    private fun buildStatusLocked(): Status = Status(
        signedIn = saved.isSignedIn,
        hasDirectScope = saved.isSignedIn && saved.hasDirectScope,
        email = if (saved.isSignedIn) saved.email else "",
        stoppedReason = stoppedReason,
        isAuthenticating = activeLoginServer != null,
    )

    private fun halt(reason: String) {
        synchronized(stateLock) {
            if (stoppedReason == null) stoppedReason = reason
        }
    }

    private fun resolveAuthEndpoint(defaultUrl: String, testOverride: String?): String {
        if (testOverride != null) {
            if (!isLoopbackTestUrl(testOverride)) throw SiwcException("测试认证地址仅允许使用 127.0.0.1 本地回环。")
            return testOverride
        }
        if (!isAllowedAuthUrl(defaultUrl)) throw SiwcException("认证服务地址不受信任。")
        return defaultUrl
    }

    private fun resolveInferenceEndpoint(defaultUrl: String, testOverride: String?): String {
        if (testOverride != null) {
            if (!isLoopbackTestUrl(testOverride)) throw SiwcException("测试推理地址仅允许使用 127.0.0.1 本地回环。")
            return testOverride
        }
        if (!isAllowedInferenceUrl(defaultUrl)) throw SiwcException("推理服务地址不受信任。")
        return defaultUrl
    }

    private suspend fun postForm(url: String, form: List<Pair<String, String>>): Pair<Int, ByteArray> =
        withContext(Dispatchers.IO) {
            val body = formEncode(form).toRequestBody(FORM_MEDIA_TYPE)
            val req = Request.Builder()
                .url(url)
                .header("Content-Type", "application/x-www-form-urlencoded")
                .header("Accept", "application/json")
                .post(body)
                .build()
            try {
                http.newCall(req).execute().use { resp ->
                    val bytes = readBounded(resp.body?.byteStream(), MAX_HTTP_BODY_BYTES)
                    resp.code to bytes
                }
            } catch (ce: CancellationException) {
                throw ce
            } catch (_: Exception) {
                throw SiwcException("无法连接 ChatGPT 登录服务。")
            }
        }

    private suspend fun getData(url: String, bearer: String?): Pair<Int, ByteArray> =
        withContext(Dispatchers.IO) {
            val builder = Request.Builder()
                .url(url)
                .header("Accept", "application/json")
                .get()
            if (bearer != null) builder.header("Authorization", bearer)
            try {
                http.newCall(builder.build()).execute().use { resp ->
                    val bytes = readBounded(resp.body?.byteStream(), MAX_HTTP_BODY_BYTES)
                    resp.code to bytes
                }
            } catch (ce: CancellationException) {
                throw ce
            } catch (_: Exception) {
                throw SiwcException("无法连接 ChatGPT 服务。")
            }
        }

    private fun loadSessionFromDiskOrEmpty(): SavedSession = loadSessionFromDisk() ?: SavedSession()

    private fun loadSessionFromDisk(): SavedSession? {
        if (isSymlink(directory)) throw SiwcException("拒绝读取符号链接配置目录。")
        if (!sessionFile.exists()) return null
        if (isSymlink(sessionFile)) throw SiwcException("拒绝读取符号链接登录凭据文件。")
        val sessionPath = sessionFile.toPath()
        if (!Files.isRegularFile(sessionPath, LinkOption.NOFOLLOW_LINKS)) {
            throw SiwcException("拒绝读取非常规登录凭据文件。")
        }
        val size = try {
            Files.size(sessionPath)
        } catch (_: Exception) {
            throw SiwcException("无法读取 ChatGPT 登录凭据文件。")
        }
        if (size > MAX_SESSION_FILE_BYTES) {
            throw SiwcException("ChatGPT 登录凭据文件过大。")
        }
        val raw = try {
            val bytes = readBounded(Files.newInputStream(sessionPath), MAX_SESSION_FILE_BYTES.toInt())
            String(bytes, StandardCharsets.UTF_8)
        } catch (e: SiwcException) {
            throw e
        } catch (_: Exception) {
            throw SiwcException("无法读取 ChatGPT 登录凭据文件。")
        }
        if (raw.isBlank()) return null
        val blob = EncryptedBlob.decodeBase64(raw.trim())
        val plain = cipher.decrypt(blob, SESSION_AAD)
        return try {
            val obj = parseJsonObject(plain) ?: throw SiwcException("ChatGPT 登录凭据文件已损坏。")
            SavedSession(
                host = obj["host"]?.asStringOrNull().orEmpty(),
                client = obj["client"]?.asStringOrNull().orEmpty(),
                subject = obj["subject"]?.asStringOrNull().orEmpty(),
                email = obj["email"]?.asStringOrNull().orEmpty(),
                scopes = obj["scopes"]?.asArrOrNull()?.items?.mapNotNull { it.asStringOrNull() }.orEmpty(),
                access = obj["access"]?.asStringOrNull().orEmpty(),
                refresh = obj["refresh"]?.asStringOrNull().orEmpty(),
                until = jsonLong(obj["until"]) ?: 0L,
                renewFrom = jsonLong(obj["renewFrom"]) ?: 0L,
            )
        } finally {
            plain.fill(0)
        }
    }

    private fun saveSessionAtomically(session: SavedSession) {
        if (isSymlink(directory)) throw SiwcException("拒绝写入符号链接配置目录。")
        if (!directory.exists()) {
            try {
                Files.createDirectories(directory.toPath(), PosixFilePermissions.asFileAttribute(OWNER_DIR_PERMS))
            } catch (_: UnsupportedOperationException) {
                if (!directory.mkdirs() && !directory.exists()) {
                    throw SiwcException("无法创建本地配置目录。")
                }
            }
        }
        setPosixPermissionsSafe(directory.toPath(), OWNER_DIR_PERMS)
        if (isSymlink(sessionFile)) throw SiwcException("拒绝写入符号链接登录凭据文件。")

        val obj = StrictJson.objOf(
            "host" to JsonValue.Str(session.host),
            "client" to JsonValue.Str(session.client),
            "subject" to JsonValue.Str(session.subject),
            "email" to JsonValue.Str(session.email),
            "scopes" to JsonValue.Arr(session.scopes.map { JsonValue.Str(it) }),
            "access" to JsonValue.Str(session.access),
            "refresh" to JsonValue.Str(session.refresh),
            "until" to JsonValue.NumInt(session.until),
            "renewFrom" to JsonValue.NumInt(session.renewFrom),
        )
        val plain = StrictJson.stringify(obj, sortObjectKeys = true).toByteArray(StandardCharsets.UTF_8)
        val encoded = try {
            cipher.encrypt(plain, SESSION_AAD).encodeBase64().toByteArray(StandardCharsets.UTF_8)
        } finally {
            plain.fill(0)
        }

        val tmp = File(directory, ".${SESSION_FILE_NAME}.${UUID.randomUUID()}.tmp")
        try {
            try {
                Files.createFile(tmp.toPath(), PosixFilePermissions.asFileAttribute(OWNER_FILE_PERMS))
            } catch (_: UnsupportedOperationException) {
                Files.createFile(tmp.toPath())
                setPosixPermissionsSafe(tmp.toPath(), OWNER_FILE_PERMS)
            }
            FileOutputStream(tmp).use { out ->
                out.write(encoded)
                out.fd.sync()
            }
            setPosixPermissionsSafe(tmp.toPath(), OWNER_FILE_PERMS)
            try {
                Files.move(
                    tmp.toPath(),
                    sessionFile.toPath(),
                    StandardCopyOption.REPLACE_EXISTING,
                    StandardCopyOption.ATOMIC_MOVE,
                )
            } catch (_: AtomicMoveNotSupportedException) {
                Files.move(tmp.toPath(), sessionFile.toPath(), StandardCopyOption.REPLACE_EXISTING)
            }
            setPosixPermissionsSafe(sessionFile.toPath(), OWNER_FILE_PERMS)
        } catch (e: SiwcException) {
            tmp.delete()
            throw e
        } catch (_: Exception) {
            tmp.delete()
            throw SiwcException("无法保存 ChatGPT 登录凭据。")
        }
    }

    private fun isSymlink(file: File): Boolean =
        runCatching { Files.isSymbolicLink(file.toPath()) }.getOrDefault(false)

    private fun setPosixPermissionsSafe(path: Path, perms: Set<PosixFilePermission>) {
        runCatching {
            if (!Files.isSymbolicLink(path) && Files.exists(path, LinkOption.NOFOLLOW_LINKS)) {
                Files.setPosixFilePermissions(path, perms)
            }
        }
    }

    private data class Quad<A, B, C, D>(val stopped: A, val signedIn: B, val hasDirect: C, val timing: D)

    override fun toString(): String = "ChatGptSubscriptionManager($currentStatus)"

    private class LoopbackCallbackServer(
        private val expectedState: String,
        private val existingClientId: String,
    ) : Closeable {
        private val serverSocket = ServerSocket().apply {
            // Explicitly disallow SO_REUSEADDR to prevent local port hijacking.
            reuseAddress = false
            bind(InetSocketAddress(InetAddress.getByName("127.0.0.1"), 0), 16)
        }
        val port: Int = serverSocket.localPort
        private val result = CompletableDeferred<Pair<String, String>>()
        private val closed = AtomicBoolean(false)
        private val started = AtomicBoolean(false)
        private val workers = Executors.newCachedThreadPool { r ->
            Thread(r, "aircue-siwc-cb").apply { isDaemon = true }
        }
        private val slots = Semaphore(MAX_CONCURRENT_CONNECTIONS)
        private val acceptThread = AtomicReference<Thread?>(null)

        fun start() {
            if (!started.compareAndSet(false, true)) return
            val t = Thread({ runAcceptLoop() }, "aircue-siwc-accept").apply { isDaemon = true }
            acceptThread.set(t)
            t.start()
        }

        suspend fun awaitCallback(): Pair<String, String> = result.await()

        fun cancel() {
            if (!result.isCompleted) {
                result.completeExceptionally(SiwcException("已取消 ChatGPT 登录。"))
            }
            close()
        }

        override fun close() {
            if (!closed.compareAndSet(false, true)) return
            runCatching { serverSocket.close() }
            workers.shutdownNow()
        }

        private fun runAcceptLoop() {
            try {
                while (!closed.get() && !result.isCompleted) {
                    val client = try {
                        serverSocket.accept()
                    } catch (_: Exception) {
                        break
                    }
                    if (!slots.tryAcquire()) {
                        runCatching { client.close() }
                        continue
                    }
                    workers.execute {
                        try {
                            handleClient(client)
                        } finally {
                            slots.release()
                            runCatching { client.close() }
                        }
                    }
                }
            } finally {
                if (!result.isCompleted) {
                    result.completeExceptionally(SiwcException("本地登录回调服务已中断。"))
                }
                close()
            }
        }

        private fun handleClient(socket: Socket) {
            val deadlineNanos = System.nanoTime() + CLIENT_READ_TIMEOUT_MS * 1_000_000L
            val headBytes = try {
                readHttpHead(socket, deadlineNanos)
            } catch (_: SocketTimeoutException) {
                return
            } catch (_: IOException) {
                return
            }
            if (headBytes.isEmpty()) return
            val parsed = parseCallbackHttpRequest(
                rawHead = String(headBytes, StandardCharsets.UTF_8),
                port = port,
                expectedState = expectedState,
                existingClientId = existingClientId,
            )
            val (statusLine, msg) = when (parsed) {
                is CallbackParseResult.Ignored -> "404 Not Found" to parsed.reason
                is CallbackParseResult.Failed -> "200 OK" to parsed.reason
                is CallbackParseResult.Code -> "200 OK" to "登录成功，可以关闭此页面并返回 AirCue。"
            }
            val remainingMs = ((deadlineNanos - System.nanoTime()) / 1_000_000L).toInt()
            if (!closed.get() && remainingMs > 0) {
                runCatching {
                    val resp = buildHtmlResponse(statusLine, msg)
                    if (resp.size <= MAX_RESPONSE_BYTES) {
                        socket.soTimeout = remainingMs.coerceIn(1, CLIENT_READ_TIMEOUT_MS)
                        socket.getOutputStream().apply {
                            write(resp)
                            flush()
                        }
                    }
                }
            }
            when (parsed) {
                is CallbackParseResult.Ignored -> Unit
                is CallbackParseResult.Failed -> {
                    if (!result.isCompleted) result.completeExceptionally(SiwcException(parsed.reason))
                    close()
                }
                is CallbackParseResult.Code -> {
                    if (!result.isCompleted) result.complete(parsed.code to parsed.clientId)
                    close()
                }
            }
        }

        private fun readHttpHead(socket: Socket, deadlineNanos: Long): ByteArray {
            val input = socket.getInputStream()
            val out = ByteArrayOutputStream(2048)
            val buf = ByteArray(2048)
            while (out.size() < MAX_HEAD_BYTES) {
                val remainingMs = ((deadlineNanos - System.nanoTime()) / 1_000_000L).toInt()
                if (remainingMs <= 0) throw SocketTimeoutException("Callback read deadline exceeded")
                socket.soTimeout = remainingMs
                val toRead = minOf(buf.size, MAX_HEAD_BYTES - out.size())
                val n = input.read(buf, 0, toRead)
                if (n <= 0) break
                out.write(buf, 0, n)
                val data = out.toByteArray()
                if (containsHeaderEnd(data)) return data
            }
            return out.toByteArray()
        }

        private fun containsHeaderEnd(bytes: ByteArray): Boolean {
            for (i in 0..bytes.size - 4) {
                if (bytes[i] == 13.toByte() && bytes[i + 1] == 10.toByte() &&
                    bytes[i + 2] == 13.toByte() && bytes[i + 3] == 10.toByte()
                ) return true
            }
            return false
        }

        private fun buildHtmlResponse(statusLine: String, message: String): ByteArray {
            val script = "history.replaceState(null,'','/')"
            val scriptHash = Base64.getEncoder().encodeToString(
                MessageDigest.getInstance("SHA-256").digest(script.toByteArray(StandardCharsets.UTF_8)),
            )
            val safeMsg = htmlEscape(message)
            val page = "<!doctype html><meta charset=utf-8><meta name=viewport content='width=device-width,initial-scale=1'>" +
                "<title>$APP_NAME_HINT</title>" +
                "<body style='font:18px system-ui;margin:18vh auto;padding:0 24px;max-width:32rem'>$safeMsg" +
                "<script>$script</script>"
            val pageBytes = page.toByteArray(StandardCharsets.UTF_8)
            val header = "HTTP/1.1 $statusLine\r\n" +
                "Content-Type: text/html; charset=utf-8\r\n" +
                "Content-Length: ${pageBytes.size}\r\n" +
                "Cache-Control: no-store\r\n" +
                "Referrer-Policy: no-referrer\r\n" +
                "Content-Security-Policy: default-src 'none'; style-src 'unsafe-inline'; script-src 'sha256-$scriptHash'\r\n" +
                "Connection: close\r\n\r\n"
            val headerBytes = header.toByteArray(StandardCharsets.UTF_8)
            return headerBytes + pageBytes
        }

        private fun htmlEscape(text: String): String = buildString(text.length) {
            for (ch in text) {
                when (ch) {
                    '&' -> append("&amp;")
                    '<' -> append("&lt;")
                    '>' -> append("&gt;")
                    '"' -> append("&quot;")
                    '\'' -> append("&#39;")
                    else -> append(ch)
                }
            }
        }

        companion object {
            private const val MAX_CONCURRENT_CONNECTIONS = 16
            private const val MAX_HEAD_BYTES = 16_384
            private const val MAX_RESPONSE_BYTES = 4_096
            private const val CLIENT_READ_TIMEOUT_MS = 10_000
        }
    }

    companion object {
        const val ISSUER = "https://auth.openai.com"
        const val AUTHORIZE_URL = "https://auth.openai.com/api/accounts/authorize"
        const val TOKEN_URL = "https://auth.openai.com/api/accounts/oauth/token"
        const val REVOKE_URL = "https://auth.openai.com/api/accounts/oauth/revoke"
        const val JWKS_URL = "https://auth.openai.com/.well-known/jwks.json"
        const val RESOURCE = "https://api.openai.com/v1"
        const val RESPONSES_URL = "https://api.openai.com/v1/responses"
        const val MODELS_URL = "https://api.openai.com/v1/models"
        const val USAGE_URL = "https://chatgpt.com/settings/usage"
        const val DIRECT_SCOPE = "chatgpt.tokens.use.direct"
        const val SCOPES = "openid profile email offline_access resource.invoke chatgpt.tokens.use.direct"
        const val NEWCOMER_CLIENT_ID = "dynamic_agent_client"
        const val APP_NAME_HINT = "AirCue"
        const val CALLBACK_PATH = "/auth/callback"
        const val PC_NAMESPACE = "pc"
        const val RESPOND_JSON_TOOL_NAME = "respond_json"
        const val SOON_SECONDS = 600L
        const val LAST_SECONDS = 30L
        const val LOGIN_TIMEOUT_SECONDS = 900L
        const val SESSION_FILE_NAME = "chatgpt_siwc.enc.json"

        private val SESSION_AAD = "aircue:siwc:v1:session".toByteArray(StandardCharsets.UTF_8)
        private val FORM_MEDIA_TYPE = "application/x-www-form-urlencoded".toMediaType()
        private const val MAX_HTTP_BODY_BYTES = 2 * 1024 * 1024
        private const val MAX_SESSION_FILE_BYTES = 1_048_576L
        private const val QUIET_RETRY_COOLDOWN_NANOS = 30_000_000_000L
        private val JWT_REGEX = Regex("eyJ[A-Za-z0-9_-]{10,}\\.[A-Za-z0-9_-]{10,}(?:\\.[A-Za-z0-9_-]*)?")
        private val SECURE_RANDOM = SecureRandom()

        private val OWNER_DIR_PERMS = EnumSet.of(
            PosixFilePermission.OWNER_READ,
            PosixFilePermission.OWNER_WRITE,
            PosixFilePermission.OWNER_EXECUTE,
        )
        private val OWNER_FILE_PERMS = EnumSet.of(
            PosixFilePermission.OWNER_READ,
            PosixFilePermission.OWNER_WRITE,
        )

        val FORBIDDEN_RESPONSES_KEYS: List<String> = listOf(
            "background",
            "conversation",
            "max_output_tokens",
            "max_tokens",
            "max_tool_calls",
            "metadata",
            "previous_response_id",
            "prompt_cache_retention",
            "temperature",
            "top_p",
            "truncation",
            "user",
            "response_format",
            "thinking",
            "text",
            "stream_options",
            "logprobs",
            "top_logprobs",
            "include",
        )

        val RESPOND_JSON_TOOL: JsonValue.Obj = StrictJson.objOf(
            "type" to JsonValue.Str("function"),
            "name" to JsonValue.Str(RESPOND_JSON_TOOL_NAME),
            "description" to JsonValue.Str("Return the structured JSON response object as a JSON-encoded string."),
            "parameters" to StrictJson.objOf(
                "type" to JsonValue.Str("object"),
                "properties" to StrictJson.objOf(
                    "json" to StrictJson.objOf(
                        "type" to JsonValue.Str("string"),
                        "description" to JsonValue.Str("Valid JSON object string matching the requested output schema."),
                    ),
                ),
                "required" to JsonValue.Arr(listOf(JsonValue.Str("json"))),
                "additionalProperties" to JsonValue.Bool(false),
            ),
        )

        fun isAllowedInferenceUrl(raw: String): Boolean = isStrictlyAllowedHttps(raw, "api.openai.com")
        fun isAllowedAuthUrl(raw: String): Boolean = isStrictlyAllowedHttps(raw, "auth.openai.com")

        private fun isStrictlyAllowedHttps(raw: String, expectedHost: String): Boolean {
            val uri = runCatching { URI(raw.trim()) }.getOrNull() ?: return false
            val host = uri.host?.lowercase(Locale.ROOT) ?: return false
            return uri.scheme?.lowercase(Locale.ROOT) == "https" &&
                host == expectedHost &&
                !host.endsWith(".") &&
                (uri.port == -1 || uri.port == 443) &&
                uri.rawUserInfo == null &&
                uri.rawAuthority?.contains('@') != true &&
                uri.rawFragment == null
        }

        private fun isLoopbackTestUrl(raw: String): Boolean {
            val uri = runCatching { URI(raw.trim()) }.getOrNull() ?: return false
            val scheme = uri.scheme?.lowercase(Locale.ROOT) ?: return false
            return (scheme == "http" || scheme == "https") &&
                uri.host == "127.0.0.1" &&
                uri.rawUserInfo == null &&
                uri.rawAuthority?.contains('@') != true &&
                uri.rawFragment == null
        }

        fun buildAuthorizeUrl(
            session: SavedSession,
            attempt: LoginAttempt,
            redirectUri: String,
        ): String {
            val digest = MessageDigest.getInstance("SHA-256")
                .digest(attempt.codeVerifier.toByteArray(StandardCharsets.UTF_8))
            val challenge = base64UrlEncode(digest)
            val isNew = session.client.isEmpty()
            val params = mutableListOf(
                "client_id" to (if (isNew) NEWCOMER_CLIENT_ID else session.client),
                "response_type" to "code",
                "redirect_uri" to redirectUri,
                "scope" to SCOPES,
                "resource" to RESOURCE,
                "state" to attempt.state,
                "nonce" to attempt.nonce,
                "code_challenge_method" to "S256",
                "code_challenge" to challenge,
                "ext_agent_host_id" to session.host,
            )
            if (isNew) {
                params.add("agent_name_hint" to APP_NAME_HINT)
            } else if (!session.hasDirectScope) {
                params.add("prompt" to "consent")
            }
            val url = "$AUTHORIZE_URL?${formEncode(params)}"
            if (!isAllowedAuthUrl(url)) throw SiwcException("无法构建 ChatGPT 登录链接。")
            return url
        }

        fun parseCallbackHttpRequest(
            rawHead: String,
            port: Int,
            expectedState: String,
            existingClientId: String,
        ): CallbackParseResult {
            val expectedHost = "127.0.0.1:$port"
            val headOnly = rawHead.substringBefore("\r\n\r\n").substringBefore("\n\n")
            val lines = headOnly.split('\n').map { it.removeSuffix("\r") }
            val requestLine = lines.firstOrNull()?.takeIf { it.isNotEmpty() }
                ?: return CallbackParseResult.Ignored("此地址只接收登录结果")
            val reqParts = requestLine.split(' ')
            if (reqParts.size != 3 || !reqParts[2].startsWith("HTTP/1.")) {
                return CallbackParseResult.Ignored("无效的请求")
            }
            val method = reqParts[0]
            val target = reqParts[1]
            val hostValues = mutableListOf<String>()
            for (line in lines.drop(1)) {
                if (line.isEmpty()) break
                val colon = line.indexOf(':')
                if (colon <= 0) continue
                if (line.substring(0, colon).trim().equals("host", ignoreCase = true)) {
                    hostValues.add(line.substring(colon + 1).trim())
                }
            }
            if (method != "GET" ||
                hostValues.size != 1 ||
                hostValues[0] != expectedHost ||
                !target.startsWith("/") ||
                target.startsWith("//") ||
                target.any { it.code < 0x20 || it.code == 0x7F }
            ) {
                return CallbackParseResult.Ignored("此地址只接收登录结果")
            }
            val uri = runCatching { URI("http://$expectedHost$target") }.getOrNull()
                ?: return CallbackParseResult.Ignored("此地址只接收登录结果")
            if (uri.host != "127.0.0.1" || uri.port != port || uri.rawPath != CALLBACK_PATH) {
                return CallbackParseResult.Ignored("此地址只接收登录结果")
            }
            val queryItems = parseQueryPairs(uri.rawQuery.orEmpty())
            fun allValues(key: String): List<String> = queryItems.filter { it.first == key }.map { it.second }

            val states = allValues("state")
            if (states.size != 1 || !constantTimeEquals(states[0], expectedState)) {
                return CallbackParseResult.Ignored("不是本次登录的结果")
            }
            val issValues = allValues("iss")
            if (issValues.isNotEmpty() && (issValues.size != 1 || issValues[0] != ISSUER)) {
                return CallbackParseResult.Failed("登录结果的来源不符")
            }
            val errorValues = allValues("error")
            if (errorValues.isNotEmpty() && errorValues.last().isNotEmpty()) {
                val clean = errorValues.last().filter { it.isLetterOrDigit() || it == '_' }.take(60)
                return CallbackParseResult.Failed(if (clean == "access_denied") "授权被拒绝" else "登录失败：$clean")
            }
            val codes = allValues("code")
            val clients = allValues("client_id")
            if (codes.size != 1 || clients.size > 1) {
                return CallbackParseResult.Failed("登录结果不完整")
            }
            val code = codes[0]
            val givenClient = clients.firstOrNull().orEmpty()
            val resolvedClient = givenClient.ifEmpty { existingClientId }
            val validClientChars = resolvedClient.isNotEmpty() &&
                resolvedClient.toByteArray(StandardCharsets.UTF_8).size <= 200 &&
                resolvedClient.all { it.isLetterOrDigit() || it == '_' || it == '-' }
            if (code.isEmpty() ||
                code.any { it.isWhitespace() } ||
                !validClientChars ||
                resolvedClient == NEWCOMER_CLIENT_ID ||
                (existingClientId.isNotEmpty() && existingClientId != resolvedClient)
            ) {
                return CallbackParseResult.Failed("登录结果不完整")
            }
            return CallbackParseResult.Code(code = code, clientId = resolvedClient)
        }

        fun verifyIdToken(
            token: String,
            jwksBytes: ByteArray,
            clientId: String,
            expectedNonce: String,
            now: Long,
        ): VerifiedIdToken {
            val jwks = parseJsonObject(jwksBytes)
                ?: throw SiwcException("登录服务公钥格式未知。")
            val parts = token.split('.')
            if (parts.size != 3 || parts.any { it.isEmpty() }) {
                throw SiwcException("登录令牌格式错误。")
            }
            val headBytes = base64UrlDecode(parts[0]) ?: throw SiwcException("登录令牌解码失败。")
            val bodyBytes = base64UrlDecode(parts[1]) ?: throw SiwcException("登录令牌解码失败。")
            val sigBytes = base64UrlDecode(parts[2]) ?: throw SiwcException("登录令牌解码失败。")
            val header = parseJsonObject(headBytes) ?: throw SiwcException("登录令牌解码失败。")
            val claims = parseJsonObject(bodyBytes) ?: throw SiwcException("登录令牌解码失败。")

            if (header["alg"]?.asStringOrNull() != "RS256") {
                throw SiwcException("登录令牌签名算法不符。")
            }
            val headerKid = header["kid"]?.asStringOrNull()?.takeIf { it.isNotEmpty() }
                ?: throw SiwcException("登录令牌缺少公钥标识。")
            val keys = jwks["keys"]?.asArrOrNull()?.items?.mapNotNull { it.asObjOrNull() }
                ?: throw SiwcException("没有对应的登录验证公钥。")
            val matching = keys.firstOrNull { key ->
                val kidOk = key["kid"]?.asStringOrNull() == headerKid
                val ktyOk = key["kty"]?.asStringOrNull() == "RSA"
                val keyAlg = key["alg"]?.asStringOrNull()
                val algOk = keyAlg.isNullOrEmpty() || keyAlg == "RS256"
                val keyUse = key["use"]?.asStringOrNull()
                val useOk = keyUse.isNullOrEmpty() || keyUse == "sig"
                kidOk && ktyOk && algOk && useOk
            } ?: throw SiwcException("没有对应的登录验证公钥。")

            val nRaw = matching["n"]?.asStringOrNull()?.let(::base64UrlDecode)
                ?: throw SiwcException("登录公钥参数损坏。")
            val eRaw = matching["e"]?.asStringOrNull()?.let(::base64UrlDecode)
                ?: throw SiwcException("登录公钥参数损坏。")
            val nStripped = nRaw.dropWhile { it == 0.toByte() }.toByteArray()
            val eStripped = eRaw.dropWhile { it == 0.toByte() }.toByteArray()
            val lastE = eStripped.lastOrNull()?.toInt()?.and(0xFF) ?: 0
            if (nStripped.size < 256 || eStripped.isEmpty() || eStripped.size > 8 ||
                (lastE and 1) == 0 || (eStripped.size == 1 && lastE == 1)
            ) {
                throw SiwcException("登录公钥不符合安全要求。")
            }
            val publicKey = try {
                val spec = RSAPublicKeySpec(BigInteger(1, nStripped), BigInteger(1, eStripped))
                KeyFactory.getInstance("RSA").generatePublic(spec)
            } catch (_: Exception) {
                throw SiwcException("无法载入登录验证公钥。")
            }
            val verified = try {
                Signature.getInstance("SHA256withRSA").run {
                    initVerify(publicKey)
                    update("${parts[0]}.${parts[1]}".toByteArray(StandardCharsets.UTF_8))
                    verify(sigBytes)
                }
            } catch (_: Exception) {
                false
            }
            if (!verified) throw SiwcException("登录结果签名无效。")

            val iss = claims["iss"]?.asStringOrNull()
            if (iss != ISSUER) throw SiwcException("登录令牌签发者不符。")
            if (clientId.isEmpty()) throw SiwcException("客户端标识为空。")

            val azpRaw = claims["azp"]
            val azp: String? = when (azpRaw) {
                null, JsonValue.Null -> null
                is JsonValue.Str -> azpRaw.value
                else -> throw SiwcException("登录令牌受众不符。")
            }
            if (azp != null && azp != clientId) throw SiwcException("登录令牌受众不符。")

            val audMatches = when (val aud = claims["aud"]) {
                is JsonValue.Str -> aud.value == clientId
                is JsonValue.Arr -> {
                    if (aud.items.isEmpty() || !aud.items.all { it is JsonValue.Str }) {
                        throw SiwcException("登录令牌受众不符。")
                    }
                    val items = aud.items.map { (it as JsonValue.Str).value }
                    items.contains(clientId) && (items.size == 1 || azp == clientId)
                }
                else -> false
            }
            if (!audMatches) throw SiwcException("登录令牌受众不符。")

            val nonce = claims["nonce"]?.asStringOrNull().orEmpty()
            if (expectedNonce.isEmpty() || !constantTimeEquals(nonce, expectedNonce)) {
                throw SiwcException("不是本次登录的结果。")
            }
            val minExp = if (now < Long.MIN_VALUE + 5L) Long.MIN_VALUE else now - 5L
            val maxIat = if (now > Long.MAX_VALUE - 300L) Long.MAX_VALUE else now + 300L
            val exp = jsonLong(claims["exp"])
            val iat = jsonLong(claims["iat"])
            if (exp == null || iat == null || exp < minExp || iat > maxIat) {
                throw SiwcException("登录结果已过期或时间无效。")
            }
            val subject = claims["sub"]?.asStringOrNull().orEmpty()
            if (subject.isEmpty()) throw SiwcException("登录结果缺少账号标识。")
            return VerifiedIdToken(
                subject = subject,
                email = claims["email"]?.asStringOrNull().orEmpty(),
                issuer = iss,
                expiresAt = exp,
                issuedAt = iat,
            )
        }

        fun parseTrouble(bytes: ByteArray): SiwcTrouble {
            val root = parseJsonObject(bytes) ?: return SiwcTrouble("", "", "")
            val container = root["response"]?.asObjOrNull()?.get("error")?.asObjOrNull()
                ?: root["error"]?.asObjOrNull()
                ?: root
            fun first(vararg keys: String): String {
                for (k in keys) {
                    val v = container[k]?.asStringOrNull()
                    if (!v.isNullOrEmpty()) return v
                }
                return ""
            }
            return SiwcTrouble(
                code = first("code", "error", "type"),
                param = first("param"),
                text = first("message", "error_description", "detail"),
            )
        }

        fun terminalMessage(code: String): String? = when (code) {
            "subscription_sharing_usage_limit_exceeded" ->
                "ChatGPT 订阅额度已用完，或达到为本程序设置的上限：$USAGE_URL"
            "subscription_sharing_user_not_eligible" ->
                "该 ChatGPT 账号或工作区不支持在第三方程序中使用订阅。"
            "chatpass_v2_scope_not_authorized", "chatpass_v2_invalid_authorization_context" ->
                "登录时未授权使用 ChatGPT 订阅，请重新登录并在网页上同意。"
            else -> null
        }

        fun isSignedOutCode(code: String): Boolean = code in setOf(
            "invalid_grant",
            "invalid_refresh_token",
            "token_expired",
            "refresh_token_expired",
            "refresh_token_invalidated",
            "refresh_token_reused",
        )

        fun parseSiwcModelEntries(bytes: ByteArray): List<SiwcModelEntry> {
            if (bytes.size > MAX_HTTP_BODY_BYTES) throw SiwcException("模型列表响应过大。")
            val root = parseJsonObject(bytes) ?: throw SiwcException("模型列表格式未知。")
            val rawList = root["models"]?.asArrOrNull()?.items
                ?: root["data"]?.asArrOrNull()?.items
                ?: throw SiwcException("模型列表格式未知。")
            val seen = mutableSetOf<String>()
            val result = mutableListOf<SiwcModelEntry>()
            for (entry in rawList) {
                val item = entry.asObjOrNull() ?: continue
                val vis = item["visibility"]
                if (vis != null && vis !is JsonValue.Null) {
                    if (vis.asStringOrNull() != "list") continue
                }
                val slug = (item["slug"]?.asStringOrNull() ?: item["id"]?.asStringOrNull()).orEmpty().trim()
                val hasControl = slug.any { it.code < 0x20 || it.code == 0x7F }
                if (slug.isEmpty() || slug.length > 180 || hasControl || !seen.add(slug)) continue
                val displayName = item["display_name"]?.asStringOrNull()?.trim().orEmpty()
                result.add(SiwcModelEntry(slug = slug, displayName = displayName))
            }
            return result
        }

        fun unwrapRespondJsonArguments(rawArgs: String): String? {
            val trimmed = rawArgs.trim()
            if (trimmed.isEmpty()) return null
            val obj = when (val res = StrictJson.parse(trimmed, maxBytes = 128_000)) {
                is StrictJsonResult.Success -> res.value.asObjOrNull() ?: return null
                is StrictJsonResult.Failure -> return null
            }
            val jsonField = obj["json"] ?: return null
            return when (jsonField) {
                is JsonValue.Str -> jsonField.value.trim().takeIf { it.isNotEmpty() }
                is JsonValue.Obj -> StrictJson.stringify(jsonField, sortObjectKeys = true)
                else -> null
            }
        }

        fun formEncode(pairs: List<Pair<String, String>>): String =
            pairs.joinToString("&") { "${rfc3986Encode(it.first)}=${rfc3986Encode(it.second)}" }

        fun base64UrlEncode(data: ByteArray): String =
            Base64.getUrlEncoder().withoutPadding().encodeToString(data)

        fun base64UrlDecode(input: String): ByteArray? {
            if (input.isEmpty() || input.length % 4 == 1) return null
            if (input.any { !((it in 'A'..'Z') || (it in 'a'..'z') || (it in '0'..'9') || it == '-' || it == '_') }) {
                return null
            }
            return runCatching { Base64.getUrlDecoder().decode(input) }.getOrNull()
        }

        fun randomBase64Url(byteCount: Int): String {
            require(byteCount > 0) { "随机数长度无效。" }
            val bytes = ByteArray(byteCount)
            SECURE_RANDOM.nextBytes(bytes)
            return base64UrlEncode(bytes)
        }

        private fun rfc3986Encode(value: String): String {
            val hex = "0123456789ABCDEF"
            val utf8 = value.toByteArray(StandardCharsets.UTF_8)
            val sb = StringBuilder(utf8.size)
            for (b in utf8) {
                val u = b.toInt() and 0xFF
                val unreserved = (u in 0x41..0x5A) || (u in 0x61..0x7A) || (u in 0x30..0x39) ||
                    u == 0x2D || u == 0x2E || u == 0x5F || u == 0x7E
                if (unreserved) {
                    sb.append(u.toChar())
                } else {
                    sb.append('%').append(hex[u ushr 4]).append(hex[u and 0x0F])
                }
            }
            return sb.toString()
        }

        private fun parseQueryPairs(rawQuery: String): List<Pair<String, String>> {
            if (rawQuery.isEmpty()) return emptyList()
            return rawQuery.split('&').mapNotNull { seg ->
                if (seg.isEmpty()) return@mapNotNull null
                val eq = seg.indexOf('=')
                val k = if (eq >= 0) seg.substring(0, eq) else seg
                val v = if (eq >= 0) seg.substring(eq + 1) else ""
                val dk = runCatching { URLDecoder.decode(k.replace("+", "%2B"), StandardCharsets.UTF_8.name()) }.getOrDefault(k)
                val dv = runCatching { URLDecoder.decode(v.replace("+", "%2B"), StandardCharsets.UTF_8.name()) }.getOrDefault(v)
                dk to dv
            }
        }

        private fun constantTimeEquals(a: String, b: String): Boolean =
            a.isNotEmpty() && MessageDigest.isEqual(
                a.toByteArray(StandardCharsets.UTF_8),
                b.toByteArray(StandardCharsets.UTF_8),
            )

        private fun parseJsonObject(bytes: ByteArray): JsonValue.Obj? {
            if (bytes.isEmpty() || bytes.size > MAX_HTTP_BODY_BYTES) return null
            val res = StrictJson.parse(
                String(bytes, StandardCharsets.UTF_8),
                maxBytes = MAX_HTTP_BODY_BYTES,
                maxDepth = 24,
                maxArrayElements = 2048,
            )
            return (res as? StrictJsonResult.Success)?.value?.asObjOrNull()
        }

        private fun jsonLong(value: JsonValue?): Long? = when (value) {
            is JsonValue.NumInt -> value.value
            is JsonValue.NumDouble -> {
                val d = value.value
                if (d.isFinite() && d >= Long.MIN_VALUE.toDouble() && d <= Long.MAX_VALUE.toDouble() && d == kotlin.math.floor(d)) {
                    d.toLong()
                } else null
            }
            else -> null
        }

        private fun parseEarliestRefreshAt(value: JsonValue?): Long? {
            jsonLong(value)?.let { return it }
            val str = value?.asStringOrNull()?.trim()?.takeIf { it.isNotEmpty() } ?: return null
            return runCatching { Instant.parse(str).epochSecond }.getOrNull()
        }

        private fun readBounded(stream: java.io.InputStream?, maxBytes: Int): ByteArray {
            if (stream == null) return ByteArray(0)
            val out = ByteArrayOutputStream()
            val buf = ByteArray(8192)
            var total = 0
            stream.use { input ->
                while (true) {
                    val n = input.read(buf)
                    if (n < 0) break
                    total += n
                    if (total > maxBytes) throw SiwcException("服务响应过大。")
                    out.write(buf, 0, n)
                }
            }
            return out.toByteArray()
        }
    }
}

class SiwcException(message: String, cause: Throwable? = null) : RuntimeException(message, cause)
