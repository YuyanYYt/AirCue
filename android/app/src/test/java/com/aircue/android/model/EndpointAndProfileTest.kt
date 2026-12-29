package com.aircue.android.model

import com.aircue.android.safety.CoordinateMode
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.security.SecureRandom
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

class EndpointAndProfileTest {

    @get:Rule
    val tempFolder = TemporaryFolder()

    private class TestCipher : SecretCipher {
        private val key: SecretKey = KeyGenerator.getInstance("AES").apply { init(256) }.generateKey()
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

    @Test
    fun normalizesValidHttpsAndLocalEndpoints() {
        assertEquals("https://api.openai.com/v1", EndpointValidator.normalize("https://API.OpenAI.com/v1/chat/completions/"))
        assertEquals("https://api.openai.com/v1", EndpointValidator.httpApiBase("https://api.openai.com"))
        assertEquals("http://127.0.0.1:11434/v1", EndpointValidator.normalize("http://127.0.0.1:11434/v1/models"))
        assertTrue(EndpointValidator.isLocalEndpoint("http://localhost:8080/v1"))
        assertTrue(EndpointValidator.isLocalEndpoint("http://127.0.0.1:11434/v1"))
        assertTrue(EndpointValidator.isLocalEndpoint("http://[::1]:8080/v1"))
        assertFalse(EndpointValidator.isLocalEndpoint("http://10.0.0.5:8080"))
        assertFalse(EndpointValidator.isLocalEndpoint("http://192.168.1.50:8000"))
        assertFalse(EndpointValidator.isLocalEndpoint("https://api.openai.com/v1"))
    }

    @Test(expected = IllegalArgumentException::class)
    fun rejectsRfc1918CleartextEndpointMatchingNetworkSecurityConfig() {
        EndpointValidator.normalize("http://192.168.1.50:8000/")
    }

    @Test(expected = IllegalArgumentException::class)
    fun rejectsRfc1918CleartextRealtimeOverride() {
        EndpointValidator.validateRealtimeOverride("ws://10.0.0.5:8080/realtime")
    }

    @Test(expected = IllegalArgumentException::class)
    fun rejectsPublicHttpEndpoint() {
        EndpointValidator.normalize("http://api.example.com/v1")
    }

    @Test(expected = IllegalArgumentException::class)
    fun rejectsQueryCredentialInRealtimeOverride() {
        EndpointValidator.validateRealtimeOverride("wss://example.com/realtime?api_key=abc12345")
    }

    @Test(expected = IllegalArgumentException::class)
    fun rejectsEncodedQueryCredentialInRealtimeOverride() {
        EndpointValidator.validateRealtimeOverride("wss://example.com/realtime?access%5Ftoken=xyz")
    }

    @Test(expected = IllegalArgumentException::class)
    fun rejectsPathTraversalAndUserinfo() {
        EndpointValidator.normalize("https://user:pass@api.example.com/../v1")
    }

    @Test
    fun derivesDashScopeAndOpenAiRealtimeUrls() {
        assertEquals(
            "wss://dashscope.aliyuncs.com/api-ws/v1/realtime?model=qwen-omni-turbo-realtime",
            EndpointValidator.realtimeUrl(
                "https://dashscope.aliyuncs.com/compatible-mode/v1",
                "qwen-omni-turbo-realtime"
            )
        )
        assertEquals(
            "wss://api.openai.com/v1/realtime?model=gpt-4o-realtime-preview",
            EndpointValidator.realtimeUrl(
                "https://api.openai.com/v1",
                "gpt-4o-realtime-preview"
            )
        )
        assertEquals(
            "https://dashscope.aliyuncs.com/api/v1/webrtc/realtime?model=qwen-omni-turbo-realtime",
            EndpointValidator.webrtcUrl(
                "https://dashscope.aliyuncs.com/compatible-mode/v1",
                "qwen-omni-turbo-realtime"
            )
        )
    }

