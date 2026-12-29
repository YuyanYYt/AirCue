package com.aircue.android.ui.state

import com.aircue.android.engine.PermissionAction

/**
 * UI-local presentation constants and metadata (zero duplicate domain/engine contracts).
 * All session/permission/config/diagnostics state comes directly from `com.aircue.android.engine.EngineUiController`.
 */
enum class AirCueTab(val title: String) {
    HOME("控制台"),
    MODELS("模型方案"),
    PERMISSIONS("权限"),
    DIAGNOSTICS("诊断")
}

enum class RiskLevelBadge(val label: String) {
    LOW("低风险"),
    MEDIUM("中风险"),
    HIGH("高风险");

    companion object {
        fun fromRaw(raw: String): RiskLevelBadge = when (raw.uppercase()) {
            "HIGH", "BLOCK", "CRITICAL" -> HIGH
            "MEDIUM", "CONFIRM" -> MEDIUM
            else -> LOW
        }
    }
}

data class ModelPreset(
    val id: String,
    val label: String,
    val primaryProtocol: String,
    val endpoint: String,
    val modelId: String,
    val coordinateMode: String,
    val thinkingMode: String = "off",
    val authMode: String = "api_key"
)

val DefaultModelPresets: List<ModelPreset> = listOf(
    ModelPreset(
        id = "gpt-subscription",
        label = "GPT 订阅",
        primaryProtocol = "responses",
        endpoint = "https://api.openai.com/v1",
        modelId = "",
        coordinateMode = "IMAGE_PIXELS",
        thinkingMode = "off",
        authMode = "chatgpt_subscription"
    ),
    ModelPreset(
        id = "deepseek-v4",
        label = "DeepSeek V4 视觉",
        primaryProtocol = "chat_completions",
        endpoint = "https://api.deepseek.com/v1",
        modelId = "deepseek-v4-flash",
        coordinateMode = "IMAGE_PIXELS"
    ),
    ModelPreset(
        id = "bailian-qwen-vl",
        label = "百炼 Qwen-VL",
        primaryProtocol = "chat_completions",
        endpoint = "https://dashscope.aliyuncs.com/compatible-mode/v1",
        modelId = "qwen3-vl-plus",
        coordinateMode = "NORMALIZED_1000"
    ),
    ModelPreset(
        id = "ark-doubao",
        label = "火山 Doubao",
        primaryProtocol = "chat_completions",
        endpoint = "https://ark.cn-beijing.volces.com/api/v3",
        modelId = "doubao-seed-2.1-lite",
        coordinateMode = "NORMALIZED_1000"
    ),
    ModelPreset(
        id = "glm-vision",
        label = "智谱 GLM",
        primaryProtocol = "chat_completions",
        endpoint = "https://open.bigmodel.cn/api/paas/v4",
        modelId = "glm-4.5v",
        coordinateMode = "IMAGE_PIXELS"
    ),
    ModelPreset(
        id = "openai",
        label = "OpenAI",
        primaryProtocol = "responses",
        endpoint = "https://api.openai.com/v1",
        modelId = "gpt-4.1-mini",
        coordinateMode = "IMAGE_PIXELS"
    ),
    ModelPreset(
        id = "local-ollama",
        label = "本机 Ollama",
        primaryProtocol = "chat_completions",
        endpoint = "http://127.0.0.1:11434/v1",
        modelId = "qwen2.5vl:7b",
        coordinateMode = "IMAGE_PIXELS"
    )
)

data class OemTipItem(
    val id: String,
    val title: String,
    val summary: String,
    val primaryActionLabel: String?,
    val primaryAction: PermissionAction?,
    val secondaryActionLabel: String? = null,
    val secondaryAction: PermissionAction? = null
)

