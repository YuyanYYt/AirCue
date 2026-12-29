package com.aircue.android.model

import com.aircue.android.engine.DiagnosticsUiState
import com.aircue.android.engine.EngineUiController
import com.aircue.android.engine.HomeUiState
import com.aircue.android.engine.ModelConfigUiState
import com.aircue.android.engine.PermissionAction
import com.aircue.android.engine.PermissionHealthState
import com.aircue.android.engine.ProfileEditDraft
import com.aircue.android.engine.SafetyConfirmCardUi
import com.aircue.android.engine.SteeringPillState
import com.aircue.android.ui.state.speechProtocolTitle
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File
import java.nio.charset.StandardCharsets

class ProtocolConfigRoundTripTest {

    @get:Rule
    val tempFolder = TemporaryFolder()

    private class UnusedCipher : SecretCipher {
        override fun encrypt(plaintext: ByteArray, aad: ByteArray): EncryptedBlob =
            error("Unexpected encrypt in protocol metadata round-trip test")

        override fun decrypt(blob: EncryptedBlob, aad: ByteArray): ByteArray =
            error("Unexpected decrypt in protocol metadata round-trip test")
    }

    @Test
    fun customSpeechProtocolParsesCanonicalAndLegacyAliases() {
        assertEquals("openai_audio", CustomSpeechProtocol.OPENAI_AUDIO.wireName)
        assertEquals("realtime_ws", CustomSpeechProtocol.REALTIME_WS.wireName)
        assertEquals("webrtc_realtime", CustomSpeechProtocol.WEBRTC_REALTIME.wireName)

        assertEquals(CustomSpeechProtocol.OPENAI_AUDIO, CustomSpeechProtocol.fromWireName("openai_audio"))
        assertEquals(CustomSpeechProtocol.OPENAI_AUDIO, CustomSpeechProtocol.fromWireName("http"))
        assertEquals(CustomSpeechProtocol.OPENAI_AUDIO, CustomSpeechProtocol.fromWireName(" HTTP "))

        assertEquals(CustomSpeechProtocol.REALTIME_WS, CustomSpeechProtocol.fromWireName("realtime_ws"))
        assertEquals(CustomSpeechProtocol.REALTIME_WS, CustomSpeechProtocol.fromWireName("REALTIME_WS"))

        assertEquals(CustomSpeechProtocol.WEBRTC_REALTIME, CustomSpeechProtocol.fromWireName("webrtc_realtime"))
        assertEquals(CustomSpeechProtocol.WEBRTC_REALTIME, CustomSpeechProtocol.fromWireName("webrtc"))
        assertEquals(CustomSpeechProtocol.WEBRTC_REALTIME, CustomSpeechProtocol.fromWireName(" WebRTC "))

        assertEquals(CustomSpeechProtocol.OPENAI_AUDIO, CustomSpeechProtocol.fromWireName(null))
        assertEquals(CustomSpeechProtocol.OPENAI_AUDIO, CustomSpeechProtocol.fromWireName("unknown_proto"))
    }

    @Test
    fun speechProtocolTitleMapsAllFourProtocolsAliasesAndRejectsUnknown() {
        assertEquals("系统听写", speechProtocolTitle("system"))
        assertEquals("系统听写", speechProtocolTitle(" SYSTEM "))
        assertEquals("HTTP 分段", speechProtocolTitle("openai_audio"))
        assertEquals("HTTP 分段", speechProtocolTitle("http"))
        assertEquals("Realtime WS", speechProtocolTitle("realtime_ws"))
        assertEquals("WebRTC（未接入）", speechProtocolTitle("webrtc_realtime"))
        assertEquals("WebRTC（未接入）", speechProtocolTitle("webrtc"))

        assertEquals("未识别协议", speechProtocolTitle(""))
        assertEquals("未识别协议", speechProtocolTitle("grpc"))
        assertEquals("未识别协议", speechProtocolTitle("mystery"))
    }

