package com.aircue.android.model

import com.aircue.android.safety.CoordinateMode
import com.aircue.android.safety.TextSecurity
import java.util.Locale
import java.util.UUID

enum class CompositionMode(val label: String) {
    OMNI_SHARED("Omni / Realtime 共用"),
    REALTIME_PLUS_VISION("Realtime 语音 + 独立视觉"),
    ASR_PLUS_VISION("ASR + 兼容视觉模型")
}

enum class RealtimeVoiceTransport(val wireName: String, val label: String) {
    AUTO("auto", "自动（Realtime WS 优先）"),
    WEBRTC("webrtc", "WebRTC"),
    REALTIME_WS("realtimeWS", "Realtime WS（全双工）");

    companion object {
        fun fromWireName(raw: String?): RealtimeVoiceTransport =
            entries.firstOrNull { it.wireName == raw } ?: AUTO
    }
}

enum class Pace(val wireName: String, val title: String, val imageLimit: Int, val jpegQuality: Int) {
    FAST("fast", "快速", 1120, 70),
    BALANCED("balanced", "均衡", 1280, 72),
    PRECISE("precise", "精细", 1568, 80);

    companion object {
        fun fromWireName(raw: String?): Pace = entries.firstOrNull { it.wireName == raw } ?: BALANCED
    }
}

enum class ApiProtocol(val wireName: String, val title: String, val pathSuffix: String) {
    WEBRTC("webrtc_realtime", "WebRTC 1:1", ""),
    REALTIME("realtime_stream", "WS 实时流", ""),
    RESPONSES("responses", "Responses", "/responses"),
    CHAT("chat_completions", "Chat", "/chat/completions");

    val isRealtimeProtocol: Boolean get() = this == WEBRTC || this == REALTIME

    companion object {
        fun fromWireName(raw: String?): ApiProtocol = entries.firstOrNull { it.wireName == raw } ?: CHAT
    }
}

enum class SpeechSource(val wireName: String, val label: String) {
    SYSTEM("system", "系统听写"),
    CUSTOM("custom", "自定义 ASR");

    companion object {
        fun fromWireName(raw: String?): SpeechSource = entries.firstOrNull { it.wireName == raw } ?: SYSTEM
    }
}

enum class CustomSpeechProtocol(val wireName: String, val label: String) {
    OPENAI_AUDIO("openai_audio", "HTTP 音频转写"),
    REALTIME_WS("realtime_ws", "WebSocket 实时流"),
    WEBRTC_REALTIME("webrtc_realtime", "WebRTC 实时语音");

    companion object {
        fun fromWireName(raw: String?): CustomSpeechProtocol =
            when (raw?.trim()?.lowercase(Locale.ROOT)) {
                "openai_audio", "http" -> OPENAI_AUDIO
                "realtime_ws" -> REALTIME_WS
                "webrtc_realtime", "webrtc" -> WEBRTC_REALTIME
                else -> OPENAI_AUDIO
            }
    }
}

enum class ThinkingMode(val wireName: String, val title: String) {
    OFF("off", "关闭思考"),
    PROVIDER_DEFAULT("providerDefault", "服务默认"),
    ON("on", "开启"),
    LOW("low", "低"),
    MEDIUM("medium", "中"),
    HIGH("high", "高");

    companion object {
        fun fromWireName(raw: String?): ThinkingMode = entries.firstOrNull { it.wireName == raw } ?: OFF
    }
}

enum class ThinkingStyle(val wireName: String, val shortLabel: String) {
    REASONING_EFFORT("reasoningEffort", "reasoning_effort"),
    ENABLE_THINKING("enableThinking", "enable_thinking"),
    THINKING_OBJECT("thinkingObject", "thinking.type"),
    NONE("none", "不传思考字段");

    companion object {
        fun fromWireName(raw: String?): ThinkingStyle =
            entries.firstOrNull { it.wireName == raw } ?: REASONING_EFFORT
    }
}