val OemGuideItems: List<OemTipItem> = listOf(
    OemTipItem(
        id = "xiaomi",
        title = "小米 / Redmi / HyperOS",
        summary = "请同时开启「显示悬浮窗」与「后台弹出界面」（否则高风险确认窗会被系统静默拦截）；省电策略选「无限制」，开启自启动并在最近任务卡片中锁定 AirCue。部分 HyperOS 版本应用信息页右上角可能缺少「⋮」。",
        primaryActionLabel = "后台弹出界面",
        primaryAction = PermissionAction.OPEN_OEM_BACKGROUND_POPUP,
        secondaryActionLabel = "自启动设置",
        secondaryAction = PermissionAction.OPEN_OEM_AUTOSTART
    ),
    OemTipItem(
        id = "oppo",
        title = "OPPO / 一加 / Realme / ColorOS",
        summary = "前往「应用信息 → 耗电管理」开启「允许后台活动」与「允许自启动」，关闭睡眠待机优化并在最近任务界面给 AirCue 加锁。部分 ColorOS 15 版本右上角可能缺少「允许受限制的设置」菜单。",
        primaryActionLabel = "自启动设置",
        primaryAction = PermissionAction.OPEN_OEM_AUTOSTART,
        secondaryActionLabel = "应用详情",
        secondaryAction = PermissionAction.OPEN_APP_DETAILS_RESTRICTED
    ),
    OemTipItem(
        id = "vivo",
        title = "vivo / iQOO / OriginOS",
        summary = "前往「i管家 → 应用管理 → 权限管理」开启「自启动」与「后台弹出界面」；在电池设置中设为「允许后台高耗电」，并锁定最近任务卡片。",
        primaryActionLabel = "自启动设置",
        primaryAction = PermissionAction.OPEN_OEM_AUTOSTART,
        secondaryActionLabel = "后台弹出界面",
        secondaryAction = PermissionAction.OPEN_OEM_BACKGROUND_POPUP
    ),
    OemTipItem(
        id = "huawei",
        title = "华为 / HarmonyOS 4.x / EMUI",
        summary = "前往「设置 → 电池 → 应用启动管理」关闭自动管理，手动开启「允许自启动」「允许关联启动」「允许后台活动」。注意：仅支持基于 Android 的 HarmonyOS 4.x / EMUI，不支持 HarmonyOS NEXT 5.0+。",
        primaryActionLabel = "启动管理",
        primaryAction = PermissionAction.OPEN_OEM_AUTOSTART,
        secondaryActionLabel = "应用详情",
        secondaryAction = PermissionAction.OPEN_APP_DETAILS_RESTRICTED
    ),
    OemTipItem(
        id = "samsung",
        title = "三星 / One UI",
        summary = "前往「设置 → 电池 → 后台使用限制 → 从不休眠的应用」添加 AirCue，并将应用电池改为「无限制」。",
        primaryActionLabel = "后台限制",
        primaryAction = PermissionAction.OPEN_OEM_AUTOSTART,
        secondaryActionLabel = "电池优化",
        secondaryAction = PermissionAction.OPEN_BATTERY_OPTIMIZATION
    )
)

fun matchOemTipId(deviceBrand: String): String {
    val b = deviceBrand.lowercase()
    return when {
        b.contains("xiaomi") || b.contains("redmi") || b.contains("poco") || b.contains("hyper") -> "xiaomi"
        b.contains("oppo") || b.contains("oneplus") || b.contains("realme") || b.contains("oplus") -> "oppo"
        b.contains("vivo") || b.contains("iqoo") -> "vivo"
        b.contains("huawei") || b.contains("honor") || b.contains("emui") -> "huawei"
        b.contains("samsung") -> "samsung"
        else -> ""
    }
}

fun modeDisplayTitle(modeId: String): String = when (modeId) {
    "omni_shared" -> "共用实时模型"
    "realtime_plus_vision" -> "实时语音 + 独立视觉"
    else -> "ASR + 视觉模型"
}

fun speechProtocolTitle(protocol: String): String =
    when (protocol.trim().lowercase(java.util.Locale.ROOT)) {
        "system" -> "系统听写"
        "openai_audio", "http" -> "HTTP 分段"
        "webrtc_realtime", "webrtc" -> "WebRTC（未接入）"
        "realtime_ws" -> "Realtime WS"
        else -> "未识别协议"
    }

fun visionProtocolTitle(protocol: String): String = when (protocol) {
    "responses" -> "Responses"
    "realtime_stream" -> "WebSocket"
    else -> "Chat"
}

fun coordinateModeLabel(mode: String): String = when (mode) {
    "IMAGE_PIXELS" -> "原图像素 W×H"
    else -> "0..1000 归一化"
}

fun stageChineseLabel(stageCode: String): String =
    when (stageCode.trim().uppercase(java.util.Locale.ROOT).replace('.', '_')) {
        "T0_MIC_FRAME" -> "麦克风采帧"
        "T1_AUDIO_GUARD" -> "回声门控/守卫"
        "T2_VAD_ONSET_JITTER" -> "VAD 起音对齐"
        "T2_VAD_CONFIRM" -> "VAD 确认窗口"
        "T2_ASR_PARTIAL" -> "ASR 首字响应"
        "T3_BARGE_IN_STOP" -> "Partial 急停"
        "T4_CAPTURE_SCREEN" -> "屏幕采集"
        "T4_A11Y_TREE" -> "无障碍树提取"
        "T5_RESIZE_ANNOTATE_ENCODE" -> "缩放+标定+编码"
        "T6_MODEL_TTFT" -> "模型首 Token"
        "T6_MODEL_TOTAL" -> "模型总推理"
        "T7_SAFETY_AND_MAP" -> "安全审查+映射"
        "T8_ACTION_DISPATCH" -> "动作派发"
        "T9_IDLE_SETTLE" -> "UI 稳定等待"
        "T10_FEEDBACK_RENDER" -> "浮窗/反馈渲染"
        else -> stageCode
    }

fun stageShortCode(stageCode: String): String {
    val normalized = stageCode.trim().uppercase(java.util.Locale.ROOT).replace('.', '_')
    return normalized.substringBefore('_').ifBlank { stageCode }
}

fun formatTokensCompact(tokens: Long): String = when {
    tokens >= 10_000L -> String.format(java.util.Locale.CHINA, "%.1f万", tokens / 10_000.0)
    tokens >= 1_000L -> String.format(java.util.Locale.CHINA, "%.1fk", tokens / 1_000.0)
    else -> tokens.toString()
}

fun formatLatencyMs(ms: Long): String = when {
    ms <= 0L -> "—"
    ms >= 1000L -> String.format(java.util.Locale.CHINA, "%.2fs", ms / 1000.0)
    else -> "${ms}ms"
}
