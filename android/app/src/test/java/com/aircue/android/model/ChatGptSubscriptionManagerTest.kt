package com.aircue.android.model

import com.aircue.android.safety.CoordinateMode
import com.aircue.android.safety.JsonValue
import com.aircue.android.safety.StrictJson
import com.aircue.android.safety.StrictJsonResult
import kotlinx.coroutines.runBlocking
import okhttp3.Interceptor
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Protocol
import okhttp3.Response
import okhttp3.ResponseBody.Companion.toResponseBody
import okio.Buffer
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test
import java.io.File
import java.net.InetSocketAddress
import java.net.Socket
import java.nio.charset.StandardCharsets
import java.nio.file.Files
import java.security.KeyPairGenerator
import java.security.MessageDigest
import java.security.SecureRandom
import java.security.Signature
import java.security.interfaces.RSAPublicKey
import java.util.concurrent.atomic.AtomicInteger
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.spec.GCMParameterSpec

class ChatGptSubscriptionManagerTest {

    private class InMemoryAesGcmCipher : SecretCipher {
        private val key = KeyGenerator.getInstance("AES").apply { init(256) }.generateKey()
        private val rng = SecureRandom()

        override fun encrypt(plaintext: ByteArray, aad: ByteArray): EncryptedBlob {
            val iv = ByteArray(12).also { rng.nextBytes(it) }
            val cipher = Cipher.getInstance("AES/GCM/NoPadding")
            cipher.init(Cipher.ENCRYPT_MODE, key, GCMParameterSpec(128, iv))
            cipher.updateAAD(aad)
            return EncryptedBlob(iv = iv, ciphertext = cipher.doFinal(plaintext))
        }

        override fun decrypt(blob: EncryptedBlob, aad: ByteArray): ByteArray {
            val cipher = Cipher.getInstance("AES/GCM/NoPadding")
            cipher.init(Cipher.DECRYPT_MODE, key, GCMParameterSpec(128, blob.iv))
            cipher.updateAAD(aad)
            return cipher.doFinal(blob.ciphertext)
        }
    }

    private fun tempDir(): File = Files.createTempDirectory("aircue-siwc-test-").toFile()

    private fun generateSignedJwt(
        alg: String = "RS256",
        kid: String = "test-kid-1",
        issuer: String = ChatGptSubscriptionManager.ISSUER,
        aud: JsonValue = JsonValue.Str("agent-client-123"),
        azp: String? = null,
        nonce: String = "nonce-xyz",
        sub: String = "user-sub-1",
        email: String = "test@example.com",
        exp: Long = 2_000_000_000L,
        iat: Long = 1_999_999_900L,
        privateKey: java.security.PrivateKey,
    ): String {
        val headerObj = StrictJson.objOf(
            "alg" to JsonValue.Str(alg),
            "typ" to JsonValue.Str("JWT"),
            "kid" to JsonValue.Str(kid),
        )
        val claimsMap = linkedMapOf<String, JsonValue>(
            "iss" to JsonValue.Str(issuer),
            "aud" to aud,
            "nonce" to JsonValue.Str(nonce),
            "sub" to JsonValue.Str(sub),
            "email" to JsonValue.Str(email),
            "exp" to JsonValue.NumInt(exp),
            "iat" to JsonValue.NumInt(iat),
        )
        if (azp != null) claimsMap["azp"] = JsonValue.Str(azp)
        val h = ChatGptSubscriptionManager.base64UrlEncode(StrictJson.stringify(headerObj).toByteArray(StandardCharsets.UTF_8))
        val p = ChatGptSubscriptionManager.base64UrlEncode(StrictJson.stringify(JsonValue.Obj(claimsMap)).toByteArray(StandardCharsets.UTF_8))
        val sig = Signature.getInstance("SHA256withRSA").run {
            initSign(privateKey)
            update("$h.$p".toByteArray(StandardCharsets.UTF_8))
            sign()
        }
        return "$h.$p.${ChatGptSubscriptionManager.base64UrlEncode(sig)}"
    }