data class ProviderCapabilities(
    val supportsToolCalls: Boolean = true,
    val forcedToolChoiceSupported: Boolean = true,
    val supportsThinking: Boolean = true,
    val thinkingParameterStyle: ThinkingStyle = ThinkingStyle.REASONING_EFFORT,
    val supportsVision: Boolean = true,
    val supportsTextActionDsl: Boolean = true,
    val audioOutputSupported: Boolean = true,
    val fixedTemperature: Double? = null,
    val supportsThinkingDisable: Boolean = true,
    val coordinateMode: CoordinateMode = CoordinateMode.NORMALIZED_1000,
    val coordinateModeOverridden: Boolean = false
) {
    fun withInferredDefaults(baseUrl: String, model: String, id: String = ""): ProviderCapabilities = copy(
        thinkingParameterStyle = if (thinkingParameterStyle == ThinkingStyle.NONE) {
            ThinkingStyle.NONE
        } else {
            inferredThinkingStyle(baseUrl = baseUrl, model = model, id = id)
        },
        fixedTemperature = inferredFixedTemperature(model),
        supportsThinkingDisable = inferredSupportsThinkingDisable(model),
        coordinateMode = if (coordinateModeOverridden) coordinateMode else inferredCoordinateMode(model)
    )

    companion object {
        fun inferredThinkingStyle(baseUrl: String, model: String = "", id: String = ""): ThinkingStyle {
            val lowerId = id.lowercase(Locale.ROOT)
            val lowerUrl = baseUrl.lowercase(Locale.ROOT)
            val lowerModel = model.trim().lowercase(Locale.ROOT)
            if (lowerId.startsWith("bailian") ||
                lowerUrl.contains("aliyuncs.com") ||
                lowerModel.startsWith("qwen") ||
                lowerModel.startsWith("qvq")
            ) {
                return ThinkingStyle.ENABLE_THINKING
            }
            if (lowerId.startsWith("volc") ||
                lowerUrl.contains("volces.com") ||
                lowerUrl.contains("bigmodel.cn") ||
                lowerModel.contains("doubao") ||
                lowerModel.startsWith("glm-4.5") ||
                lowerModel.startsWith("glm-5")
            ) {
                return ThinkingStyle.THINKING_OBJECT
            }
            return ThinkingStyle.REASONING_EFFORT
        }

        fun inferredFixedTemperature(model: String): Double? {
            val m = model.trim().lowercase(Locale.ROOT)
            return if (m.contains("kimi-k3")) 0.6 else null
        }

        fun inferredSupportsThinkingDisable(model: String): Boolean {
            val m = model.trim().lowercase(Locale.ROOT)
            return !m.contains("minimax-m4")
        }

        fun inferredCoordinateMode(model: String): CoordinateMode {
            val m = model.trim().lowercase(Locale.ROOT)
            return if (
                m.contains("deepseek-v4") ||
                m.contains("qwen2.5-vl") ||
                m.contains("qwen2.5vl") ||
                m.contains("glm-4.5v") ||
                m.contains("glm-4.6v") ||
                m.contains("gpt-4.1") ||
                m.contains("ui-tars")
            ) {
                CoordinateMode.IMAGE_PIXELS
            } else {
                CoordinateMode.NORMALIZED_1000
            }
        }

        fun defaults(
            id: String = "",
            baseUrl: String = "",
            model: String = "",
            coordinateMode: CoordinateMode? = null
        ): ProviderCapabilities {
            val resolvedMode = coordinateMode ?: inferredCoordinateMode(model)
            return ProviderCapabilities(
                coordinateMode = resolvedMode,
                coordinateModeOverridden = coordinateMode != null
            ).withInferredDefaults(baseUrl = baseUrl, model = model, id = id)
        }
    }
}

enum class ProviderAuthMode(val wireName: String, val label: String) {
    API_KEY("api_key", "API 密钥"),
    CHATGPT_SUBSCRIPTION("chatgpt_subscription", "GPT 订阅");

    companion object {
        fun fromWireName(raw: String?): ProviderAuthMode =
            entries.firstOrNull { it.wireName == raw } ?: API_KEY
    }
}

