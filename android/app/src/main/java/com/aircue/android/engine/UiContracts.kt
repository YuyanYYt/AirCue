package com.aircue.android.engine

import kotlinx.coroutines.flow.StateFlow

/**
 * Pure Kotlin UI state & controller contracts shared across `engine/`, `service/`, and `ui/`.
 *
 * Security invariants (RFC-v2):
 * - Zero `android.*` imports so state reducers stay pure-JVM testable.
 * - ZERO plaintext API key fields anywhere in [ModelConfigUiState] or [ProfileSummaryUi];
 *   API keys only cross the boundary as write-only callback parameters.
 */

enum class SessionPhase(val displayLabel: String) {
    IDLE("准备就绪"),
    LISTENING("正在聆听"),
    THINKING("规划中"),
    EXECUTING("执行中"),
    REFLECTING("反思校准中"),
    EMERGENCY_STOP("已急停"),
    BLOCKED("隐私拦截")
}

enum class PrivacyLevel {
    NONE,
    PRIVACY_PAUSE_AMBER,
    HARD_BLOCK_RED
}

enum class CalibrationTestState {
    IDLE,
    RUNNING,
    PASSED,
    OFFSET_SUSPECTED,
    FAILED
}

enum class PermissionAction {
    OPEN_ACCESSIBILITY,
    REQUEST_MICROPHONE,
    REQUEST_NOTIFICATIONS,
    OPEN_OVERLAY_SETTINGS,
    REQUEST_MEDIA_PROJECTION,
    OPEN_BATTERY_OPTIMIZATION,
    OPEN_APP_DETAILS_RESTRICTED,
    OPEN_OEM_AUTOSTART,
    OPEN_OEM_BACKGROUND_POPUP
}

data class PermissionHealthState(
    val accessibilitySettingOn: Boolean = false,
    val accessibilityConnected: Boolean = false,
    val accessibilityZombie: Boolean = false,
    val microphoneGranted: Boolean = false,
    val notificationsGranted: Boolean = false,
    val overlayGranted: Boolean = false,
    val overlayUsingFallback: Boolean = false,
    val mediaProjectionActive: Boolean = false,
    val batteryOptimizationIgnored: Boolean = false,
    val showRestrictedSettingsGuide: Boolean = false,
    val deviceBrand: String = "",
    val harmonyNextUnsupported: Boolean = false,
    val micPreemptedWarning: Boolean = false,
    val fgsStartFailureReason: String? = null
)

data class LastActionSummaryUi(
    val description: String = "",
    val path: String = "",
    val succeeded: Boolean = true,
    val latencyMs: Long = 0L,
    val timestampMs: Long = 0L
)

data class ProfileSummaryUi(
    val name: String,
    val modeId: String,            // "omni_shared" | "realtime_plus_vision" | "asr_plus_vision"
    val speechModel: String,
    val visionModel: String,
    val coordinateMode: String,    // "NORMALIZED_1000" | "IMAGE_PIXELS"
    val isActive: Boolean,
    val hasSavedPrimaryKey: Boolean,
    val hasDedicatedSpeechKey: Boolean,
    val sharesPrimaryKey: Boolean
)

data class MemoryEntryUi(
    val id: String,
    val content: String,
    val updatedAtMs: Long
)

data class SavedProviderUi(
    val id: String,
    val name: String,
    val authMode: String,
    val endpoint: String,
    val model: String,
    val protocol: String,
    val coordinateMode: String,
    val thinkingMode: String,
    val isActive: Boolean,
    val hasSavedKey: Boolean
)