    private fun jwksJsonFor(pub: RSAPublicKey, kid: String = "test-kid-1"): ByteArray {
        val n = pub.modulus.toByteArray().dropWhile { it == 0.toByte() }.toByteArray()
        val e = pub.publicExponent.toByteArray().dropWhile { it == 0.toByte() }.toByteArray()
        val obj = StrictJson.objOf(
            "keys" to JsonValue.Arr(
                listOf(
                    StrictJson.objOf(
                        "kty" to JsonValue.Str("RSA"),
                        "kid" to JsonValue.Str(kid),
                        "alg" to JsonValue.Str("RS256"),
                        "use" to JsonValue.Str("sig"),
                        "n" to JsonValue.Str(ChatGptSubscriptionManager.base64UrlEncode(n)),
                        "e" to JsonValue.Str(ChatGptSubscriptionManager.base64UrlEncode(e)),
                    ),
                ),
            ),
        )
        return StrictJson.stringify(obj).toByteArray(StandardCharsets.UTF_8)
    }

    @Test
    fun hostAllowlistStrictlyPinsOpenAiHosts() {
        assertTrue(ChatGptSubscriptionManager.isAllowedAuthUrl("https://auth.openai.com/api/accounts/oauth/token"))
        assertTrue(ChatGptSubscriptionManager.isAllowedAuthUrl("https://auth.openai.com:443/.well-known/jwks.json"))
        assertTrue(ChatGptSubscriptionManager.isAllowedInferenceUrl("https://api.openai.com/v1/responses"))
        assertFalse(ChatGptSubscriptionManager.isAllowedAuthUrl("http://auth.openai.com/api/accounts/oauth/token"))
        assertFalse(ChatGptSubscriptionManager.isAllowedAuthUrl("https://auth.openai.com:8443/api/accounts/oauth/token"))
        assertFalse(ChatGptSubscriptionManager.isAllowedAuthUrl("https://user:pass@auth.openai.com/api/accounts/oauth/token"))
        assertFalse(ChatGptSubscriptionManager.isAllowedAuthUrl("https://auth.openai.com.evil.example/token"))
        assertFalse(ChatGptSubscriptionManager.isAllowedInferenceUrl("https://evil.example/v1/responses"))
        assertFalse(ChatGptSubscriptionManager.isAllowedInferenceUrl("https://api.openai.com./v1/responses"))
    }

    @Test
    fun authorizeUrlIncludesPkceDynamicRegistrationAndConsentPrompt() {
        val attempt = ChatGptSubscriptionManager.LoginAttempt(
            state = "state-abc",
            nonce = "nonce-def",
            codeVerifier = "verifier-1234567890",
        )
        val expectedChallenge = ChatGptSubscriptionManager.base64UrlEncode(
            MessageDigest.getInstance("SHA-256").digest(attempt.codeVerifier.toByteArray(StandardCharsets.UTF_8)),
        )
        val newUrl = ChatGptSubscriptionManager.buildAuthorizeUrl(
            session = ChatGptSubscriptionManager.SavedSession(host = "urn:uuid:00000000-0000-0000-0000-000000000001"),
            attempt = attempt,
            redirectUri = "http://127.0.0.1:43210/auth/callback",
        )
        assertTrue(newUrl.startsWith(ChatGptSubscriptionManager.AUTHORIZE_URL + "?"))
        assertTrue(newUrl.contains("client_id=dynamic_agent_client"))
        assertTrue(newUrl.contains("agent_name_hint=AirCue"))
        assertTrue(newUrl.contains("code_challenge_method=S256"))
        assertTrue(newUrl.contains("code_challenge=$expectedChallenge"))
        assertTrue(newUrl.contains("%20"))
        assertFalse(newUrl.contains("prompt=consent"))

        val reauthUrl = ChatGptSubscriptionManager.buildAuthorizeUrl(
            session = ChatGptSubscriptionManager.SavedSession(
                host = "urn:uuid:00000000-0000-0000-0000-000000000001",
                client = "agent_existing_42",
                scopes = listOf("openid"),
            ),
            attempt = attempt,
            redirectUri = "http://127.0.0.1:43210/auth/callback",
        )
        assertTrue(reauthUrl.contains("client_id=agent_existing_42"))
        assertTrue(reauthUrl.contains("prompt=consent"))
        assertFalse(reauthUrl.contains("agent_name_hint="))
    }