data class ProviderPreset(
    val id: String = UUID.randomUUID().toString(),
    val name: String,
    val baseUrl: String,
    val apiProtocol: ApiProtocol = ApiProtocol.CHAT,
    val model: String = "",
    val fallbackModel: String = "",
    val useToolCalls: Boolean = true,
    val thinking: ThinkingMode = ThinkingMode.OFF,
    val builtIn: Boolean = false,
    val realtimeUrlOverride: String? = null,
    val visionWebSocketUrl: String? = null,
    val groundingProviderId: String? = null,
    val capabilities: ProviderCapabilities = ProviderCapabilities.defaults(id = id, baseUrl = baseUrl, model = model),
    val authMode: ProviderAuthMode = ProviderAuthMode.API_KEY
) {
    val isChatGptSubscription: Boolean get() = authMode == ProviderAuthMode.CHATGPT_SUBSCRIPTION

    /** Safe for UI / logs: baseUrl & model only, never carries API keys. */
    override fun toString(): String =
        "ProviderPreset(id=$id, name=$name, auth=${authMode.wireName}, protocol=${apiProtocol.wireName}, model=$model, coord=${capabilities.coordinateMode})"

    companion object {
        const val DEFAULT_ID = "manual-default"

        fun defaults(): List<ProviderPreset> = listOf(
            ProviderPreset(
                id = DEFAULT_ID,
                name = "自定义模型接口",
                baseUrl = "",
                apiProtocol = ApiProtocol.CHAT,
                model = "",
                fallbackModel = "",
                useToolCalls = true,
                thinking = ThinkingMode.OFF,
                builtIn = false
            )
        )
    }
}

/**
 * Snapshot of connection settings for a named model profile.
 * Credentials NEVER live in [ModelProfile]; they are stored separately in [ProfileStore]
 * using endpoint-scoped AES-256-GCM slots.
 */