    @Test
    fun duplicateProfileNeverClonesScreenConsentAndRecipientChangeRevokesIt() {
        val original = ModelProfile(
            name = "主方案",
            providers = listOf(
                ProviderPreset(
                    id = "omni",
                    name = "Omni",
                    baseUrl = "https://dashscope.aliyuncs.com/compatible-mode/v1",
                    apiProtocol = ApiProtocol.REALTIME,
                    model = "qwen3.8-omni-flash-realtime"
                )
            ),
            activeProviderId = "omni",
            allowRealtimeScreen = true
        )
        assertEquals(CompositionMode.OMNI_SHARED, original.compositionMode)
        assertTrue(original.allowsRealtimeScreen)

        val dup = original.duplicate(existingNames = setOf("主方案"))
        assertEquals("主方案 副本", dup.name)
        assertEquals(false, dup.allowRealtimeScreen)
        assertFalse(dup.allowsRealtimeScreen)

        val changedModel = original.copy(
            providers = listOf(original.activeProvider.copy(model = "gpt-4o-realtime-preview"))
        )
        val revoked = original.withUpdatedRecipient(changedModel)
        assertEquals(false, revoked.allowRealtimeScreen)
    }

    @Test
    fun supportsThreeCompositionModesAndCoordinateMode() {
        val asrProfile = ModelProfile(
            name = "ASR+视觉",
            providers = listOf(
                ProviderPreset(
                    id = "vl",
                    name = "VL",
                    baseUrl = "https://api.deepseek.com/v1",
                    apiProtocol = ApiProtocol.CHAT,
                    model = "deepseek-v4",
                    capabilities = ProviderCapabilities.defaults(
                        baseUrl = "https://api.deepseek.com/v1",
                        model = "deepseek-v4",
                        coordinateMode = CoordinateMode.IMAGE_PIXELS
                    )
                )
            ),
            activeProviderId = "vl"
        )
        assertEquals(CompositionMode.ASR_PLUS_VISION, asrProfile.compositionMode)
        assertEquals(CoordinateMode.IMAGE_PIXELS, asrProfile.coordinateMode)

        val hybrid = ModelProfile(
            name = "Realtime+独立视觉",
            providers = listOf(
                ProviderPreset(
                    id = "vl",
                    name = "VL",
                    baseUrl = "https://api.openai.com/v1",
                    apiProtocol = ApiProtocol.CHAT,
                    model = "gpt-4o"
                ),
                ProviderPreset(
                    id = "rt",
                    name = "RT",
                    baseUrl = "https://dashscope.aliyuncs.com/compatible-mode/v1",
                    apiProtocol = ApiProtocol.REALTIME,
                    model = "qwen3.8-omni-flash-realtime",
                    groundingProviderId = "vl"
                )
            ),
            activeProviderId = "rt",
            useRealtimeVoiceChannel = true,
            speechModel = "gpt-4o-realtime-preview",
            recognition = SpeechSource.CUSTOM,
            customSpeechEndpoint = "https://api.openai.com/v1",
            customSpeechModel = "gpt-4o-realtime-preview",
            customSpeechProtocol = CustomSpeechProtocol.WEBRTC_REALTIME
        )
        assertEquals(CompositionMode.REALTIME_PLUS_VISION, hybrid.compositionMode)
        assertTrue(LiveModelRouting.hasDedicatedGroundingVL(hybrid))
        assertNotNull(hybrid.activeGroundingProvider)
        assertEquals(CoordinateMode.NORMALIZED_1000, hybrid.coordinateMode)

        // Mode 2 coordinateMode must delegate to effectiveVisionProvider (grounding provider), not realtime provider.
        val hybridPixelGrounding = hybrid.copy(
            providers = hybrid.providers.map { p ->
                if (p.id == "vl") p.copy(capabilities = p.capabilities.copy(coordinateMode = CoordinateMode.IMAGE_PIXELS))
                else p.copy(capabilities = p.capabilities.copy(coordinateMode = CoordinateMode.NORMALIZED_1000))
            }
        )
        assertEquals(CoordinateMode.IMAGE_PIXELS, hybridPixelGrounding.coordinateMode)
    }

    @Test
    fun rejectsSecretInProfileNameAndSummaryContainsNoSecrets() {
        val bad = ModelProfile(name = "sk-proj-1234567890abcdef")
        var failed = false
        try {
            bad.validated(allowIncomplete = true)
        } catch (_: IllegalArgumentException) {
            failed = true
        }
        assertTrue(failed)

        val summary = ModelProfile(name = "日常方案").toSummary(
            hasPrimaryKey = true,
            hasDedicatedSpeechKey = false,
            hasGroundingKey = false
        )
        assertNull(summary.toString().takeIf { it.contains("sk-") })
        assertTrue(summary.hasPrimaryKey)
    }