    @Test
    fun callbackParserRejectsSpoofedHostsPathsStatesAndClients() {
        val ok = ChatGptSubscriptionManager.parseCallbackHttpRequest(
            rawHead = "GET /auth/callback?code=abc123&state=s1&client_id=agent_99 HTTP/1.1\r\nHost: 127.0.0.1:51234\r\n\r\n",
            port = 51234,
            expectedState = "s1",
            existingClientId = "",
        )
        assertEquals(ChatGptSubscriptionManager.CallbackParseResult.Code("abc123", "agent_99"), ok)

        assertTrue(
            ChatGptSubscriptionManager.parseCallbackHttpRequest(
                "GET /auth/callback?code=abc123&state=s1&client_id=agent_99 HTTP/1.1\r\nHost: evil.com:51234\r\n\r\n",
                51234, "s1", "",
            ) is ChatGptSubscriptionManager.CallbackParseResult.Ignored,
        )
        assertTrue(
            ChatGptSubscriptionManager.parseCallbackHttpRequest(
                "GET /auth/callback?code=abc123&state=wrong&client_id=agent_99 HTTP/1.1\r\nHost: 127.0.0.1:51234\r\n\r\n",
                51234, "s1", "",
            ) is ChatGptSubscriptionManager.CallbackParseResult.Ignored,
        )
        assertTrue(
            ChatGptSubscriptionManager.parseCallbackHttpRequest(
                "GET /auth/callback?error=access_denied&state=s1 HTTP/1.1\r\nHost: 127.0.0.1:51234\r\n\r\n",
                51234, "s1", "",
            ) is ChatGptSubscriptionManager.CallbackParseResult.Failed,
        )
        assertTrue(
            ChatGptSubscriptionManager.parseCallbackHttpRequest(
                "GET /auth/callback?code=abc&state=s1&client_id=dynamic_agent_client HTTP/1.1\r\nHost: 127.0.0.1:51234\r\n\r\n",
                51234, "s1", "",
            ) is ChatGptSubscriptionManager.CallbackParseResult.Failed,
        )
        assertTrue(
            ChatGptSubscriptionManager.parseCallbackHttpRequest(
                "GET /auth/callback?code=abc&state=s1&iss=https://evil.example HTTP/1.1\r\nHost: 127.0.0.1:51234\r\n\r\n",
                51234, "s1", "agent_99",
            ) is ChatGptSubscriptionManager.CallbackParseResult.Failed,
        )
    }

    @Test
    fun idTokenVerificationEnforcesRs256SignatureAndClaims() {
        val kp = KeyPairGenerator.getInstance("RSA").apply { initialize(2048) }.generateKeyPair()
        val jwks = jwksJsonFor(kp.public as RSAPublicKey)
        val validJwt = generateSignedJwt(privateKey = kp.private)
        val verified = ChatGptSubscriptionManager.verifyIdToken(
            token = validJwt,
            jwksBytes = jwks,
            clientId = "agent-client-123",
            expectedNonce = "nonce-xyz",
            now = 1_999_999_950L,
        )
        assertEquals("user-sub-1", verified.subject)
        assertEquals("test@example.com", verified.email)

        val cases = listOf(
            generateSignedJwt(alg = "HS256", privateKey = kp.private),
            generateSignedJwt(issuer = "https://evil.example", privateKey = kp.private),
            generateSignedJwt(aud = JsonValue.Str("other-client"), privateKey = kp.private),
            generateSignedJwt(azp = "other-azp", privateKey = kp.private),
            generateSignedJwt(nonce = "wrong-nonce", privateKey = kp.private),
            generateSignedJwt(exp = 1_999_999_900L, privateKey = kp.private),
            generateSignedJwt(iat = 2_000_001_000L, privateKey = kp.private),
            validJwt.dropLast(2) + "AA",
        )
        for (bad in cases) {
            try {
                ChatGptSubscriptionManager.verifyIdToken(bad, jwks, "agent-client-123", "nonce-xyz", 1_999_999_950L)
                fail("Expected SiwcException for invalid JWT")
            } catch (_: SiwcException) {
                // expected
            }
        }
    }