data class ModelProfile(
    val name: String,
    val providers: List<ProviderPreset> = ProviderPreset.defaults(),
    val activeProviderId: String = ProviderPreset.DEFAULT_ID,
    val recognition: SpeechSource = SpeechSource.SYSTEM,
    val useRealtimeVoiceChannel: Boolean = false,
    val allowRealtimeScreen: Boolean? = null,
    val realtimeVoiceTransport: RealtimeVoiceTransport = RealtimeVoiceTransport.AUTO,
    val speechModel: String = "",
    val customSpeechProtocol: CustomSpeechProtocol = CustomSpeechProtocol.OPENAI_AUDIO,
    val customSpeechEndpoint: String = "",
    val customSpeechModel: String = "",
    val customSpeechRealtimeUrl: String = "",
    val customTranscriptionModel: String = "",
    val pace: Pace = Pace.BALANCED,
    val dualBrainEnabled: Boolean = false,
    val directorProviderId: String? = null,
    val directorModel: String = "",
    val directorThinking: ThinkingMode = ThinkingMode.HIGH,
    val speakWhileExecuting: Boolean = false,
    val longTermMemoryEnabled: Boolean = true
) {
    val activeProvider: ProviderPreset
        get() = providers.firstOrNull { it.id == activeProviderId }
            ?: providers.firstOrNull()
            ?: ProviderPreset.defaults().first()

    /** Effective HTTP vision/grounding provider (resolves Mode 2 Realtime -> Grounding cleanly). */
    val effectiveVisionProvider: ProviderPreset
        get() = if (apiProtocol.isRealtimeProtocol) {
            activeGroundingProvider ?: activeProvider
        } else {
            activeProvider
        }

    val activeEndpoint: String get() = activeProvider.baseUrl
    val model: String get() = activeProvider.model
    val fallbackModel: String get() = activeProvider.fallbackModel
    val apiProtocol: ApiProtocol get() = activeProvider.apiProtocol
    val isChatGptSubscription: Boolean get() = activeProvider.isChatGptSubscription
    val coordinateMode: CoordinateMode get() = effectiveVisionProvider.capabilities.coordinateMode

    val activeGroundingProvider: ProviderPreset?
        get() {
            val gid = activeProvider.groundingProviderId?.trim()?.takeIf { it.isNotEmpty() && it != activeProviderId }
                ?: return null
            return providers.firstOrNull { it.id == gid }
        }

    val effectiveGroundingModel: String
        get() {
            val explicit = fallbackModel.trim()
            return if (explicit.isNotEmpty()) explicit else activeGroundingProvider?.model?.trim().orEmpty()
        }

    val usesCustomWebRtcSpeech: Boolean
        get() = recognition == SpeechSource.CUSTOM && customSpeechProtocol == CustomSpeechProtocol.WEBRTC_REALTIME

    val usesRealtimeVoiceSession: Boolean
        get() = apiProtocol.isRealtimeProtocol || useRealtimeVoiceChannel || usesCustomWebRtcSpeech

    val effectiveVoiceEndpoint: String
        get() = if (recognition == SpeechSource.CUSTOM && customSpeechEndpoint.isNotBlank()) {
            customSpeechEndpoint.trim()
        } else {
            activeEndpoint
        }

    val effectiveVoiceModel: String
        get() = when {
            recognition == SpeechSource.CUSTOM && customSpeechModel.isNotBlank() -> customSpeechModel.trim()
            useRealtimeVoiceChannel && speechModel.isNotBlank() -> speechModel.trim()
            apiProtocol.isRealtimeProtocol || ModelCatalog.isRealtimeVision(model) -> model.trim()
            else -> speechModel.trim()
        }

    val effectiveVoiceOverride: String?
        get() = if (recognition == SpeechSource.CUSTOM) {
            customSpeechRealtimeUrl.trim().takeIf { it.isNotEmpty() }
        } else {
            activeProvider.realtimeUrlOverride?.trim()?.takeIf { it.isNotEmpty() }
        }

    val visionSocketOverride: String?
        get() = if (apiProtocol == ApiProtocol.WEBRTC) {
            activeProvider.visionWebSocketUrl
        } else {
            activeProvider.realtimeUrlOverride
        }

    val compositionMode: CompositionMode
        get() = when {
            usesRealtimeVoiceSession &&
                apiProtocol.isRealtimeProtocol &&
                activeGroundingProvider == null &&
                effectiveGroundingModel.isEmpty() &&
                EndpointValidator.sameEndpoint(effectiveVoiceEndpoint, activeEndpoint) &&
                effectiveVoiceModel == model.trim() -> CompositionMode.OMNI_SHARED
            usesRealtimeVoiceSession -> CompositionMode.REALTIME_PLUS_VISION
            else -> CompositionMode.ASR_PLUS_VISION
        }

    val allowsRealtimeScreen: Boolean
        get() = usesRealtimeVoiceSession && (allowRealtimeScreen ?: sendsScreenOverRealtimeByDefault)

    private val sendsScreenOverRealtimeByDefault: Boolean
        get() = !isChatGptSubscription &&
            allowRealtimeScreen != false &&
            apiProtocol.isRealtimeProtocol &&
            EndpointValidator.sameEndpoint(effectiveVoiceEndpoint, activeEndpoint) &&
            effectiveVoiceModel == model.trim() &&
            (effectiveGroundingModel.isEmpty() || ModelCatalog.isRealtimeVision(effectiveGroundingModel))

    val profileTitle: String
        get() = name.trim().ifEmpty {
            if (usesRealtimeVoiceSession) "实时音视频方案" else "ASR 视觉方案"
        }

    val speechTitle: String
        get() = when {
            usesRealtimeVoiceSession -> effectiveVoiceModel
            recognition == SpeechSource.CUSTOM -> customSpeechModel.trim()
            else -> recognition.label
        }

    val visionTitle: String
        get() = if (apiProtocol.isRealtimeProtocol && activeGroundingProvider != null && effectiveGroundingModel.isNotEmpty()) {
            effectiveGroundingModel
        } else {
            model.trim()
        }

    /**
     * Enforces consent revocation when recipient endpoint, model, or signaling URL changes.
     */
    fun withUpdatedRecipient(updated: ModelProfile): ModelProfile {
        val prevRecipient = Triple(
            effectiveVoiceEndpoint.trim(),
            effectiveVoiceModel.trim(),
            effectiveVoiceOverride.orEmpty().trim()
        )
        val nextRecipient = Triple(
            updated.effectiveVoiceEndpoint.trim(),
            updated.effectiveVoiceModel.trim(),
            updated.effectiveVoiceOverride.orEmpty().trim()
        )
        return if (prevRecipient != nextRecipient && updated.allowRealtimeScreen == true) {
            updated.copy(allowRealtimeScreen = false)
        } else {
            updated
        }
    }

    /**
     * Duplicates this profile safely: screen-sharing consent is NEVER cloned as `true`.
     */
    fun duplicate(existingNames: Set<String>): ModelProfile {
        val base = TextSecurity.truncateCodePoints(profileTitle, 32) + " 副本"
        var candidate = base
        var idx = 1
        while (candidate in existingNames) {
            idx++
            candidate = "$base $idx"
        }
        return copy(
            name = candidate,
            allowRealtimeScreen = if (usesRealtimeVoiceSession) false else null
        )
    }

    /**
     * Validates profile metadata, URLs, and models before saving or hot-switching.
     */
    fun validated(existingOtherNames: Set<String> = emptySet(), allowIncomplete: Boolean = false): ModelProfile {
        val cleanName = profileTitle
        require(TextSecurity.codePointCount(cleanName) <= 40) { "方案名称限 40 个字符。" }
        require(!cleanName.contains('\n') && !cleanName.contains('\r')) { "方案名称不能包含换行。" }
        require(!TextSecurity.containsSecret(cleanName)) { "方案名称请勿填入密钥。" }
        require(cleanName !in existingOtherNames) { "已有同名方案，请换个名称。" }

        val normalizedProviders = providers.ifEmpty { ProviderPreset.defaults() }.map { p ->
            val pName = p.name.trim().ifEmpty { if (p.isChatGptSubscription) "GPT 订阅" else "自定义模型接口" }
            val pBase = when {
                p.isChatGptSubscription -> {
                    val candidate = if (p.baseUrl.isBlank()) ChatGptSubscriptionManager.RESOURCE else EndpointValidator.normalize(p.baseUrl)
                    require(ChatGptSubscriptionManager.isAllowedInferenceUrl(candidate)) {
                        "GPT 订阅接口仅允许使用官方地址 ${ChatGptSubscriptionManager.RESOURCE}。"
                    }
                    candidate
                }
                p.baseUrl.isBlank() -> ""
                else -> EndpointValidator.normalize(p.baseUrl)
            }
            val pProto = if (p.isChatGptSubscription) ApiProtocol.RESPONSES else p.apiProtocol
            val pModel = p.model.trim()
            val pFallback = p.fallbackModel.trim()
            require(TextSecurity.codePointCount(pModel) <= 180 && !TextSecurity.containsSecret(pModel)) {
                "请检查模型名称格式，避免填入密钥。"
            }
            require(TextSecurity.codePointCount(pFallback) <= 180 && !TextSecurity.containsSecret(pFallback)) {
                "请检查备选/定位模型名称格式，避免填入密钥。"
            }
            val rtOverride = if (p.isChatGptSubscription) {
                null
            } else {
                p.realtimeUrlOverride?.trim()?.takeIf { it.isNotEmpty() }
                    ?.let { EndpointValidator.validateRealtimeOverride(it) }
            }
            val visionWs = if (p.isChatGptSubscription) {
                null
            } else {
                p.visionWebSocketUrl?.trim()?.takeIf { it.isNotEmpty() }
                    ?.let { EndpointValidator.validateRealtimeOverride(it) }
            }
            val caps = p.capabilities.withInferredDefaults(baseUrl = pBase, model = pModel, id = p.id)
            p.copy(
                name = pName,
                baseUrl = pBase,
                apiProtocol = pProto,
                model = pModel,
                fallbackModel = pFallback,
                realtimeUrlOverride = rtOverride,
                visionWebSocketUrl = visionWs,
                capabilities = caps
            )
        }
        val validIds = normalizedProviders.map { it.id }.toSet()
        val fixedProviders = normalizedProviders.map { p ->
            val gid = if (p.isChatGptSubscription) {
                null
            } else {
                p.groundingProviderId?.trim()?.takeIf { it.isNotEmpty() && it != p.id && it in validIds }
            }
            p.copy(groundingProviderId = gid)
        }
        val resolvedActiveId = activeProviderId.takeIf { it in validIds } ?: fixedProviders.first().id
        val resolvedActiveProvider = fixedProviders.first { it.id == resolvedActiveId }
        val resolvedUseRealtimeVoiceChannel = if (resolvedActiveProvider.isChatGptSubscription) {
            false
        } else {
            useRealtimeVoiceChannel
        }
        val cleanSpeechEndpoint = if (customSpeechEndpoint.isBlank()) "" else EndpointValidator.normalize(customSpeechEndpoint)
        val cleanSpeechModel = customSpeechModel.trim()
        require(TextSecurity.codePointCount(cleanSpeechModel) <= 180 && !TextSecurity.containsSecret(cleanSpeechModel)) {
            "请检查自定义语音模型名称格式，避免填入密钥。"
        }
        val cleanSpeechRt = if (customSpeechRealtimeUrl.isBlank()) {
            ""
        } else {
            EndpointValidator.validateRealtimeOverride(customSpeechRealtimeUrl)
        }
        val cleanTranscriptionModel = if (customTranscriptionModel.isBlank()) {
            ""
        } else {
            EndpointValidator.validateModelName(customTranscriptionModel)
        }
        val cleanDirectorModel = directorModel.trim()
        require(TextSecurity.codePointCount(cleanDirectorModel) <= 180 && !TextSecurity.containsSecret(cleanDirectorModel)) {
            "请检查慢脑决策模型名称格式，避免填入密钥。"
        }
        val cleanDirectorProviderId = directorProviderId?.trim()?.takeIf { it.isNotEmpty() && it in validIds }

        val result = copy(
            name = cleanName,
            providers = fixedProviders,
            activeProviderId = resolvedActiveId,
            useRealtimeVoiceChannel = resolvedUseRealtimeVoiceChannel,
            speechModel = speechModel.trim(),
            customSpeechEndpoint = cleanSpeechEndpoint,
            customSpeechModel = cleanSpeechModel,
            customSpeechRealtimeUrl = cleanSpeechRt,
            customTranscriptionModel = cleanTranscriptionModel,
            directorProviderId = cleanDirectorProviderId,
            directorModel = cleanDirectorModel,
            allowRealtimeScreen = if (resolvedActiveProvider.apiProtocol.isRealtimeProtocol ||
                resolvedUseRealtimeVoiceChannel ||
                (recognition == SpeechSource.CUSTOM && customSpeechProtocol == CustomSpeechProtocol.WEBRTC_REALTIME)
            ) {
                allowRealtimeScreen
            } else {
                null
            }
        )

        if (!allowIncomplete) {
            require(!(result.useRealtimeVoiceChannel && result.recognition == SpeechSource.SYSTEM)) {
                "启用实时语音通道时，请选择自定义实时语音，不能使用系统听写。"
            }
            val mainRole = if (result.apiProtocol.isRealtimeProtocol) "实时" else "视觉"
            require(result.activeEndpoint.isNotEmpty()) { "请填写${mainRole}模型的服务地址。" }
            require(result.model.isNotEmpty()) { "请填写${mainRole}模型 ID。" }
            if (result.apiProtocol.isRealtimeProtocol) {
                EndpointValidator.realtimeUrl(result.activeEndpoint, result.model, result.visionSocketOverride)
                val gp = result.activeGroundingProvider
                require(
                    gp != null &&
                        !gp.apiProtocol.isRealtimeProtocol &&
                        gp.baseUrl.isNotEmpty() &&
                        result.effectiveGroundingModel.isNotEmpty()
                ) {
                    "当前预览版暂不支持单通道实时看屏，请配置独立的 HTTP 视觉/定位模型，或将视觉接口改为 Chat / Responses。"
                }
            }
            if (result.usesRealtimeVoiceSession) {
                require(result.effectiveVoiceModel.isNotEmpty()) { "请填写实时语音模型 ID。" }
                if (result.apiProtocol == ApiProtocol.WEBRTC || result.usesCustomWebRtcSpeech) {
                    EndpointValidator.webrtcUrl(result.effectiveVoiceEndpoint, result.effectiveVoiceModel, result.effectiveVoiceOverride)
                } else {
                    EndpointValidator.realtimeUrl(result.effectiveVoiceEndpoint, result.effectiveVoiceModel, result.effectiveVoiceOverride)
                }
            } else if (result.recognition == SpeechSource.CUSTOM) {
                require(result.customSpeechModel.isNotEmpty()) { "请填写 ASR 模型 ID。" }
                if (result.customSpeechProtocol == CustomSpeechProtocol.REALTIME_WS) {
                    EndpointValidator.realtimeUrl(
                        result.effectiveVoiceEndpoint,
                        result.customSpeechModel,
                        result.customSpeechRealtimeUrl.takeIf { it.isNotEmpty() }
                    )
                }
            }
        }
        return result
    }

    /**
     * Checks whether primary and grounding share the exact normalized endpoint
     * (in which case they MUST share one primary key slot).
     */
    fun groundingSharesPrimaryKey(): Boolean {
        val ground = activeGroundingProvider ?: return false
        return EndpointValidator.sameEndpoint(ground.baseUrl, activeEndpoint)
    }

    fun toSummary(
        hasPrimaryKey: Boolean,
        hasDedicatedSpeechKey: Boolean,
        hasGroundingKey: Boolean
    ): ModelProfileSummary = ModelProfileSummary(
        name = profileTitle,
        compositionMode = compositionMode,
        visionModel = visionTitle,
        speechModel = speechTitle,
        apiProtocol = apiProtocol,
        coordinateMode = coordinateMode,
        thinkingMode = activeProvider.thinking,
        dualBrainEnabled = dualBrainEnabled,
        hasPrimaryKey = hasPrimaryKey,
        hasDedicatedSpeechKey = hasDedicatedSpeechKey,
        hasGroundingKey = hasGroundingKey,
        allowsRealtimeScreen = allowsRealtimeScreen
    )

    companion object {
        fun blank(name: String = "新方案"): ModelProfile = ModelProfile(name = name)
    }
}