    @Test
    fun validatesInferredThinkingAndFixedTemperature() {
        assertEquals(
            ThinkingStyle.ENABLE_THINKING,
            ProviderCapabilities.inferredThinkingStyle("https://dashscope.aliyuncs.com/compatible-mode/v1", "qwen3.5-vl")
        )
        assertEquals(
            ThinkingStyle.THINKING_OBJECT,
            ProviderCapabilities.inferredThinkingStyle("https://ark.cn-beijing.volces.com/api/v3", "doubao-seed-2.0-pro")
        )
        assertEquals(
            ThinkingStyle.REASONING_EFFORT,
            ProviderCapabilities.inferredThinkingStyle("https://api.deepseek.com/v1", "deepseek-v4")
        )
        assertEquals(0.6, ProviderCapabilities.inferredFixedTemperature("kimi-k3-turbo") ?: 0.0, 0.0001)
        assertNull(ProviderCapabilities.inferredFixedTemperature("gpt-4o"))
        assertFalse(ProviderCapabilities.inferredSupportsThinkingDisable("minimax-m4-preview"))
        assertTrue(ProviderCapabilities.inferredSupportsThinkingDisable("deepseek-v4"))

        // Coordinate mode auto-inference & explicit override persistence
        for (pxModel in listOf(
            "deepseek-v4", "DeepSeek-V4.1-Flash", "qwen2.5-vl-7b", "qwen2.5vl:7b",
            "glm-4.5v", "glm-4.6v-flash", "gpt-4.1-mini", "ui-tars-1.5"
        )) {
            assertEquals(
                "Expected IMAGE_PIXELS for $pxModel",
                CoordinateMode.IMAGE_PIXELS,
                ProviderCapabilities.inferredCoordinateMode(pxModel)
            )
            val defaults = ProviderCapabilities.defaults(model = pxModel)
            assertEquals(CoordinateMode.IMAGE_PIXELS, defaults.coordinateMode)
            assertFalse(defaults.coordinateModeOverridden)
        }
        for (normModel in listOf("gpt-4o", "qwen3-vl-plus", "doubao-seed-1-6-vision", "claude-3.7-sonnet")) {
            assertEquals(
                "Expected NORMALIZED_1000 for $normModel",
                CoordinateMode.NORMALIZED_1000,
                ProviderCapabilities.inferredCoordinateMode(normModel)
            )
        }
        val overridden = ProviderCapabilities.defaults(
            baseUrl = "https://api.deepseek.com/v1",
            model = "deepseek-v4",
            coordinateMode = CoordinateMode.NORMALIZED_1000
        )
        assertTrue(overridden.coordinateModeOverridden)
        assertEquals(
            CoordinateMode.NORMALIZED_1000,
            overridden.withInferredDefaults("https://api.deepseek.com/v1", "deepseek-v4").coordinateMode
        )
        val ollamaPreset = com.aircue.android.ui.state.DefaultModelPresets.first { it.id == "local-ollama" }
        assertEquals("IMAGE_PIXELS", ollamaPreset.coordinateMode)
    }

    @Test
    fun createBlankProfileArchivesConfiguredActiveAndAvoidsNameCollisions() {
        val dir = tempFolder.newFolder("blank-profile-store")
        val store = ProfileStore(dir, TestCipher())

        // Initial active profile is blank -> creating blank does NOT archive the empty one.
        val firstBlank = store.createBlankProfile()
        assertEquals("新方案 1", firstBlank.name)
        assertTrue(store.loadSnapshot().otherProfiles.isEmpty())

        // Save a configured profile named "新方案 2" to force collision avoidance.
        val configured = ModelProfile(
            name = "新方案 2",
            providers = listOf(
                ProviderPreset(
                    id = "p1",
                    name = "OpenAI",
                    baseUrl = "https://api.openai.com/v1",
                    apiProtocol = ApiProtocol.CHAT,
                    model = "gpt-4o"
                )
            ),
            activeProviderId = "p1"
        )
        store.saveNewOrUpdateProfile(configured, setActive = true)

        // Pre-seed "新方案 1" in others as well to ensure both collisions are skipped.
        val extra = configured.copy(name = "新方案 1")
        store.saveNewOrUpdateProfile(extra, setActive = false)

        val created = store.createBlankProfile()
        assertEquals("新方案 3", created.name)
        val snap = store.loadSnapshot()
        assertEquals("新方案 3", snap.activeProfile.name)
        assertEquals("", snap.activeProfile.model)
        assertEquals("", snap.activeProfile.activeEndpoint)
        assertTrue("configured active profile must be archived", snap.otherProfiles.any { it.name == "新方案 2" && it.model == "gpt-4o" })
        assertTrue(snap.otherProfiles.any { it.name == "新方案 1" })
    }