    @Test
    fun profileStoreRoundTripsAllFourSpeechProtocolsAndLongTermMemoryDefault() {
        val cases = listOf(
            Triple("方案-系统听写", SpeechSource.SYSTEM, CustomSpeechProtocol.OPENAI_AUDIO),
            Triple("方案-HTTP分段", SpeechSource.CUSTOM, CustomSpeechProtocol.OPENAI_AUDIO),
            Triple("方案-RealtimeWS", SpeechSource.CUSTOM, CustomSpeechProtocol.REALTIME_WS),
            Triple("方案-WebRTC", SpeechSource.CUSTOM, CustomSpeechProtocol.WEBRTC_REALTIME),
        )

        cases.forEachIndexed { idx, (name, source, protocol) ->
            val dir = tempFolder.newFolder("roundtrip-$idx")
            val writer = ProfileStore(dir, UnusedCipher())
            val saved = writer.saveActiveProfile(
                ModelProfile(
                    name = name,
                    recognition = source,
                    customSpeechProtocol = protocol,
                )
            )
            assertEquals(source, saved.recognition)
            assertEquals(protocol, saved.customSpeechProtocol)
            assertTrue(saved.longTermMemoryEnabled)

            val jsonText = File(dir, "profiles.json").readText(StandardCharsets.UTF_8)
            assertTrue(jsonText.contains("\"customSpeechProtocol\":\"${protocol.wireName}\""))
            assertTrue(jsonText.contains("\"recognition\":\"${source.wireName}\""))

            val reader = ProfileStore(dir, UnusedCipher())
            val loaded = reader.loadSnapshot().activeProfile
            assertEquals(name, loaded.name)
            assertEquals(source, loaded.recognition)
            assertEquals(protocol, loaded.customSpeechProtocol)
            assertTrue(loaded.longTermMemoryEnabled)

            val uiWireName = if (loaded.recognition == SpeechSource.SYSTEM) "system" else loaded.customSpeechProtocol.wireName
            val expectedTitle = when (uiWireName) {
                "system" -> "系统听写"
                "openai_audio" -> "HTTP 分段"
                "realtime_ws" -> "Realtime WS"
                "webrtc_realtime" -> "WebRTC（未接入）"
                else -> error("Unexpected wireName: $uiWireName")
            }
            assertEquals(expectedTitle, speechProtocolTitle(uiWireName))
            assertFalse(speechProtocolTitle(uiWireName) == "未识别协议")
        }
    }

    @Test
    fun profileStoreDecodesLegacyHttpAndWebrtcAliasesAndRewritesCanonicalWireNames() {
        val aliases = listOf(
            "http" to CustomSpeechProtocol.OPENAI_AUDIO,
            "webrtc" to CustomSpeechProtocol.WEBRTC_REALTIME,
        )

        aliases.forEachIndexed { idx, (legacyWireName, expectedEnum) ->
            val dir = tempFolder.newFolder("legacy-$idx")
            val profilesJson = """
                {
                  "version": 1,
                  "activeProfile": {
                    "name": "旧版方案-$legacyWireName",
                    "providers": [
                      {
                        "id": "manual-default",
                        "name": "自定义模型接口",
                        "baseUrl": "",
                        "apiProtocol": "chat_completions",
                        "model": "",
                        "fallbackModel": "",
                        "useToolCalls": true,
                        "thinking": "off",
                        "builtIn": false
                      }
                    ],
                    "activeProviderId": "manual-default",
                    "recognition": "custom",
                    "customSpeechProtocol": "$legacyWireName"
                  },
                  "otherProfiles": []
                }
            """.trimIndent()
            File(dir, "profiles.json").writeText(profilesJson, StandardCharsets.UTF_8)

            val store = ProfileStore(dir, UnusedCipher())
            val loaded = store.loadSnapshot().activeProfile
            assertEquals(SpeechSource.CUSTOM, loaded.recognition)
            assertEquals(expectedEnum, loaded.customSpeechProtocol)

            store.saveActiveProfile(loaded)
            val rewritten = File(dir, "profiles.json").readText(StandardCharsets.UTF_8)
            assertTrue(rewritten.contains("\"customSpeechProtocol\":\"${expectedEnum.wireName}\""))
            assertFalse(rewritten.contains("\"customSpeechProtocol\":\"$legacyWireName\""))
        }
    }

    @Test
    fun engineUiControllerProvidesBackwardsCompatibleDefaultOnClearDiskLogs() {
        val stub = object : EngineUiController {
            override val homeState: StateFlow<HomeUiState> = MutableStateFlow(HomeUiState())
            override val permissionsState: StateFlow<PermissionHealthState> = MutableStateFlow(PermissionHealthState())
            override val modelConfigState: StateFlow<ModelConfigUiState> = MutableStateFlow(ModelConfigUiState())
            override val diagnosticsState: StateFlow<DiagnosticsUiState> = MutableStateFlow(DiagnosticsUiState())
            override val steeringPillState: StateFlow<SteeringPillState> = MutableStateFlow(SteeringPillState())
            override val pendingConfirm: StateFlow<SafetyConfirmCardUi?> = MutableStateFlow(null)

            override fun onToggleListening() {}
            override fun onEmergencyStop() {}
            override fun onSubmitTextInstruction(text: String) {}
            override fun onSetGuideMode(enabled: Boolean) {}
            override fun onSetOverlayEnabled(enabled: Boolean) {}
            override fun onSetMuted(muted: Boolean) {}
            override fun onClearAnnotations() {}
            override fun onSwitchProfile(name: String) {}
            override fun onSetPillTextInputActive(active: Boolean) {}
            override fun onDismissFlash() {}
            override fun onConfirmDecision(cardId: String, approved: Boolean) {}
            override fun onPermissionAction(action: PermissionAction) {}
            override fun onRefreshPermissions() {}
            override fun onSaveProfile(draft: ProfileEditDraft) {}
            override fun onCreateBlankProfile() {}
            override fun onDuplicateActiveProfile() {}
            override fun onDeleteProfile(name: String) {}
            override fun onToggleCoordinateMode(coordinateMode: String) {}
            override fun onRunCalibrationTest() {}
            override fun onReportCalibrationFeedback(offsetSuspected: Boolean) {}
            override fun onAddMemory(content: String) {}
            override fun onDeleteMemory(id: String) {}
            override fun onClearMemories() {}
            override fun onCopyDiagnosticsLogs() {}
            override fun onClearDiagnosticsLogs() {}
        }

        // Must compile and execute cleanly without overriding onClearDiskLogs()
        stub.onClearDiskLogs()
    }