    @Test
    fun fitResponsesBodyStripsAll19ForbiddenKeysAndWrapsPcNamespace() {
        val dir = tempDir()
        val mgr = ChatGptSubscriptionManager(directory = dir, cipher = InMemoryAesGcmCipher())
        val fields = linkedMapOf<String, JsonValue>(
            "model" to JsonValue.Str("gpt-6.1-terra"),
            "input" to JsonValue.Str("打开设置"),
            "tools" to JsonValue.Arr(listOf(ModelPromptBuilder.buildResponsesToolJson(false, true, false, CoordinateMode.IMAGE_PIXELS))),
        )
        for (k in ChatGptSubscriptionManager.FORBIDDEN_RESPONSES_KEYS) {
            fields[k] = JsonValue.Str("should-be-removed")
        }
        mgr.fitResponsesBody(fields, enableParallelToolCalls = true, isStructuredJson = false)
        for (k in ChatGptSubscriptionManager.FORBIDDEN_RESPONSES_KEYS) {
            assertFalse("Forbidden key $k must be stripped", fields.containsKey(k))
        }
        assertEquals(JsonValue.Bool(false), fields["store"])
        assertEquals(JsonValue.Bool(true), fields["stream"])
        assertEquals(JsonValue.Bool(true), fields["parallel_tool_calls"])
        assertEquals(JsonValue.Str("required"), fields["tool_choice"])
        val tools = fields["tools"]?.asArrOrNull()?.items
        assertEquals(1, tools?.size)
        val ns = tools?.first()?.asObjOrNull()
        assertEquals("namespace", ns?.get("type")?.asStringOrNull())
        assertEquals("pc", ns?.get("name")?.asStringOrNull())
        assertNotNull(fields["input"]?.asArrOrNull())

        val jsonFields = linkedMapOf<String, JsonValue>("model" to JsonValue.Str("gpt-6.1-terra"))
        mgr.fitResponsesBody(jsonFields, enableParallelToolCalls = false, isStructuredJson = true)
        val jsonNsTools = jsonFields["tools"]?.asArrOrNull()?.items?.firstOrNull()?.asObjOrNull()?.get("tools")?.asArrOrNull()?.items
        assertEquals("respond_json", jsonNsTools?.firstOrNull()?.asObjOrNull()?.get("name")?.asStringOrNull())
    }

    @Test
    fun replyAccumulatorAcceptsPcNamespaceAndRespondJsonOnlyWhenOptedIn() {
        val acc = ReplyAccumulator(allowMicroBatch = false, allowPcNamespace = true, allowRespondJson = false)
        acc.addJsonChunk(
            """{"type":"response.completed","response":{"status":"completed","output":[{"type":"function_call","id":"fc_1","call_id":"call_1","name":"pc.operate","arguments":"{\"kind\":\"done\"}"}]}}""",
        )
        assertTrue(acc.ended)
        assertEquals("operate", acc.toolCalls().first().name)

        val strictAcc = ReplyAccumulator(allowMicroBatch = false, allowPcNamespace = false)
        try {
            strictAcc.addJsonChunk(
                """{"type":"response.completed","response":{"status":"completed","output":[{"type":"function_call","id":"fc_1","call_id":"call_1","name":"pc.operate","arguments":"{\"kind\":\"done\"}"}]}}""",
            )
            fail("Strict default accumulator must reject pc.operate")
        } catch (_: ModelFormatException) {
            // expected
        }

        val jsonAcc = ReplyAccumulator(allowMicroBatch = false, allowPcNamespace = true, allowRespondJson = true)
        jsonAcc.addJsonChunk(
            """{"type":"response.completed","response":{"status":"completed","output":[{"type":"function_call","id":"fc_1","call_id":"call_1","name":"pc.respond_json","arguments":"{\"json\":\"{\\\"ok\\\":true}\"}"}]}}""",
        )
        assertEquals("""{"ok":true}""", jsonAcc.rawAssistantReply)

        val evilAcc = ReplyAccumulator(allowMicroBatch = false, allowPcNamespace = true, allowRespondJson = true)
        try {
            evilAcc.addJsonChunk(
                """{"type":"response.completed","response":{"status":"completed","output":[{"type":"function_call","id":"fc_1","call_id":"call_1","name":"pc.shell","arguments":"{}"}]}}""",
            )
            fail("Unknown pc.shell tool must be rejected")
        } catch (_: ModelFormatException) {
            // expected
        }
    }