    @Test
    fun getSpeechKeyExactNeverFallsBackToPrimaryKey() {
        val dir = tempFolder.newFolder("speech-exact-store")
        val store = ProfileStore(dir, TestCipher())
        val ep = "https://api.openai.com/v1"
        val primary = "sk-primary-only-123456"
        val speech = "sk-speech-only-654321"

        store.putKey(primary, ep)
        // Legacy getSpeechKey falls back to primary.
        assertEquals(SecretReadResult.Found(primary), store.getSpeechKey(ep))
        // Strict getSpeechKeyExact must NOT fall back to primary slot.
        assertEquals(SecretReadResult.NotConfigured, store.getSpeechKeyExact(ep))

        store.putSpeechKey(speech, ep)
        assertEquals(SecretReadResult.Found(speech), store.getSpeechKeyExact(ep))
        store.clearSpeechKey(ep)
        assertEquals(SecretReadResult.NotConfigured, store.getSpeechKeyExact(ep))
        assertEquals(SecretReadResult.Found(primary), store.getKey(ep))
    }

    @Test
    fun normalizeAndSameOriginEnforceStrictHostPortAndSchemeRules() {
        // normalize rejects empty '@', trailing dot, and fragment
        for (bad in listOf(
            "https://@api.openai.com/v1",
            "https://api.openai.com./v1",
            "https://api.openai.com/v1#frag",
            "https://user:pass@api.openai.com/v1",
        )) {
            var failed = false
            try {
                EndpointValidator.normalize(bad)
            } catch (_: IllegalArgumentException) {
                failed = true
            }
            assertTrue("Expected normalize to reject $bad", failed)
        }

        // sameOrigin across https/wss and loopback http/ws
        assertTrue(EndpointValidator.sameOrigin("https://API.OpenAI.com/v1", "wss://api.openai.com:443/v1/realtime?model=gpt-4o"))
        assertTrue(EndpointValidator.sameOrigin("http://127.0.0.1:8080/v1", "ws://127.0.0.1:8080/realtime"))
        assertTrue(EndpointValidator.sameOrigin("http://localhost/v1", "ws://LOCALHOST:80/ws"))
        assertFalse(EndpointValidator.sameOrigin("https://api.openai.com/v1", "https://api.openai.com:8443/v1"))
        assertFalse(EndpointValidator.sameOrigin("https://api.openai.com/v1", "https://api.example.com/v1"))
        assertFalse(EndpointValidator.sameOrigin("https://api.openai.com/v1", "https://api.openai.com./v1"))
        assertFalse(EndpointValidator.sameOrigin("https://@api.openai.com/v1", "https://api.openai.com/v1"))
        assertFalse(EndpointValidator.sameOrigin("https://api.openai.com/v1#x", "https://api.openai.com/v1"))
        assertFalse(EndpointValidator.sameOrigin("http://192.168.1.5:8080/v1", "ws://192.168.1.5:8080/ws"))
        assertFalse(EndpointValidator.sameOrigin("ws://api.openai.com/v1", "wss://api.openai.com/v1"))
    }