data class ModelConfigUiState(
    val profiles: List<ProfileSummaryUi> = emptyList(),
    val activeProfileName: String = "",
    val modeId: String = "asr_plus_vision",
    val primaryEndpoint: String = "",
    val primaryModel: String = "",
    val speechEndpoint: String = "",
    val speechModel: String = "",
    val speechProtocol: String = "realtime_ws", // "system" | "openai_audio" | "realtime_ws" | "webrtc_realtime" (legacy aliases: "http", "webrtc")
    val primaryProtocol: String = "chat_completions", // "chat_completions" | "responses" | "realtime_stream"
    val groundingEndpoint: String = "",
    val groundingModel: String = "",
    val coordinateMode: String = "NORMALIZED_1000", // "NORMALIZED_1000" | "IMAGE_PIXELS"
    val thinkingMode: String = "off",               // "off" | "low" | "medium" | "high" | "providerDefault"
    val dualBrainEnabled: Boolean = true,
    val strictMode: Boolean = false,
    val controlledPasteEnabled: Boolean = false,
    val experimentalHardwareAec: Boolean = false,
    val allowRealtimeScreen: Boolean = false,
    val hasSavedPrimaryKey: Boolean = false,
    val hasDedicatedSpeechKey: Boolean = false,
    val sharesPrimaryKey: Boolean = true,
    val keyInvalidatedWarning: String? = null,
    val audioRouteLabel: String = "P2 外放半双工",
    val calibrationState: CalibrationTestState = CalibrationTestState.IDLE,
    val calibrationMessage: String = "",
    val memories: List<MemoryEntryUi> = emptyList(),
    val saveError: String? = null,
    val saveSuccess: String? = null,
    val longTermMemoryEnabled: Boolean = true,
    val speakWhileExecuting: Boolean = false,
    val pace: String = "balanced",
    val authMode: String = "api_key",
    val chatGptSignedIn: Boolean = false,
    val chatGptHasDirectScope: Boolean = false,
    val chatGptEmail: String = "",
    val chatGptIsAuthenticating: Boolean = false,
    val chatGptStoppedReason: String? = null,
    val chatGptAvailableModels: List<String> = emptyList(),
    val chatGptModelsError: String? = null,
    val chatGptActionError: String? = null,
    val savedProviders: List<SavedProviderUi> = emptyList(),
    val activeProviderId: String = ""
)

data class SafetyConfirmCardUi(
    val cardId: String,
    val title: String,
    val detail: String,
    val reason: String,
    val appName: String,
    val riskLevel: String,          // "LOW" | "MEDIUM" | "HIGH"
    val actionKind: String,
    val isHardBlock: Boolean = false,
    val coordinateHint: String? = null,
    val thumbnailJpeg: ByteArray? = null
) {
    override fun equals(other: Any?): Boolean {
        if (this === other) return true
        if (other !is SafetyConfirmCardUi) return false
        if (cardId != other.cardId || title != other.title || detail != other.detail ||
            reason != other.reason || appName != other.appName || riskLevel != other.riskLevel ||
            actionKind != other.actionKind || isHardBlock != other.isHardBlock ||
            coordinateHint != other.coordinateHint
        ) return false
        if (thumbnailJpeg == null != (other.thumbnailJpeg == null)) return false
        return thumbnailJpeg == null || other.thumbnailJpeg == null || thumbnailJpeg.contentEquals(other.thumbnailJpeg)
    }
    override fun hashCode(): Int {
        var r = cardId.hashCode()
        r = 31 * r + title.hashCode()
        r = 31 * r + detail.hashCode()
        r = 31 * r + reason.hashCode()
        r = 31 * r + appName.hashCode()
        r = 31 * r + riskLevel.hashCode()
        r = 31 * r + actionKind.hashCode()
        r = 31 * r + isHardBlock.hashCode()
        r = 31 * r + (coordinateHint?.hashCode() ?: 0)
        r = 31 * r + (thumbnailJpeg?.contentHashCode() ?: 0)
        return r
    }
}

/**
 * Pure Kotlin immutable state rendered by both Compose UI and native OverlayManager `SteeringPill`.
 */
data class SteeringPillState(
    val visible: Boolean = false,
    val phase: SessionPhase = SessionPhase.IDLE,
    val heardPartial: String = "",
    val bubbleReply: String = "",
    val micLevel: Float = 0f,
    val privacyLevel: PrivacyLevel = PrivacyLevel.NONE,
    val privacyBadge: String = "",
    val guideMode: Boolean = false,
    val isMuted: Boolean = false,
    val isTextInputActive: Boolean = false,
    val micPreemptedWarning: Boolean = false,
    val audioRouteLabel: String = "P2 外放半双工",
    val lastLatencyMs: Long = 0L,
    val pendingConfirm: SafetyConfirmCardUi? = null
)

data class HomeUiState(
    val sessionPhase: SessionPhase = SessionPhase.IDLE,
    val isListening: Boolean = false,
    val heardPartial: String = "",
    val bubbleReply: String = "",
    val activeProfileSummary: ProfileSummaryUi? = null,
    val profiles: List<ProfileSummaryUi> = emptyList(),
    val guideMode: Boolean = false,
    val overlayEnabled: Boolean = true,
    val isMuted: Boolean = false,
    val activeAnnotationsCount: Int = 0,
    val lastActionSummary: LastActionSummaryUi? = null,
    val permissions: PermissionHealthState = PermissionHealthState(),
    val privacyLevel: PrivacyLevel = PrivacyLevel.NONE,
    val privacyBadge: String = "",
    val flashMessage: String = ""
)