/**
 * Zero-secret summary exposed to engine/UI layers.
 */
data class ModelProfileSummary(
    val name: String,
    val compositionMode: CompositionMode,
    val visionModel: String,
    val speechModel: String,
    val apiProtocol: ApiProtocol,
    val coordinateMode: CoordinateMode,
    val thinkingMode: ThinkingMode,
    val dualBrainEnabled: Boolean,
    val hasPrimaryKey: Boolean,
    val hasDedicatedSpeechKey: Boolean,
    val hasGroundingKey: Boolean,
    val allowsRealtimeScreen: Boolean
)

/**
 * Routing rules ported from AirCue `LiveModelRouting.swift`.
 */
object LiveModelRouting {
    fun sharedVoice(profile: ModelProfile): Boolean =
        !profile.isChatGptSubscription &&
            profile.usesRealtimeVoiceSession &&
            profile.model.trim() == profile.effectiveVoiceModel.trim() &&
            EndpointValidator.sameEndpoint(profile.activeEndpoint, profile.effectiveVoiceEndpoint)

    fun canWarm(profile: ModelProfile): Boolean =
        !profile.isChatGptSubscription &&
            profile.apiProtocol.isRealtimeProtocol &&
            profile.activeProvider.capabilities.supportsVision &&
            ModelCatalog.classify(profile.model) != ModelCapability.TEXT_ONLY &&
            profile.model.isNotBlank() &&
            (!sharedVoice(profile) || profile.allowsRealtimeScreen)