    @Test
    fun realtimeProfileWithoutHttpGroundingIsRejectedOnFullValidation() {
        val omniOnly = ModelProfile(
            name = "实时单通道",
            providers = listOf(
                ProviderPreset(
                    id = "rt",
                    name = "Omni",
                    baseUrl = "https://dashscope.aliyuncs.com/compatible-mode/v1",
                    apiProtocol = ApiProtocol.REALTIME,
                    model = "qwen3.8-omni-flash-realtime",
                )
            ),
            activeProviderId = "rt",
        )
        var rejected = false
        try {
            omniOnly.validated(allowIncomplete = false)
        } catch (e: IllegalArgumentException) {
            rejected = e.message.orEmpty().contains("当前预览版暂不支持单通道实时看屏")
        }
        assertTrue("Expected realtime without grounding to be rejected", rejected)

        // Adding a valid HTTP grounding provider allows saving.
        val withGrounding = ModelProfile(
            name = "实时+定位",
            providers = listOf(
                ProviderPreset(
                    id = "vl",
                    name = "VL",
                    baseUrl = "https://api.openai.com/v1",
                    apiProtocol = ApiProtocol.CHAT,
                    model = "gpt-4o",
                ),
                ProviderPreset(
                    id = "rt",
                    name = "Omni",
                    baseUrl = "https://dashscope.aliyuncs.com/compatible-mode/v1",
                    apiProtocol = ApiProtocol.REALTIME,
                    model = "qwen3.8-omni-flash-realtime",
                    groundingProviderId = "vl",
                )
            ),
            activeProviderId = "rt",
        )
        val ok = withGrounding.validated(allowIncomplete = false)
        assertEquals("gpt-4o", ok.effectiveGroundingModel)
    }

    @Test
    fun updateActiveProfilePreventsOverwriteAndGhostRenameAndSupportsKeyValidationAndRollback() {
        val dir = tempFolder.newFolder("update-active-store")
        val store = ProfileStore(dir, TestCipher())
        val pA = ModelProfile(
            name = "A",
            providers = listOf(ProviderPreset(id = "a", name = "A", baseUrl = "https://api.openai.com/v1", model = "gpt-4o")),
            activeProviderId = "a",
        )
        val pB = ModelProfile(
            name = "B",
            providers = listOf(ProviderPreset(id = "b", name = "B", baseUrl = "https://api.deepseek.com/v1", model = "deepseek-v4")),
            activeProviderId = "b",
        )
        store.saveNewOrUpdateProfile(pA, setActive = true)
        store.saveNewOrUpdateProfile(pB, setActive = false)
        val beforeRename = store.loadSnapshot()

        // A -> B must throw and NOT overwrite B.
        var collide = false
        try {
            store.updateActiveProfile(pA.copy(name = "B"))
        } catch (_: IllegalArgumentException) {
            collide = true
        }
        assertTrue("Expected rename A -> B collision failure", collide)
        assertEquals("A", store.loadSnapshot().activeProfile.name)
        assertEquals(listOf("B"), store.loadSnapshot().otherProfiles.map { it.name })

        // A -> C renames in place without leaving ghost A.
        store.updateActiveProfile(pA.copy(name = "C"))
        assertEquals("C", store.loadSnapshot().activeProfile.name)
        assertEquals(listOf("B"), store.loadSnapshot().otherProfiles.map { it.name })

        // Rollback restores prior snapshot cleanly on disk and memory.
        store.restoreSnapshot(beforeRename)
        val reloaded = ProfileStore(dir, TestCipher()).loadSnapshot()
        assertEquals("A", reloaded.activeProfile.name)
        assertEquals(listOf("B"), reloaded.otherProfiles.map { it.name })

        // validateKeyFormat has zero side effects and rejects whitespace/empty.
        store.validateKeyFormat("sk-valid-key-123456")
        var badKey = false
        try {
            store.validateKeyFormat("bad key with space")
        } catch (_: IllegalArgumentException) {
            badKey = true
        }
        assertTrue(badKey)
    }

    @Test
    fun realtimeWithHttpGroundingStaysRealtimePlusVisionAndDoesNotCollapseToOmniShared() {
        val hybrid = ModelProfile(
            name = "同端点实时+HTTP定位",
            providers = listOf(
                ProviderPreset(
                    id = "vl",
                    name = "VL",
                    baseUrl = "https://api.openai.com/v1",
                    apiProtocol = ApiProtocol.CHAT,
                    model = "gpt-4o",
                ),
                ProviderPreset(
                    id = "rt",
                    name = "RT",
                    baseUrl = "https://api.openai.com/v1",
                    apiProtocol = ApiProtocol.REALTIME,
                    model = "gpt-4o-realtime-preview",
                    groundingProviderId = "vl",
                ),
            ),
            activeProviderId = "rt",
            useRealtimeVoiceChannel = true,
            speechModel = "gpt-4o-realtime-preview",
        )
        assertEquals(CompositionMode.REALTIME_PLUS_VISION, hybrid.compositionMode)
    }