    @Test
    fun configUiStateAndProfileEditDraftSupportMemoryAndSpeechFeedbackDefaults() {
        val defaultState = ModelConfigUiState()
        assertTrue(defaultState.longTermMemoryEnabled)
        assertFalse(defaultState.speakWhileExecuting)
        assertEquals("balanced", defaultState.pace)

        val disabledState = ModelConfigUiState(
            longTermMemoryEnabled = false,
            speakWhileExecuting = false
        )
        assertFalse(disabledState.longTermMemoryEnabled)
        assertFalse(disabledState.speakWhileExecuting)

        // Legacy call omitting new trailing parameters must stay source-compatible.
        val legacyDraft = ProfileEditDraft(
            name = "兼容方案",
            modeId = "asr_plus_vision",
            primaryEndpoint = "https://api.openai.com/v1",
            primaryModel = "gpt-4o-mini",
            primaryProtocol = "chat_completions",
            speechEndpoint = "",
            speechModel = "",
            speechProtocol = "system",
            groundingEndpoint = "",
            groundingModel = "",
            coordinateMode = "NORMALIZED_1000",
            thinkingMode = "off",
            dualBrainEnabled = false,
            strictMode = false,
            controlledPasteEnabled = false,
            experimentalHardwareAec = false,
            allowRealtimeScreen = false
        )
        assertTrue(legacyDraft.longTermMemoryEnabled)
        assertFalse(legacyDraft.speakWhileExecuting)
        assertEquals("balanced", legacyDraft.pace)

        val explicitDraft = legacyDraft.copy(
            longTermMemoryEnabled = false,
            speakWhileExecuting = false
        )
        assertFalse(explicitDraft.longTermMemoryEnabled)
        assertFalse(explicitDraft.speakWhileExecuting)

        val dir = tempFolder.newFolder("flags-roundtrip")
        val writer = ProfileStore(dir, UnusedCipher())
        writer.saveActiveProfile(
            ModelProfile(
                name = "偏好关闭方案",
                longTermMemoryEnabled = false,
                speakWhileExecuting = false
            )
        )
        val loaded = ProfileStore(dir, UnusedCipher()).loadSnapshot().activeProfile
        assertFalse(loaded.longTermMemoryEnabled)
        assertFalse(loaded.speakWhileExecuting)
    }

    @Test(expected = IllegalArgumentException::class)
    fun omniSharedWithoutDedicatedHttpGroundingIsRejectedByValidated() {
        val omni = ModelProfile(
            name = "共用实时方案",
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
            useRealtimeVoiceChannel = true,
            allowRealtimeScreen = true
        )
        assertEquals(CompositionMode.OMNI_SHARED, omni.compositionMode)
        omni.validated(allowIncomplete = false)
    }

    @Test
    fun profileStoreTreatsNullCoordinateModeOverriddenAsAbsent() {
        val dir = tempFolder.newFolder("null-override")
        val profilesJson = """
            {
              "version": 1,
              "activeProfile": {
                "name": "空覆写兼容方案",
                "providers": [
                  {
                    "id": "p",
                    "name": "Custom",
                    "baseUrl": "https://api.example.com/v1",
                    "apiProtocol": "chat_completions",
                    "model": "gpt-4o-mini",
                    "fallbackModel": "",
                    "useToolCalls": true,
                    "thinking": "off",
                    "builtIn": false,
                    "capabilities": {
                      "coordinateMode": "IMAGE_PIXELS",
                      "coordinateModeOverridden": null
                    }
                  }
                ],
                "activeProviderId": "p"
              },
              "otherProfiles": []
            }
        """.trimIndent()
        File(dir, "profiles.json").writeText(profilesJson, StandardCharsets.UTF_8)

        val loaded = ProfileStore(dir, UnusedCipher()).loadSnapshot().activeProfile.activeProvider
        assertEquals(com.aircue.android.safety.CoordinateMode.IMAGE_PIXELS, loaded.capabilities.coordinateMode)
        assertTrue(loaded.capabilities.coordinateModeOverridden)
    }
}