    fun canStream(profile: ModelProfile, voiceCanSee: Boolean?): Boolean =
        canWarm(profile) && (!sharedVoice(profile) || voiceCanSee != false)

    fun hasDedicatedGroundingVL(profile: ModelProfile): Boolean {
        if (profile.isChatGptSubscription) return false
        val grounding = profile.effectiveGroundingModel.trim()
        if (grounding.isEmpty() ||
            ModelCatalog.isRealtimeVision(grounding) ||
            ModelCatalog.classify(grounding) == ModelCapability.TEXT_ONLY
        ) {
            return false
        }
        val gp = profile.activeGroundingProvider ?: return false
        if (gp.apiProtocol.isRealtimeProtocol || !gp.capabilities.supportsVision || gp.baseUrl.isBlank()) {
            return false
        }
        if (grounding == profile.model.trim() && EndpointValidator.sameEndpoint(gp.baseUrl, profile.activeEndpoint)) {
            return false
        }
        return true
    }

    fun isRetryableHttpStatus(statusCode: Int): Boolean =
        statusCode == 408 || statusCode == 429 || statusCode in 500..599

    fun isNonRetryableError(t: Throwable): Boolean {
        if (t is kotlinx.coroutines.CancellationException) return true
        if (t is ModelFormatException) return true
        if (t is javax.net.ssl.SSLException) return true
        if (t is java.security.cert.CertificateException) return true
        if (t is ModelTransportException) {
            if (t.httpStatus == 401 || t.httpStatus == 403) return true
            return !t.retryable
        }
        if (t is IllegalArgumentException) return true
        return false
    }

    fun isRetryableTransportError(t: Throwable): Boolean {
        if (isNonRetryableError(t)) return false
        return when (t) {
            is ModelTransportException -> t.retryable
            is java.net.SocketTimeoutException,
            is java.net.ConnectException,
            is java.net.UnknownHostException,
            is java.io.EOFException -> true
            is java.io.IOException -> true
            else -> false
        }
    }
}