    @Test
    fun credentialSnapshotRollbackAndCopyOnWritePreventDirtyMemoryOnWriteFailure() {
        val dir = tempFolder.newFolder("cow-vault")
        val cipher = TestCipher()
        val store = ProfileStore(dir, cipher)
        val ep = "https://api.openai.com/v1"
        val origKey = "sk-orig-key-123456"
        val nextKey = "sk-next-key-654321"

        store.putKey(origKey, ep)
        val backup = store.snapshotEncryptedCredentials()
        assertFalse("backup must contain ciphertext only", backup.values.any { it.contains(origKey) })

        store.putKey(nextKey, ep)
        assertEquals(SecretReadResult.Found(nextKey), store.getKey(ep))

        store.restoreEncryptedCredentials(backup)
        assertEquals(SecretReadResult.Found(origKey), store.getKey(ep))
        assertEquals(SecretReadResult.Found(origKey), ProfileStore(dir, cipher).getKey(ep))

        // Replace credentials file with a symlink to force writeAtomic IO failure -> memory cache MUST remain clean!
        val credsFile = java.io.File(dir, ProfileStore.CREDENTIALS_FILE_NAME)
        val target = java.io.File(tempFolder.root, "dummy-target").apply { writeText("x") }
        val symlinkCreated = try {
            credsFile.delete()
            java.nio.file.Files.createSymbolicLink(credsFile.toPath(), target.toPath())
            true
        } catch (_: UnsupportedOperationException) {
            false
        }
        if (symlinkCreated) {
            var failed = false
            try {
                store.putKey("sk-must-not-stick-123456", ep)
            } catch (_: SecretStorageException) {
                failed = true
            }
            assertTrue("expected symlink write failure", failed)
            assertEquals("in-memory key cache must remain clean after failed write", SecretReadResult.Found(origKey), store.getKey(ep))
            var clearFailed = false
            try {
                store.clearKey(ep)
            } catch (_: SecretStorageException) {
                clearFailed = true
            }
            assertTrue("expected symlink clear failure", clearFailed)
            assertEquals("in-memory key cache must remain intact after failed clear", SecretReadResult.Found(origKey), store.getKey(ep))
        }
    }

    @Test
    fun phase1DefaultsAreMutedWithTunedPortraitPaceAndAmbientIgnoredRule() {
        assertFalse(ModelProfile(name = "默认").speakWhileExecuting)
        assertFalse(com.aircue.android.engine.ModelConfigUiState().speakWhileExecuting)
        assertEquals("balanced", com.aircue.android.engine.ModelConfigUiState().pace)
        assertEquals(1120, Pace.FAST.imageLimit)
        assertEquals(70, Pace.FAST.jpegQuality)
        assertEquals(1280, Pace.BALANCED.imageLimit)
        assertEquals(72, Pace.BALANCED.jpegQuality)
        assertEquals(1568, Pace.PRECISE.imageLimit)
        assertEquals(80, Pace.PRECISE.jpegQuality)

        val sys = ModelPromptBuilder.buildImmutableSystemPrompt(
            guideMode = false,
            useTools = true,
            withElements = true,
            speakWhileExecuting = false,
            coordinateMode = CoordinateMode.NORMALIZED_1000,
        )
        assertTrue(sys.contains("ambient_ignored"))
        val tools = ModelPromptBuilder.deterministicToolsString(
            apiProtocol = ApiProtocol.CHAT,
            guideMode = false,
            withElements = true,
            siteEvidence = false,
            coordinateMode = CoordinateMode.NORMALIZED_1000,
        )
        assertTrue(tools.contains("外放/杂音/自言自语"))
    }