    @Test
    fun fullLoopbackLoginRefreshModelFetchAndResponsesRetry() = runBlocking {
        val dir = tempDir()
        val kp = KeyPairGenerator.getInstance("RSA").apply { initialize(2048) }.generateKeyPair()
        val jwksBytes = jwksJsonFor(kp.public as RSAPublicKey)
        val capturedNonce = AtomicInteger(0)
        var lastNonce = ""
        val tokenCalls = AtomicInteger(0)
        val responsesCalls = AtomicInteger(0)
        var capturedAuthHeader = ""
        var capturedBodyJson = ""
        val now = 1_999_999_950L

        val fakeHttp = OkHttpClient.Builder()
            .addInterceptor(
                Interceptor { chain ->
                    val req = chain.request()
                    val path = req.url.encodedPath
                    val (code, bodyStr, ctype) = when {
                        path == "/oauth/token" -> {
                            val callNum = tokenCalls.incrementAndGet()
                            val access = if (callNum == 1) "tok-access-1" else "tok-access-2"
                            val refresh = if (callNum == 1) "tok-refresh-1" else "tok-refresh-2"
                            val idTok = generateSignedJwt(
                                aud = JsonValue.Str("agent_test_7"),
                                nonce = lastNonce,
                                privateKey = kp.private,
                            )
                            Triple(
                                200,
                                """{"access_token":"$access","refresh_token":"$refresh","token_type":"Bearer","expires_in":3600,"scope":"openid profile email offline_access resource.invoke chatgpt.tokens.use.direct","id_token":"$idTok"}""",
                                "application/json",
                            )
                        }
                        path == "/jwks" -> Triple(200, String(jwksBytes, StandardCharsets.UTF_8), "application/json")
                        path == "/models" -> Triple(
                            200,
                            """{"models":[{"slug":"gpt-6.1-terra","display_name":"GPT 6.1","visibility":"list"},{"slug":"hidden-model","visibility":"hide"}]}""",
                            "application/json",
                        )
                        path == "/responses" -> {
                            val n = responsesCalls.incrementAndGet()
                            capturedAuthHeader = req.header("Authorization").orEmpty()
                            val buf = Buffer()
                            req.body?.writeTo(buf)
                            capturedBodyJson = buf.readUtf8()
                            if (n == 1) {
                                Triple(401, """{"error":{"code":"token_expired","message":"expired"}}""", "application/json")
                            } else {
                                Triple(
                                    200,
                                    "data: {\"type\":\"response.completed\",\"response\":{\"status\":\"completed\",\"output\":[{\"type\":\"function_call\",\"id\":\"fc_1\",\"call_id\":\"call_1\",\"name\":\"pc.operate\",\"arguments\":\"{\\\"kind\\\":\\\"done\\\"}\"}]}}\n\n",
                                    "text/event-stream",
                                )
                            }
                        }
                        else -> Triple(404, "{}", "application/json")
                    }
                    Response.Builder()
                        .request(req)
                        .protocol(Protocol.HTTP_1_1)
                        .code(code)
                        .message("OK")
                        .body(bodyStr.toResponseBody(ctype.toMediaType()))
                        .build()
                },
            )
            .build()

        val mgr = ChatGptSubscriptionManager(
            directory = dir,
            cipher = InMemoryAesGcmCipher(),
            httpClient = fakeHttp,
            clockSeconds = { now },
            overrideTokenEndpointForTesting = "http://127.0.0.1:9999/oauth/token",
            overrideJwksEndpointForTesting = "http://127.0.0.1:9999/jwks",
            overrideModelsEndpointForTesting = "http://127.0.0.1:9999/models",
            overrideResponsesEndpointForTesting = "http://127.0.0.1:9999/responses",
            overrideRevokeEndpointForTesting = "http://127.0.0.1:9999/revoke",
            browserOpener = { url ->
                val query = java.net.URI(url).rawQuery
                val params = query.split('&').associate {
                    val idx = it.indexOf('=')
                    it.substring(0, idx) to java.net.URLDecoder.decode(it.substring(idx + 1), "UTF-8")
                }
                val redirect = java.net.URI(params.getValue("redirect_uri"))
                lastNonce = params.getValue("nonce")
                capturedNonce.incrementAndGet()
                val state = params.getValue("state")
                Thread {
                    Socket().use { s ->
                        s.connect(InetSocketAddress("127.0.0.1", redirect.port), 2000)
                        s.getOutputStream().write(
                            "GET /auth/callback?code=code-ok&state=$state&client_id=agent_test_7 HTTP/1.1\r\nHost: 127.0.0.1:${redirect.port}\r\n\r\n".toByteArray(),
                        )
                        s.getOutputStream().flush()
                        s.getInputStream().readBytes()
                    }
                }.start()
                true
            },
        )

        val status = mgr.login()
        assertTrue(status.ready)
        assertEquals("test@example.com", status.email)
        assertEquals(1, capturedNonce.get())

        // Verify disk file is encrypted (contains zero plaintext tokens).
        val diskRaw = File(dir, ChatGptSubscriptionManager.SESSION_FILE_NAME).readText()
        assertFalse(diskRaw.contains("tok-access-1"))
        assertFalse(diskRaw.contains("tok-refresh-1"))
        assertFalse(mgr.redact("leak Bearer tok-access-1").contains("tok-access-1"))

        val models = mgr.fetchModelEntries()
        assertEquals(listOf("gpt-6.1-terra"), models.map { it.slug })

        val preset = ProviderPreset(
            id = "sub",
            name = "GPT 订阅",
            baseUrl = ChatGptSubscriptionManager.RESOURCE,
            apiProtocol = ApiProtocol.RESPONSES,
            model = "gpt-6.1-terra",
            authMode = ProviderAuthMode.CHATGPT_SUBSCRIPTION,
            capabilities = ProviderCapabilities.defaults(id = "sub", baseUrl = ChatGptSubscriptionManager.RESOURCE, model = "gpt-6.1-terra"),
        )
        val profile = ModelProfile(name = "订阅测试", providers = listOf(preset), activeProviderId = "sub")
        val client = OpenAiCompatibleClient(httpClient = fakeHttp, siwcManager = mgr)
        val completed = client.streamTurn(
            profile = profile,
            apiKey = "",
            envelope = ModelRequestEnvelope(
                immutableSystemPrompt = "sys",
                probeTurn = ProbeTurn(text = "done"),
                coordinateMode = CoordinateMode.IMAGE_PIXELS,
            ),
        )
        assertEquals(2, responsesCalls.get())
        assertEquals(2, tokenCalls.get())
        assertEquals("Bearer tok-access-2", capturedAuthHeader)
        assertEquals("operate", completed.toolCalls.first().name)
        val parsedBody = (StrictJson.parse(capturedBodyJson) as StrictJsonResult.Success).value.asObjOrNull()!!
        assertNull(parsedBody["temperature"])
        assertNull(parsedBody["max_output_tokens"])
        assertEquals(JsonValue.Bool(false), parsedBody["store"])

        // Sign out preserves host & client while clearing tokens.
        val (cleared, _) = mgr.logout()
        assertTrue(cleared)
        assertFalse(mgr.currentStatus.signedIn)
    }