data class StageLatencyUi(
    val stage: String,
    val p50Ms: Long,
    val p90Ms: Long,
    val count: Int
)

data class RiskBlockUi(
    val timestampMs: Long,
    val ruleName: String,
    val riskLevel: String,
    val redactedApp: String,
    val actionKind: String
)

data class DiagnosticsUiState(
    val stageStats: List<StageLatencyUi> = emptyList(),
    val visualTokens: Long = 0L,
    val voiceTokens: Long = 0L,
    val cachedTokens: Long = 0L,
    val usageAvailable: Boolean = false,
    /** Ratio in `[0.0, 1.0]` matching `BenchmarkReport`; UI MUST gate display on [usageAvailable]. */
    val cacheHitRate: Double = 0.0,
    val kvResetCount: Int = 0,
    val frameDeltaIntervalMs: Long = 0L,
    val activeCaptureSource: String = "none",
    val lastExitReason: String = "",
    val droppedLogCount: Long = 0L,
    val recentLogs: List<String> = emptyList(),
    val recentRiskBlocks: List<RiskBlockUi> = emptyList()
)

data class ProfileEditDraft(
    val name: String,
    val modeId: String,
    val primaryEndpoint: String,
    val primaryModel: String,
    val primaryProtocol: String,
    val speechEndpoint: String,
    val speechModel: String,
    val speechProtocol: String,
    val groundingEndpoint: String,
    val groundingModel: String,
    val coordinateMode: String,
    val thinkingMode: String,
    val dualBrainEnabled: Boolean,
    val strictMode: Boolean,
    val controlledPasteEnabled: Boolean,
    val experimentalHardwareAec: Boolean,
    val allowRealtimeScreen: Boolean,
    /** Write-only API key inputs; null/empty leaves existing encrypted key untouched. */
    val newPrimaryApiKey: String? = null,
    val newSpeechApiKey: String? = null,
    val clearPrimaryApiKey: Boolean = false,
    val clearSpeechApiKey: Boolean = false,
    val longTermMemoryEnabled: Boolean = true,
    val speakWhileExecuting: Boolean = false,
    val pace: String = "balanced",
    val authMode: String = "api_key",
    val selectedProviderId: String? = null
)

/**
 * Single façade consumed by Jetpack Compose `ui/` and `OverlayManager`.
 * Guarantees `ui/` never touches network, filesystem, `model/`, or Android system services directly.
 */
interface EngineUiController {
    val homeState: StateFlow<HomeUiState>
    val permissionsState: StateFlow<PermissionHealthState>
    val modelConfigState: StateFlow<ModelConfigUiState>
    val diagnosticsState: StateFlow<DiagnosticsUiState>
    val steeringPillState: StateFlow<SteeringPillState>
    val pendingConfirm: StateFlow<SafetyConfirmCardUi?>

    // Home / Live session controls
    fun onToggleListening()
    fun onEmergencyStop()
    fun onSubmitTextInstruction(text: String)
    fun onSetGuideMode(enabled: Boolean)
    fun onSetOverlayEnabled(enabled: Boolean)
    fun onSetMuted(muted: Boolean)
    fun onClearAnnotations()
    fun onSwitchProfile(name: String)
    fun onSetPillTextInputActive(active: Boolean)
    fun onDismissFlash()

    // Safety confirmation
    fun onConfirmDecision(cardId: String, approved: Boolean)

    // Permissions
    fun onPermissionAction(action: PermissionAction)
    fun onRefreshPermissions()

    // Model configuration & calibration
    fun onSaveProfile(draft: ProfileEditDraft)
    fun onCreateBlankProfile()
    fun onDuplicateActiveProfile()
    fun onDeleteProfile(name: String)
    fun onToggleCoordinateMode(coordinateMode: String)
    fun onSelectProvider(providerId: String) {}
    fun onMigrateArkSpeechToOfficial() {}
    fun onLoginChatGptSubscription(fresh: Boolean = false) {}
    fun onCancelChatGptLogin() {}
    fun onLogoutChatGptSubscription() {}
    fun onRefreshChatGptModels() {}
    fun onRunCalibrationTest()
    fun onReportCalibrationFeedback(offsetSuspected: Boolean)
    fun onClearCalibrationOverlay() {}
    fun onAddMemory(content: String)
    fun onDeleteMemory(id: String)
    fun onClearMemories()

    // Diagnostics
    fun onCopyDiagnosticsLogs()
    fun onClearDiagnosticsLogs()
    fun onClearDiskLogs() {}
}