    @Test
    fun validatedEnforcesSiwcOfficialHostClearsExtrasPreservesThinkingNoneAndRejectsRealtimeSystem() {
        val badSub = ModelProfile(
            name = "非法订阅地址",
            providers = listOf(
                ProviderPreset(
                    id = "sub",
                    name = "GPT 订阅",
                    baseUrl = "https://evil.example/v1",
                    apiProtocol = ApiProtocol.RESPONSES,
                    model = "gpt-6.1-terra",
                    authMode = ProviderAuthMode.CHATGPT_SUBSCRIPTION,
                )
            ),
            activeProviderId = "sub",
        )
        var rejectedBadHost = false
        try {
            badSub.validated(allowIncomplete = false)
        } catch (_: IllegalArgumentException) {
            rejectedBadHost = true
        }
        assertTrue("SIWC non-official baseUrl must throw", rejectedBadHost)

        val dirtySub = ModelProfile(
            name = "订阅清理",
            providers = listOf(
                ProviderPreset(id = "vl", name = "VL", baseUrl = "https://api.openai.com/v1", model = "gpt-4o"),
                ProviderPreset(
                    id = "sub",
                    name = "GPT 订阅",
                    baseUrl = ChatGptSubscriptionManager.RESOURCE,
                    apiProtocol = ApiProtocol.CHAT,
                    model = "gpt-6.1-terra",
                    authMode = ProviderAuthMode.CHATGPT_SUBSCRIPTION,
                    groundingProviderId = "vl",
                    realtimeUrlOverride = "wss://api.openai.com/v1/realtime",
                    visionWebSocketUrl = "wss://api.openai.com/v1/realtime",
                    capabilities = ProviderCapabilities(thinkingParameterStyle = ThinkingStyle.NONE),
                ),
            ),
            activeProviderId = "sub",
            useRealtimeVoiceChannel = true,
            allowRealtimeScreen = true,
        )
        val cleaned = dirtySub.validated(allowIncomplete = false)
        assertEquals(ApiProtocol.RESPONSES, cleaned.apiProtocol)
        assertNull(cleaned.activeProvider.groundingProviderId)
        assertNull(cleaned.activeProvider.realtimeUrlOverride)
        assertNull(cleaned.activeProvider.visionWebSocketUrl)
        assertFalse(cleaned.useRealtimeVoiceChannel)
        assertEquals(ThinkingStyle.NONE, cleaned.activeProvider.capabilities.thinkingParameterStyle)
        assertFalse(LiveModelRouting.sharedVoice(cleaned))
        assertFalse(LiveModelRouting.canWarm(cleaned))
        assertFalse(LiveModelRouting.hasDedicatedGroundingVL(cleaned))

        val badRtSystem = ModelProfile(
            name = "实时配系统听写",
            providers = listOf(
                ProviderPreset(id = "vl", name = "VL", baseUrl = "https://api.openai.com/v1", model = "gpt-4o")
            ),
            activeProviderId = "vl",
            recognition = SpeechSource.SYSTEM,
            useRealtimeVoiceChannel = true,
            speechModel = "gpt-4o-realtime-preview",
        )
        var rejectedRtSystem = false
        try {
            badRtSystem.validated(allowIncomplete = false)
        } catch (_: IllegalArgumentException) {
            rejectedRtSystem = true
        }
        assertTrue("useRealtimeVoiceChannel=true with SYSTEM recognition must throw", rejectedRtSystem)
    }

    @Test
    fun profileStoreProtectsCorruptCredentialsOnRollbackAndPreservesExplicitNullFixedTemperature() {
        val dir = tempFolder.newFolder("corrupt-rollback-store")
        val credsFile = java.io.File(dir, ProfileStore.CREDENTIALS_FILE_NAME)
        val corruptText = "{corrupt-do-not-overwrite"
        credsFile.writeText(corruptText)
        val store = ProfileStore(dir, TestCipher())
        assertTrue(store.isCredentialsCorrupt())
        assertNull(store.snapshotEncryptedCredentialsOrNull())
        val legacyBackup = store.snapshotEncryptedCredentials()
        store.restoreEncryptedCredentials(legacyBackup)
        store.restoreEncryptedCredentialsIfNotNull(null)
        assertEquals("corrupt credentials file must never be overwritten with {}", corruptText, credsFile.readText())

        val nullTempJson = """
            {
              "version": 1,
              "activeProfile": {
                "name": "空温度",
                "providers": [
                  {
                    "id": "k",
                    "name": "Kimi",
                    "baseUrl": "https://api.moonshot.cn/v1",
                    "apiProtocol": "chat_completions",
                    "model": "kimi-k3-turbo",
                    "capabilities": {
                      "fixedTemperature": null
                    }
                  }
                ],
                "activeProviderId": "k"
              },
              "otherProfiles": []
            }
        """.trimIndent()
        java.io.File(dir, ProfileStore.PROFILES_FILE_NAME).writeText(nullTempJson)
        val reloaded = ProfileStore(dir, TestCipher()).loadSnapshot().activeProfile.activeProvider
        assertNull("explicit fixedTemperature: null must stay null", reloaded.capabilities.fixedTemperature)
    }
}