    @Test
    fun profileStoreRoundTripsAuthModeWithoutBreakingExistingProfiles() {
        val dir = tempDir()
        val store = ProfileStore(dir, InMemoryAesGcmCipher())
        val preset = ProviderPreset(
            id = "sub",
            name = "GPT 订阅",
            baseUrl = ChatGptSubscriptionManager.RESOURCE,
            apiProtocol = ApiProtocol.RESPONSES,
            model = "gpt-6.1-terra",
            authMode = ProviderAuthMode.CHATGPT_SUBSCRIPTION,
        )
        val saved = store.updateActiveProfile(ModelProfile(name = "订阅方案", providers = listOf(preset), activeProviderId = "sub"))
        assertTrue(saved.isChatGptSubscription)
        val reloaded = ProfileStore(dir, InMemoryAesGcmCipher()).loadSnapshot().activeProfile
        assertTrue(reloaded.isChatGptSubscription)
        assertEquals(ApiProtocol.RESPONSES, reloaded.apiProtocol)
        assertEquals(ChatGptSubscriptionManager.RESOURCE, reloaded.activeEndpoint)
    }

    @Test
    fun parseTroubleExtractsNestedResponseErrorAndRejectsMixedAudArray() {
        val nested = """{"type":"response.failed","response":{"error":{"code":"subscription_sharing_usage_limit_exceeded","param":"service_tier","message":"limit reached"}}}"""
        val trouble = ChatGptSubscriptionManager.parseTrouble(nested.toByteArray(StandardCharsets.UTF_8))
        assertEquals("subscription_sharing_usage_limit_exceeded", trouble.code)
        assertEquals("service_tier", trouble.param)
        assertEquals("limit reached", trouble.text)

        val kp = KeyPairGenerator.getInstance("RSA").apply { initialize(2048) }.generateKeyPair()
        val jwks = jwksJsonFor(kp.public as RSAPublicKey)
        val mixedAudJwt = generateSignedJwt(
            aud = JsonValue.Arr(listOf(JsonValue.Str("agent-client-123"), JsonValue.NumInt(42L))),
            azp = "agent-client-123",
            privateKey = kp.private,
        )
        try {
            ChatGptSubscriptionManager.verifyIdToken(mixedAudJwt, jwks, "agent-client-123", "nonce-xyz", 1_999_999_950L)
            fail("Mixed-type aud array must be rejected")
        } catch (_: SiwcException) {
            // expected
        }
    }

