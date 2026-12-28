package com.aircue.android.model

import com.aircue.android.safety.CoordinateMode
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class EndpointAndProfileTest {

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
    }
}