    @Test
    fun siwcSendsEffortNoneOnOffHandles429QuotaBeforeCooldownAndRetriesStreamTierError() = runBlocking {
        val dir = tempDir()
        val mgr = ChatGptSubscriptionManager(
            directory = dir,
            cipher = InMemoryAesGcmCipher(),
            clockSeconds = { 1_999_999_950L },
            overrideResponsesEndpointForTesting = "http://127.0.0.1:9999/responses",
        )
        // Seed a valid encrypted session directly using the same store format via login? Use loopback helper test:
        val kp = KeyPairGenerator.getInstance("RSA").apply { initialize(2048) }.generateKeyPair()
        val jwksBytes = jwksJsonFor(kp.public as RSAPublicKey)
        var lastNonce = ""
        val seenBodies = mutableListOf<String>()
        val responsesCalls = AtomicInteger(0)
        val fakeHttp = OkHttpClient.Builder()
            .addInterceptor { chain ->
                val req = chain.request()
                when (req.url.encodedPath) {
                    "/oauth/token" -> {
                        val idTok = generateSignedJwt(aud = JsonValue.Str("agent_t"), nonce = lastNonce, privateKey = kp.private)
                        Response.Builder().request(req).protocol(Protocol.HTTP_1_1).code(200).message("OK")
                            .body("""{"access_token":"siwc-tok-1","refresh_token":"siwc-ref-1","token_type":"Bearer","expires_in":3600,"scope":"openid chatgpt.tokens.use.direct","id_token":"$idTok"}""".toResponseBody("application/json".toMediaType()))
                            .build()
                    }
                    "/jwks" -> Response.Builder().request(req).protocol(Protocol.HTTP_1_1).code(200).message("OK")
                        .body(String(jwksBytes, StandardCharsets.UTF_8).toResponseBody("application/json".toMediaType())).build()
                    "/responses" -> {
                        val buf = Buffer()
                        req.body?.writeTo(buf)
                        seenBodies.add(buf.readUtf8())
                        val n = responsesCalls.incrementAndGet()
                        val body = if (n == 1) {
                            "data: {\"type\":\"response.failed\",\"response\":{\"error\":{\"code\":\"invalid_request_error\",\"param\":\"service_tier\",\"message\":\"unsupported\"}}}\n\n"
                        } else if (n == 2) {
                            "data: {\"type\":\"response.completed\",\"response\":{\"status\":\"completed\",\"output\":[{\"type\":\"function_call\",\"id\":\"fc_1\",\"call_id\":\"call_1\",\"name\":\"pc.operate\",\"arguments\":\"{\\\"kind\\\":\\\"done\\\"}\"}]}}\n\n"
                        } else {
                            """{"error":{"code":"subscription_sharing_usage_limit_exceeded","message":"quota hit"}}"""
                        }
                        val code = if (n <= 2) 200 else 429
                        val ctype = if (n <= 2) "text/event-stream" else "application/json"
                        Response.Builder().request(req).protocol(Protocol.HTTP_1_1).code(code).message(if (code == 200) "OK" else "Too Many Requests")
                            .body(body.toResponseBody(ctype.toMediaType())).build()
                    }
                    else -> Response.Builder().request(req).protocol(Protocol.HTTP_1_1).code(404).message("Not Found")
                        .body("{}".toResponseBody("application/json".toMediaType())).build()
                }
            }
            .build()

        val activeMgr = ChatGptSubscriptionManager(
            directory = dir,
            cipher = InMemoryAesGcmCipher(),
            httpClient = fakeHttp,
            clockSeconds = { 1_999_999_950L },
            overrideTokenEndpointForTesting = "http://127.0.0.1:9999/oauth/token",
            overrideJwksEndpointForTesting = "http://127.0.0.1:9999/jwks",
            overrideResponsesEndpointForTesting = "http://127.0.0.1:9999/responses",
            browserOpener = { url ->
                val params = java.net.URI(url).rawQuery.split('&').associate {
                    val idx = it.indexOf('=')
                    it.substring(0, idx) to java.net.URLDecoder.decode(it.substring(idx + 1), "UTF-8")
                }
                val redirect = java.net.URI(params.getValue("redirect_uri"))
                lastNonce = params.getValue("nonce")
                val state = params.getValue("state")
                Thread {
                    Socket().use { s ->
                        s.connect(InetSocketAddress("127.0.0.1", redirect.port), 2000)
                        s.getOutputStream().write("GET /auth/callback?code=c1&state=$state&client_id=agent_t HTTP/1.1\r\nHost: 127.0.0.1:${redirect.port}\r\n\r\n".toByteArray())
                        s.getOutputStream().flush()
                        s.getInputStream().readBytes()
                    }
                }.start()
                true
            },
        )
        assertTrue(activeMgr.login().ready)
        assertNotNull(mgr)

        val gate = ForegroundBudgetGate()
        val client = OpenAiCompatibleClient(httpClient = fakeHttp, budgetGate = gate, siwcManager = activeMgr)
        val preset = ProviderPreset(
            id = "sub",
            name = "GPT 订阅",
            baseUrl = ChatGptSubscriptionManager.RESOURCE,
            apiProtocol = ApiProtocol.RESPONSES,
            model = "gpt-6.1-terra",
            thinking = ThinkingMode.OFF,
            authMode = ProviderAuthMode.CHATGPT_SUBSCRIPTION,
            capabilities = ProviderCapabilities(
                supportsThinking = false,
                thinkingParameterStyle = ThinkingStyle.THINKING_OBJECT,
            ),
        )
        val profile = ModelProfile(name = "订阅测试", providers = listOf(preset), activeProviderId = "sub")
        val env = ModelRequestEnvelope(immutableSystemPrompt = "sys", probeTurn = ProbeTurn(text = "go"))

        val completed = client.streamTurn(profile, "", env)
        assertEquals("operate", completed.toolCalls.first().name)
        assertEquals(2, seenBodies.size)
        // First request sends reasoning.effort=none and service_tier=priority despite supportsThinking=false / THINKING_OBJECT.
        assertTrue(seenBodies[0].contains("\"reasoning\":{\"effort\":\"none\"}"))
        assertTrue(seenBodies[0].contains("\"service_tier\":\"priority\""))
        // Second request retries without service_tier after stream-level response.failed error.
        assertFalse(seenBodies[1].contains("\"service_tier\""))

        // Third request hits HTTP 429 with terminal SIWC quota code -> halts immediately without recording 120s cooldown.
        var threwQuota = false
        try {
            client.streamTurn(profile, "", env)
        } catch (_: SiwcException) {
            threwQuota = true
        }
        assertTrue("Expected SiwcException on terminal quota 429", threwQuota)
        assertFalse(gate.isRateLimited(ChatGptSubscriptionManager.RESOURCE, authScope = "siwc"))
        assertFalse(gate.isRateLimited(ChatGptSubscriptionManager.RESOURCE, authScope = "api_key"))
        assertNotNull(activeMgr.currentStatus.stoppedReason)
        activeMgr.resetHalt()
        assertNull(activeMgr.currentStatus.stoppedReason)
    }
}
