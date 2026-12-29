package com.aircue.android.ui.screens

import androidx.activity.compose.BackHandler
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ExperimentalLayoutApi
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.defaultMinSize
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Surface
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import com.aircue.android.R
import com.aircue.android.engine.CalibrationTestState
import com.aircue.android.engine.ModelConfigUiState
import com.aircue.android.engine.ProfileEditDraft
import com.aircue.android.ui.components.AirCueCard
import com.aircue.android.ui.components.PrimaryButton
import com.aircue.android.ui.components.SectionTitleBadge
import com.aircue.android.ui.components.SoftButton
import com.aircue.android.ui.components.StatusPillBadge
import com.aircue.android.ui.state.DefaultModelPresets
import com.aircue.android.ui.state.coordinateModeLabel
import com.aircue.android.ui.state.modeDisplayTitle
import com.aircue.android.ui.state.speechProtocolTitle
import com.aircue.android.ui.state.visionProtocolTitle
import com.aircue.android.ui.theme.AirCueThemeDefaults
import com.aircue.android.ui.theme.MonoTextStyle
import java.net.URI
import java.util.Locale

private enum class ConfigSubPage(val title: String) {
    OVERVIEW("模型方案"),
    SPEECH("语音通道"),
    VISION("视觉与坐标校准"),
    ADVANCED("高级设置与记忆")
}

private data class LocalConfigDraft(
    val name: String = "",
    val modeId: String = "asr_plus_vision",
    val primaryEndpoint: String = "",
    val primaryModel: String = "",
    val primaryProtocol: String = "chat_completions",
    val speechEndpoint: String = "",
    val speechModel: String = "",
    val speechProtocol: String = "realtime_ws",
    val groundingEndpoint: String = "",
    val groundingModel: String = "",
    val coordinateMode: String = "NORMALIZED_1000",
    val thinkingMode: String = "off",
    val dualBrainEnabled: Boolean = true,
    val strictMode: Boolean = false,
    val controlledPasteEnabled: Boolean = false,
    val experimentalHardwareAec: Boolean = false,
    val allowRealtimeScreen: Boolean = false,
    val longTermMemoryEnabled: Boolean = true,
    val speakWhileExecuting: Boolean = false,
    val pace: String = "balanced",
    val authMode: String = "api_key",
    val selectedProviderId: String? = null
)

private data class AuthModeFieldsSnapshot(
    val authMode: String,
    val selectedProviderId: String?,
    val primaryEndpoint: String,
    val primaryModel: String,
    val primaryProtocol: String,
)

private fun LocalConfigDraft.toAuthSnapshot(): AuthModeFieldsSnapshot = AuthModeFieldsSnapshot(
    authMode = authMode,
    selectedProviderId = selectedProviderId,
    primaryEndpoint = primaryEndpoint,
    primaryModel = primaryModel,
    primaryProtocol = primaryProtocol,
)

private fun LocalConfigDraft.applyAuthSnapshot(snap: AuthModeFieldsSnapshot): LocalConfigDraft = copy(
    authMode = snap.authMode,
    selectedProviderId = snap.selectedProviderId,
    primaryEndpoint = snap.primaryEndpoint,
    primaryModel = snap.primaryModel,
    primaryProtocol = snap.primaryProtocol,
)

private fun endpointOriginForKey(raw: String): String? {
    val trimmed = raw.trim()
    if (trimmed.isEmpty()) return null
    val uri = runCatching { URI(trimmed) }.getOrNull() ?: return null
    val scheme = uri.scheme?.lowercase(Locale.ROOT) ?: return null
    val host = uri.host?.lowercase(Locale.ROOT)?.trimEnd('.')?.takeIf { it.isNotEmpty() } ?: return null
    val port = when {
        uri.port <= 0 -> -1
        (scheme == "https" || scheme == "wss") && uri.port == 443 -> -1
        (scheme == "http" || scheme == "ws") && uri.port == 80 -> -1
        else -> uri.port
    }
    return if (port > 0) "$scheme://$host:$port" else "$scheme://$host"
}

private val KNOWN_ENDPOINT_SUFFIXES = listOf(
    "/chat/completions", "/responses", "/models", "/audio/transcriptions"
)

private fun normalizeEndpointForKeyComparison(raw: String): String? {
    val trimmed = raw.trim()
    if (trimmed.isEmpty()) return null
    val uri = runCatching { URI(trimmed) }.getOrNull() ?: return null
    val scheme = uri.scheme?.lowercase(Locale.ROOT) ?: return null
    val host = uri.host?.lowercase(Locale.ROOT)?.takeIf { it.isNotEmpty() } ?: return null
    val port = when {
        uri.port <= 0 -> -1
        scheme == "https" && uri.port == 443 -> -1
        scheme == "http" && uri.port == 80 -> -1
        else -> uri.port
    }
    var path = uri.rawPath.orEmpty()
    while (path.endsWith("/")) path = path.dropLast(1)
    for (suffix in KNOWN_ENDPOINT_SUFFIXES) {
        if (path.lowercase(Locale.ROOT).endsWith(suffix)) {
            path = path.dropLast(suffix.length)
            while (path.endsWith("/")) path = path.dropLast(1)
        }
    }
    val portPart = if (port > 0) ":$port" else ""
    return "$scheme://$host$portPart$path"
}

private fun isExactArkLlmHost(raw: String): Boolean =
    isExactHost(raw, "ark.cn-beijing.volces.com")

private fun isExactOfficialArkSpeechHost(raw: String): Boolean =
    isExactHost(raw, "openspeech.bytedance.com")

private fun isExactHost(raw: String, expectedHost: String): Boolean {
    val trimmed = raw.trim()
    if (trimmed.isEmpty()) return false
    val uri = runCatching { URI(trimmed) }.getOrNull() ?: return false
    if (uri.rawUserInfo != null || uri.rawAuthority?.contains('@') == true || uri.rawFragment != null) return false
    val scheme = uri.scheme?.lowercase(Locale.ROOT) ?: return false
    if (scheme != "https" && scheme != "wss") return false
    if (uri.port != -1 && uri.port != 443) return false
    val host = uri.host ?: return false
    if (host.endsWith(".")) return false
    return host.lowercase(Locale.ROOT) == expectedHost
}

private fun speechSharesPrimaryEndpoint(primaryEndpoint: String, speechEndpoint: String): Boolean {
    if (speechEndpoint.trim().isEmpty()) return true
    val primary = normalizeEndpointForKeyComparison(primaryEndpoint) ?: return false
    val speech = normalizeEndpointForKeyComparison(speechEndpoint) ?: return false
    return primary == speech
}

private fun normalizeSpeechProtocolWireName(raw: String): String =
    when (raw.trim().lowercase(Locale.ROOT)) {
        "system" -> "system"
        "openai_audio", "http" -> "openai_audio"
        "webrtc_realtime", "webrtc" -> "webrtc_realtime"
        "realtime_ws" -> "realtime_ws"
        else -> raw
    }

private fun ModelConfigUiState.toLocalDraft(): LocalConfigDraft = LocalConfigDraft(
    name = activeProfileName,
    modeId = modeId,
    primaryEndpoint = primaryEndpoint,
    primaryModel = primaryModel,
    primaryProtocol = primaryProtocol,
    speechEndpoint = speechEndpoint,
    speechModel = speechModel,
    speechProtocol = normalizeSpeechProtocolWireName(speechProtocol),
    groundingEndpoint = groundingEndpoint,
    groundingModel = groundingModel,
    coordinateMode = coordinateMode,
    thinkingMode = thinkingMode,
    dualBrainEnabled = dualBrainEnabled,
    strictMode = strictMode,
    controlledPasteEnabled = controlledPasteEnabled,
    experimentalHardwareAec = experimentalHardwareAec,
    allowRealtimeScreen = allowRealtimeScreen,
    longTermMemoryEnabled = longTermMemoryEnabled,
    speakWhileExecuting = speakWhileExecuting,
    pace = pace.trim().lowercase(Locale.ROOT).takeIf { it in setOf("fast", "balanced", "precise") } ?: "balanced",
    authMode = if (authMode == "chatgpt_subscription") "chatgpt_subscription" else "api_key",
    selectedProviderId = activeProviderId.takeIf { it.isNotBlank() }
)

@OptIn(ExperimentalLayoutApi::class)
@Composable
fun ModelConfigScreen(
    state: ModelConfigUiState,
    isSessionLocked: Boolean,
    onSwitchProfile: (String) -> Unit,
    onCreateBlankProfile: () -> Unit,
    onDuplicateActiveProfile: () -> Unit,
    onDeleteProfile: (String) -> Unit,
    onSaveProfile: (ProfileEditDraft) -> Unit,
    onToggleCoordinateMode: (String) -> Unit,
    onSelectProvider: (String) -> Unit = {},
    onMigrateArkSpeechToOfficial: () -> Unit = {},
    onLoginChatGptSubscription: (fresh: Boolean) -> Unit = {},
    onCancelChatGptLogin: () -> Unit = {},
    onLogoutChatGptSubscription: () -> Unit = {},
    onRefreshChatGptModels: () -> Unit = {},
    onRunCalibrationTest: () -> Unit,
    onReportCalibrationFeedback: (offsetSuspected: Boolean) -> Unit,
    onAddMemory: (String) -> Unit,
    onDeleteMemory: (String) -> Unit,
    onClearMemories: () -> Unit,
    modifier: Modifier = Modifier
) {
    val palette = AirCueThemeDefaults.palette
    var subPage by remember { mutableStateOf(ConfigSubPage.OVERVIEW) }
    var draft by remember { mutableStateOf(state.toLocalDraft()) }
    var baseline by remember { mutableStateOf(state.toLocalDraft()) }

    // Write-only API key buffers: permanently masked with PasswordVisualTransformation,
    // never echoed back, never copied, cleared only upon saveSuccess/revert/profile switch.
    var primaryKeyDraft by remember { mutableStateOf("") }
    var speechKeyDraft by remember { mutableStateOf("") }
    var clearPrimaryKeyFlag by remember { mutableStateOf(false) }
    var clearSpeechKeyFlag by remember { mutableStateOf(false) }

    var profileMenuExpanded by remember { mutableStateOf(false) }
    var confirmDiscardAction by remember { mutableStateOf<(() -> Unit)?>(null) }
    var confirmDeleteProfile by remember { mutableStateOf(false) }
    var confirmClearKeySlot by remember { mutableStateOf<String?>(null) }
    var newMemoryText by remember { mutableStateOf("") }
    var pendingCoordToggleTarget by remember { mutableStateOf<String?>(null) }
    var savedApiKeyDraftSnapshot by remember { mutableStateOf<AuthModeFieldsSnapshot?>(null) }
    var savedSubDraftSnapshot by remember { mutableStateOf<AuthModeFieldsSnapshot?>(null) }
    var hideSaveError by remember { mutableStateOf(false) }

    LaunchedEffect(state.saveError) {
        if (state.saveError != null) hideSaveError = false
    }

    // Resync local draft whenever persisted profile fields or saveSuccess update externally.
    // Intentionally excludes hasSavedPrimaryKey / hasDedicatedSpeechKey so ChatGPT login/logout
    // never wipes unrelated unsaved edits or typed API keys.
    LaunchedEffect(
        state.activeProfileName,
        state.modeId,
        state.primaryEndpoint,
        state.primaryModel,
        state.primaryProtocol,
        state.speechEndpoint,
        state.speechModel,
        state.speechProtocol,
        state.groundingEndpoint,
        state.groundingModel,
        state.coordinateMode,
        state.thinkingMode,
        state.dualBrainEnabled,
        state.strictMode,
        state.controlledPasteEnabled,
        state.experimentalHardwareAec,
        state.allowRealtimeScreen,
        state.longTermMemoryEnabled,
        state.speakWhileExecuting,
        state.pace,
        state.authMode,
        state.activeProviderId,
        state.saveSuccess
    ) {
        val synced = state.toLocalDraft()
        if (pendingCoordToggleTarget != null &&
            pendingCoordToggleTarget == synced.coordinateMode &&
            synced.copy(coordinateMode = baseline.coordinateMode) == baseline
        ) {
            // Inline coordinate calibration toggle only persists coordinateMode; keep unrelated unsaved edits intact.
            draft = draft.copy(coordinateMode = synced.coordinateMode)
            baseline = baseline.copy(coordinateMode = synced.coordinateMode)
            pendingCoordToggleTarget = null
        } else if (state.saveError != null && !hideSaveError) {
            // Preserve user's in-progress draft and typed API keys when a subsequent save fails after an earlier saveSuccess.
            pendingCoordToggleTarget = null
        } else {
            pendingCoordToggleTarget = null
            draft = synced
            baseline = synced
            primaryKeyDraft = ""
            speechKeyDraft = ""
            clearPrimaryKeyFlag = false
            clearSpeechKeyFlag = false
            savedApiKeyDraftSnapshot = null
            savedSubDraftSnapshot = null
        }
    }

    val hasChanges = draft != baseline ||
        primaryKeyDraft.isNotEmpty() ||
        speechKeyDraft.isNotEmpty() ||
        clearPrimaryKeyFlag ||
        clearSpeechKeyFlag

    fun runOrConfirmDiscard(action: () -> Unit) {
        if (hasChanges) confirmDiscardAction = action else action()
    }

    BackHandler(enabled = subPage != ConfigSubPage.OVERVIEW) {
        subPage = ConfigSubPage.OVERVIEW
    }

    Column(modifier = modifier.fillMaxSize()) {
        // Sub-page navigation header
        if (subPage != ConfigSubPage.OVERVIEW) {
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .padding(horizontal = 16.dp, vertical = 6.dp),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.SpaceBetween
            ) {
                SoftButton(
                    text = "返回方案",
                    iconRes = R.drawable.ic_chevron_left,
                    onClick = { subPage = ConfigSubPage.OVERVIEW }
                )
                Text(
                    text = subPage.title,
                    style = MaterialTheme.typography.titleMedium,
                    color = palette.ink
                )
                Spacer(Modifier.width(72.dp))
            }
        }

        Column(
            modifier = Modifier
                .weight(1f)
                .verticalScroll(rememberScrollState())
                .padding(horizontal = 16.dp, vertical = 8.dp),
            verticalArrangement = Arrangement.spacedBy(12.dp)
        ) {
            state.keyInvalidatedWarning?.takeIf { it.isNotBlank() }?.let { warn ->
                AirCueCard(padding = 12.dp, spacing = 4.dp, accentBorder = palette.statusAmber) {
                    SectionTitleBadge(
                        iconRes = R.drawable.ic_warning,
                        title = "本机密钥需重新输入",
                        tint = palette.statusAmber
                    )
                    Text(text = warn, style = MaterialTheme.typography.bodySmall, color = palette.ink)
                }
            }

            when (subPage) {
                ConfigSubPage.OVERVIEW -> {
                    // Profile CRUD & Hot-switch bar
                    AirCueCard(padding = 14.dp, spacing = 10.dp) {
                        Row(
                            modifier = Modifier.fillMaxWidth(),
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.spacedBy(8.dp)
                        ) {
                            Box {
                                SoftButton(
                                    text = "我的方案 (${state.profiles.size})",
                                    iconRes = R.drawable.ic_chevron_down,
                                    enabled = !isSessionLocked && state.profiles.isNotEmpty(),
                                    onClick = { profileMenuExpanded = true }
                                )
                                DropdownMenu(
                                    expanded = profileMenuExpanded,
                                    onDismissRequest = { profileMenuExpanded = false }
                                ) {
                                    state.profiles.forEach { profile ->
                                        DropdownMenuItem(
                                            text = {
                                                Text(
                                                    profile.name + if (profile.isActive) "（已启用）" else "",
                                                    maxLines = 1,
                                                    overflow = TextOverflow.Ellipsis
                                                )
                                            },
                                            onClick = {
                                                profileMenuExpanded = false
                                                runOrConfirmDiscard { onSwitchProfile(profile.name) }
                                            }
                                        )
                                    }
                                }
                            }
                            Spacer(Modifier.weight(1f))
                            SoftButton(
                                text = "复制",
                                iconRes = R.drawable.ic_copy,
                                enabled = !isSessionLocked && state.activeProfileName.isNotBlank(),
                                onClick = { runOrConfirmDiscard(onDuplicateActiveProfile) }
                            )
                            SoftButton(
                                text = "新建",
                                iconRes = R.drawable.ic_plus,
                                emphasis = true,
                                enabled = !isSessionLocked,
                                onClick = { runOrConfirmDiscard(onCreateBlankProfile) }
                            )
                        }

                        OutlinedTextField(
                            value = draft.name,
                            onValueChange = { draft = draft.copy(name = it) },
                            label = { Text("方案名称") },
                            singleLine = true,
                            modifier = Modifier.fillMaxWidth(),
                            shape = RoundedCornerShape(11.dp)
                        )

                        if (state.profiles.size > 1 && state.activeProfileName.isNotBlank()) {
                            Row(
                                modifier = Modifier.fillMaxWidth(),
                                horizontalArrangement = Arrangement.End
                            ) {
                                SoftButton(
                                    text = "删除当前方案",
                                    iconRes = R.drawable.ic_trash,
                                    danger = true,
                                    enabled = !isSessionLocked,
                                    onClick = { confirmDeleteProfile = true }
                                )
                            }
                        }
                    }

                    // 3 Composition Modes
                    AirCueCard(padding = 14.dp, spacing = 10.dp) {
                        SectionTitleBadge(
                            iconRes = R.drawable.ic_layers,
                            title = "组合模式"
                        )
                        val modes = listOf(
                            Triple("asr_plus_vision", "ASR + 视觉模型", "延迟最低推荐 · 流式转写搭配任意 OpenAI 兼容视觉 API"),
                            Triple("realtime_plus_vision", "实时语音 + 独立视觉", "全双工随时打断 · 独立高精度视觉定位模型"),
                            Triple("omni_shared", "共用实时模型（未接入）", "当前预览版暂未接入单通道实时看屏")
                        )
                        modes.forEach { (id, title, subtitle) ->
                            ModeSelectorCard(
                                title = title,
                                subtitle = subtitle,
                                selected = draft.modeId == id,
                                enabled = id != "omni_shared",
                                onClick = {
                                    val nextSpeechProto = when (id) {
                                        "omni_shared", "realtime_plus_vision" ->
                                            if (draft.speechProtocol in setOf("system", "openai_audio", "http")) "realtime_ws" else draft.speechProtocol
                                        else ->
                                            if (draft.speechProtocol in setOf("webrtc_realtime", "webrtc")) "realtime_ws" else draft.speechProtocol
                                    }
                                    val nextPrimaryProto =
                                        if (id != "realtime_plus_vision" && draft.primaryProtocol == "realtime_stream") {
                                            "chat_completions"
                                        } else {
                                            draft.primaryProtocol
                                        }
                                    draft = draft.copy(
                                        modeId = id,
                                        speechProtocol = nextSpeechProto,
                                        primaryProtocol = nextPrimaryProto,
                                        allowRealtimeScreen = if (id == "asr_plus_vision") false else draft.allowRealtimeScreen
                                    )
                                }
                            )
                        }
                        if (draft.modeId == "omni_shared") {
                            Text(
                                text = "当前存量方案为共用实时模型（未接入）。当前预览版暂未接入单通道实时看屏，请切换至「ASR + 兼容视觉模型」或「Realtime 语音 + 独立视觉」。",
                                style = MaterialTheme.typography.bodySmall,
                                color = palette.statusAmber
                            )
                        } else {
                            Text(
                                text = "当前预览版暂未接入单通道实时看屏，请使用「ASR + 兼容视觉模型」或「Realtime 语音 + 独立视觉」。",
                                style = MaterialTheme.typography.bodySmall,
                                color = palette.quiet
                            )
                        }
                    }

                    // Quick drill-down rows
                    AirCueCard(padding = 8.dp, spacing = 2.dp) {
                        ConfigDrillRow(
                            iconRes = R.drawable.ic_waveform,
                            title = if (draft.modeId == "asr_plus_vision") "语音识别（ASR）" else "实时语音通道",
                            value = draft.speechModel.ifBlank { "点击配置接口与模型" },
                            badge = speechProtocolTitle(draft.speechProtocol),
                            onClick = { subPage = ConfigSubPage.SPEECH }
                        )
                        HorizontalDivider(color = palette.rule, thickness = 0.7.dp, modifier = Modifier.padding(horizontal = 8.dp))
                        ConfigDrillRow(
                            iconRes = R.drawable.ic_target,
                            title = "视觉模型与坐标系校准",
                            value = draft.primaryModel.ifBlank { "点击配置视觉模型与预设" },
                            badge = coordinateModeLabel(draft.coordinateMode),
                            onClick = { subPage = ConfigSubPage.VISION }
                        )
                        HorizontalDivider(color = palette.rule, thickness = 0.7.dp, modifier = Modifier.padding(horizontal = 8.dp))
                        ConfigDrillRow(
                            iconRes = R.drawable.ic_brain,
                            title = "高级设置、安全与偏好记忆",
                            value = "思考等级 · DualBrain · 长期记忆 · 受控粘贴",
                            badge = if (draft.dualBrainEnabled) "双脑开" else "单脑",
                            onClick = { subPage = ConfigSubPage.ADVANCED }
                        )
                    }

                    // Coordinate calibration quick card right on overview too
                    CoordinateCalibrationCard(
                        coordinateMode = draft.coordinateMode,
                        calibrationState = state.calibrationState,
                        calibrationMessage = state.calibrationMessage,
                        isSessionLocked = isSessionLocked,
                        onSelectMode = { mode ->
                            draft = draft.copy(coordinateMode = mode)
                            hideSaveError = true
                            if (!hasChanges && !isSessionLocked) {
                                pendingCoordToggleTarget = mode
                                onToggleCoordinateMode(mode)
                            }
                        },
                        onSwitchAndReportOffset = { nextMode ->
                            if (!isSessionLocked) {
                                pendingCoordToggleTarget = nextMode
                                draft = draft.copy(coordinateMode = nextMode)
                                baseline = baseline.copy(coordinateMode = nextMode)
                                onToggleCoordinateMode(nextMode)
                                onReportCalibrationFeedback(true)
                            }
                        },
                        onRunCalibration = onRunCalibrationTest,
                        onFeedback = onReportCalibrationFeedback
                    )
                }

                ConfigSubPage.SPEECH -> {
                    AirCueCard(padding = 14.dp, spacing = 10.dp) {
                        SectionTitleBadge(
                            iconRes = R.drawable.ic_waveform,
                            title = "语音协议与通道"
                        )
                        val isRealtimeMode = draft.modeId == "omni_shared" || draft.modeId == "realtime_plus_vision"
                        val protocols = listOf(
                            Triple("realtime_ws", "Realtime WS", true),
                            Triple("openai_audio", "HTTP 分段", !isRealtimeMode),
                            Triple("system", "系统听写", !isRealtimeMode),
                            Triple("webrtc_realtime", "WebRTC（未接入）", false)
                        )
                        FlowRow(
                            horizontalArrangement = Arrangement.spacedBy(8.dp),
                            verticalArrangement = Arrangement.spacedBy(8.dp)
                        ) {
                            protocols.forEach { (id, label, enabled) ->
                                OptionChip(
                                    label = label,
                                    selected = draft.speechProtocol == id,
                                    enabled = enabled,
                                    onClick = {
                                        draft = draft.copy(speechProtocol = id)
                                        hideSaveError = true
                                    }
                                )
                            }
                        }
                        if (draft.speechProtocol == "webrtc_realtime") {
                            Text(
                                text = "当前方案已设为 WebRTC（未接入），预览版暂不支持 WebRTC 实时传输；请改选 Realtime WS、HTTP 分段或系统听写，避免无声降级。",
                                style = MaterialTheme.typography.bodySmall,
                                color = palette.statusAmber
                            )
                        } else if (isRealtimeMode && draft.speechProtocol in setOf("system", "openai_audio")) {
                            Text(
                                text = "当前实时语音组合模式不支持系统听写或 HTTP 分段，请改选 Realtime WS 后保存。",
                                style = MaterialTheme.typography.bodySmall,
                                color = palette.statusAmber
                            )
                        } else {
                            Text(
                                text = if (isRealtimeMode) {
                                    "当前为实时语音组合模式，HTTP 分段与系统听写已禁用；且预览版暂不支持 WebRTC 实时传输。"
                                } else {
                                    "当前预览版暂不支持 WebRTC 实时传输（WebRTC 选项已置灰），请使用 Realtime WS 或 HTTP 分段。"
                                },
                                style = MaterialTheme.typography.bodySmall,
                                color = palette.quiet
                            )
                        }

                        if (draft.speechProtocol == "system") {
                            Text(
                                text = "系统听写仅作应急兜底：受系统提示音与 ERROR_RECOGNIZER_BUSY 限制，无需填写独立语音密钥。",
                                style = MaterialTheme.typography.bodySmall,
                                color = palette.quiet
                            )
                        } else {
                            val isDraftArkLlmHost = draft.speechProtocol == "realtime_ws" &&
                                isExactArkLlmHost(draft.speechEndpoint)
                            val isSavedArkLlmHost = state.speechProtocol == "realtime_ws" &&
                                isExactArkLlmHost(state.speechEndpoint)
                            if (draft.speechProtocol == "realtime_ws") {
                                FlowRow(
                                    horizontalArrangement = Arrangement.spacedBy(8.dp),
                                    verticalArrangement = Arrangement.spacedBy(8.dp)
                                ) {
                                    OptionChip(
                                        label = "填入豆包官方语音 WS",
                                        selected = isExactOfficialArkSpeechHost(draft.speechEndpoint),
                                        onClick = {
                                            draft = draft.copy(
                                                speechEndpoint = "https://openspeech.bytedance.com",
                                                speechModel = draft.speechModel.ifBlank { "bigmodel" }
                                            )
                                        }
                                    )
                                }
                            }
                            OutlinedTextField(
                                value = draft.speechEndpoint,
                                onValueChange = { nextUrl ->
                                    if (endpointOriginForKey(draft.speechEndpoint) != endpointOriginForKey(nextUrl)) {
                                        speechKeyDraft = ""
                                        clearSpeechKeyFlag = false
                                    }
                                    draft = draft.copy(speechEndpoint = nextUrl)
                                    hideSaveError = true
                                },
                                label = { Text("语音服务地址（留空复用视觉地址）") },
                                placeholder = { Text("https://…") },
                                singleLine = true,
                                modifier = Modifier.fillMaxWidth(),
                                shape = RoundedCornerShape(11.dp)
                            )
                            if (isDraftArkLlmHost) {
                                Column(
                                    modifier = Modifier
                                        .fillMaxWidth()
                                        .clip(RoundedCornerShape(10.dp))
                                        .background(palette.statusAmber.copy(alpha = 0.12f))
                                        .border(1.dp, palette.statusAmber.copy(alpha = 0.4f), RoundedCornerShape(10.dp))
                                        .padding(10.dp),
                                    verticalArrangement = Arrangement.spacedBy(8.dp)
                                ) {
                                    Text(
                                        text = "检测到填写的是火山方舟大模型地址 (ark.cn-beijing.volces.com)，它不支持双向流式语音 WS（会报 404）。如需使用豆包语音，请显式切换为官方语音地址 https://openspeech.bytedance.com。",
                                        style = MaterialTheme.typography.bodySmall,
                                        color = palette.statusAmber
                                    )
                                    if (isSavedArkLlmHost) {
                                        SoftButton(
                                            text = "切至官方地址并迁移语音密钥",
                                            emphasis = true,
                                            enabled = !isSessionLocked,
                                            onClick = onMigrateArkSpeechToOfficial,
                                            modifier = Modifier.fillMaxWidth()
                                        )
                                    }
                                }
                            }
                            OutlinedTextField(
                                value = draft.speechModel,
                                onValueChange = {
                                    draft = draft.copy(speechModel = it)
                                    hideSaveError = true
                                },
                                label = { Text("语音模型 ID") },
                                placeholder = { Text("例如 qwen-audio-3.1-asr-flash-streaming") },
                                singleLine = true,
                                modifier = Modifier.fillMaxWidth(),
                                shape = RoundedCornerShape(11.dp)
                            )
                            val sharesDraftPrimaryEndpoint = speechSharesPrimaryEndpoint(
                                primaryEndpoint = draft.primaryEndpoint,
                                speechEndpoint = draft.speechEndpoint
                            )
                            val savedEffectiveSpeechEndpoint = state.speechEndpoint.ifBlank { state.primaryEndpoint }
                            val draftEffectiveSpeechEndpoint = draft.speechEndpoint.ifBlank { draft.primaryEndpoint }
                            val savedNorm = normalizeEndpointForKeyComparison(savedEffectiveSpeechEndpoint)
                            val draftNorm = normalizeEndpointForKeyComparison(draftEffectiveSpeechEndpoint)
                            val hasSavedDedicatedKeyForDraft = state.hasDedicatedSpeechKey &&
                                savedNorm != null && savedNorm == draftNorm
                            MaskedApiKeyField(
                                label = "语音 API 密钥（仅写入，永不回显）",
                                draftValue = speechKeyDraft,
                                onValueChange = {
                                    speechKeyDraft = it
                                    clearSpeechKeyFlag = false
                                    hideSaveError = true
                                },
                                statusHint = when {
                                    clearSpeechKeyFlag -> "保存后将清除独立语音密钥"
                                    hasSavedDedicatedKeyForDraft -> "已在本机加密保存独立密钥，留空保留"
                                    sharesDraftPrimaryEndpoint -> "留空将自动复用当前主密钥地址"
                                    else -> "语音地址与主地址不同，请粘贴独立语音密钥（仅保存在 Android Keystore 加密存储）"
                                },
                                canClearSaved = hasSavedDedicatedKeyForDraft && speechKeyDraft.isEmpty() && !clearSpeechKeyFlag,
                                onClearSaved = { confirmClearKeySlot = "speech" }
                            )
                        }
                    }
                }

                ConfigSubPage.VISION -> {
                    // Presets card
                    AirCueCard(padding = 14.dp, spacing = 10.dp) {
                        SectionTitleBadge(
                            iconRes = R.drawable.ic_sparkles,
                            title = "常用服务商与模型预设"
                        )
                        FlowRow(
                            horizontalArrangement = Arrangement.spacedBy(8.dp),
                            verticalArrangement = Arrangement.spacedBy(8.dp)
                        ) {
                            DefaultModelPresets.forEach { preset ->
                                OptionChip(
                                    label = preset.label,
                                    selected = if (preset.authMode == "chatgpt_subscription") {
                                        draft.authMode == "chatgpt_subscription"
                                    } else {
                                        draft.authMode != "chatgpt_subscription" &&
                                            draft.primaryModel == preset.modelId &&
                                            draft.primaryEndpoint == preset.endpoint
                                    },
                                    onClick = {
                                        if (preset.authMode == "chatgpt_subscription" && draft.authMode != "chatgpt_subscription") {
                                            savedApiKeyDraftSnapshot = draft.toAuthSnapshot()
                                        } else if (preset.authMode != "chatgpt_subscription" && draft.authMode == "chatgpt_subscription") {
                                            savedSubDraftSnapshot = draft.toAuthSnapshot()
                                        }
                                        if (endpointOriginForKey(draft.primaryEndpoint) != endpointOriginForKey(preset.endpoint)) {
                                            primaryKeyDraft = ""
                                            clearPrimaryKeyFlag = false
                                        }
                                        draft = draft.copy(
                                            authMode = preset.authMode,
                                            selectedProviderId = null,
                                            primaryProtocol = preset.primaryProtocol,
                                            primaryEndpoint = preset.endpoint,
                                            primaryModel = if (preset.authMode == "chatgpt_subscription") {
                                                draft.primaryModel.takeIf { it.isNotBlank() && draft.authMode == "chatgpt_subscription" }
                                                    ?: state.chatGptAvailableModels.firstOrNull().orEmpty()
                                            } else {
                                                preset.modelId
                                            },
                                            coordinateMode = preset.coordinateMode,
                                            thinkingMode = preset.thinkingMode
                                        )
                                        hideSaveError = true
                                    }
                                )
                            }
                        }
                    }

                    // Primary vision endpoint & masked key
                    AirCueCard(padding = 14.dp, spacing = 10.dp) {
                        SectionTitleBadge(
                            iconRes = R.drawable.ic_target,
                            title = "视觉模型接口"
                        )
                        val isSubscription = draft.authMode == "chatgpt_subscription"
                        if (state.savedProviders.isNotEmpty()) {
                            Text(
                                text = "已保存的模型（点按直接切换，互不覆盖）：",
                                style = MaterialTheme.typography.bodySmall,
                                color = palette.quiet
                            )
                            FlowRow(
                                horizontalArrangement = Arrangement.spacedBy(8.dp),
                                verticalArrangement = Arrangement.spacedBy(8.dp)
                            ) {
                                state.savedProviders.forEach { sp ->
                                    val chipLabel = sp.model.ifBlank { sp.name } +
                                        if (sp.authMode == "chatgpt_subscription") " (订阅)" else ""
                                    val chipMatchesDraft = sp.isActive &&
                                        draft.authMode == sp.authMode &&
                                        draft.selectedProviderId == sp.id
                                    OptionChip(
                                        label = chipLabel,
                                        selected = chipMatchesDraft,
                                        enabled = !isSessionLocked,
                                        onClick = {
                                            if (!sp.isActive) {
                                                runOrConfirmDiscard { onSelectProvider(sp.id) }
                                            } else if (!chipMatchesDraft) {
                                                if (draft.authMode == "chatgpt_subscription") {
                                                    savedSubDraftSnapshot = draft.toAuthSnapshot()
                                                } else {
                                                    savedApiKeyDraftSnapshot = draft.toAuthSnapshot()
                                                }
                                                if (endpointOriginForKey(draft.primaryEndpoint) != endpointOriginForKey(sp.endpoint)) {
                                                    primaryKeyDraft = ""
                                                    clearPrimaryKeyFlag = false
                                                }
                                                draft = draft.copy(
                                                    authMode = sp.authMode,
                                                    selectedProviderId = sp.id,
                                                    primaryEndpoint = sp.endpoint,
                                                    primaryModel = sp.model,
                                                    primaryProtocol = sp.protocol,
                                                    coordinateMode = sp.coordinateMode,
                                                    thinkingMode = sp.thinkingMode
                                                )
                                                hideSaveError = true
                                            }
                                        }
                                    )
                                }
                            }
                            HorizontalDivider(color = palette.rule, thickness = 0.7.dp)
                        }
                        FlowRow(
                            horizontalArrangement = Arrangement.spacedBy(8.dp),
                            verticalArrangement = Arrangement.spacedBy(8.dp)
                        ) {
                            OptionChip(
                                label = "API 密钥",
                                selected = !isSubscription,
                                onClick = {
                                    if (isSubscription) {
                                        savedSubDraftSnapshot = draft.toAuthSnapshot()
                                        val restored = savedApiKeyDraftSnapshot?.let { draft.applyAuthSnapshot(it) }
                                            ?: state.savedProviders.firstOrNull { it.authMode == "api_key" }?.let { sp ->
                                                draft.copy(
                                                    authMode = "api_key",
                                                    selectedProviderId = sp.id,
                                                    primaryEndpoint = sp.endpoint,
                                                    primaryModel = sp.model,
                                                    primaryProtocol = sp.protocol,
                                                    coordinateMode = sp.coordinateMode,
                                                    thinkingMode = sp.thinkingMode
                                                )
                                            }
                                        draft = restored ?: draft.copy(authMode = "api_key", selectedProviderId = null)
                                        hideSaveError = true
                                    }
                                }
                            )
                            OptionChip(
                                label = "GPT 订阅",
                                selected = isSubscription,
                                onClick = {
                                    if (!isSubscription) {
                                        savedApiKeyDraftSnapshot = draft.toAuthSnapshot()
                                        val existingSub = state.savedProviders.firstOrNull { it.authMode == "chatgpt_subscription" }
                                        draft = savedSubDraftSnapshot?.let { draft.applyAuthSnapshot(it).copy(thinkingMode = "off") }
                                            ?: draft.copy(
                                                authMode = "chatgpt_subscription",
                                                selectedProviderId = existingSub?.id,
                                                primaryProtocol = "responses",
                                                primaryEndpoint = "https://api.openai.com/v1",
                                                primaryModel = existingSub?.model ?: state.chatGptAvailableModels.firstOrNull().orEmpty(),
                                                thinkingMode = "off"
                                            )
                                        hideSaveError = true
                                    }
                                }
                            )
                        }
                        if (isSubscription) {
                            Column(
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .clip(RoundedCornerShape(12.dp))
                                    .background(palette.tile)
                                    .border(0.7.dp, palette.rule, RoundedCornerShape(12.dp))
                                    .padding(12.dp),
                                verticalArrangement = Arrangement.spacedBy(8.dp)
                            ) {
                                val statusText = when {
                                    state.chatGptIsAuthenticating -> "等待浏览器完成授权…"
                                    state.chatGptStoppedReason != null -> "已暂停"
                                    state.chatGptSignedIn && state.chatGptHasDirectScope -> "已登录" + if (state.chatGptEmail.isNotBlank()) " · ${state.chatGptEmail}" else ""
                                    state.chatGptSignedIn -> "缺少订阅调用授权"
                                    else -> "未登录 ChatGPT"
                                }
                                Text(
                                    text = "订阅状态：$statusText",
                                    style = MaterialTheme.typography.bodyMedium,
                                    fontWeight = FontWeight.Medium,
                                    color = when {
                                        state.chatGptStoppedReason != null -> palette.statusAmber
                                        state.chatGptSignedIn && state.chatGptHasDirectScope -> palette.link
                                        else -> palette.ink
                                    }
                                )
                                Text(
                                    text = "点击登录将打开系统浏览器完成授权（回调 127.0.0.1），完成后返回 AirCue；令牌由 Android Keystore 加密保存，仅直连官方 api.openai.com/v1/responses。",
                                    style = MaterialTheme.typography.bodySmall,
                                    color = palette.quiet
                                )
                                (state.chatGptStoppedReason ?: state.chatGptActionError ?: state.chatGptModelsError)?.let { err ->
                                    Text(
                                        text = err,
                                        style = MaterialTheme.typography.bodySmall,
                                        color = palette.statusAmber
                                    )
                                }
                                FlowRow(
                                    horizontalArrangement = Arrangement.spacedBy(8.dp),
                                    verticalArrangement = Arrangement.spacedBy(8.dp)
                                ) {
                                    if (state.chatGptIsAuthenticating) {
                                        SoftButton(
                                            text = "取消登录",
                                            danger = true,
                                            onClick = onCancelChatGptLogin
                                        )
                                    } else {
                                        PrimaryButton(
                                            text = if (state.chatGptSignedIn) "重新登录" else "浏览器登录 ChatGPT",
                                            enabled = !isSessionLocked,
                                            onClick = { onLoginChatGptSubscription(false) }
                                        )
                                        if (state.chatGptSignedIn) {
                                            SoftButton(
                                                text = "切换账号",
                                                enabled = !isSessionLocked,
                                                onClick = { onLoginChatGptSubscription(true) }
                                            )
                                            SoftButton(
                                                text = "拉取订阅模型",
                                                enabled = !isSessionLocked,
                                                onClick = onRefreshChatGptModels
                                            )
                                            SoftButton(
                                                text = "退出登录",
                                                danger = true,
                                                enabled = !isSessionLocked,
                                                onClick = onLogoutChatGptSubscription
                                            )
                                        }
                                    }
                                }
                                if (state.chatGptAvailableModels.isNotEmpty()) {
                                    Text(
                                        text = "可选订阅模型（点击填入）：",
                                        style = MaterialTheme.typography.bodySmall,
                                        color = palette.quiet
                                    )
                                    FlowRow(
                                        horizontalArrangement = Arrangement.spacedBy(8.dp),
                                        verticalArrangement = Arrangement.spacedBy(8.dp)
                                    ) {
                                        state.chatGptAvailableModels.forEach { slug ->
                                            OptionChip(
                                                label = slug,
                                                selected = draft.primaryModel == slug,
                                                onClick = { draft = draft.copy(primaryModel = slug) }
                                            )
                                        }
                                    }
                                }
                            }
                            OutlinedTextField(
                                value = draft.primaryModel,
                                onValueChange = {
                                    draft = draft.copy(primaryModel = it, selectedProviderId = null)
                                    hideSaveError = true
                                },
                                label = { Text("订阅模型 ID（登录后可点击拉取）") },
                                placeholder = { Text("例如 gpt-6.1-terra") },
                                singleLine = true,
                                modifier = Modifier.fillMaxWidth(),
                                shape = RoundedCornerShape(11.dp)
                            )
                        } else {
                            val allowsRealtimeVisionProto = draft.modeId == "realtime_plus_vision"
                            FlowRow(
                                horizontalArrangement = Arrangement.spacedBy(8.dp),
                                verticalArrangement = Arrangement.spacedBy(8.dp)
                            ) {
                                listOf(
                                    Triple("chat_completions", "Chat", true),
                                    Triple("responses", "Responses", true),
                                    Triple("realtime_stream", "WebSocket", allowsRealtimeVisionProto)
                                ).forEach { (id, label, enabled) ->
                                    OptionChip(
                                        label = label,
                                        selected = draft.primaryProtocol == id,
                                        enabled = enabled,
                                        onClick = { draft = draft.copy(primaryProtocol = id) }
                                    )
                                }
                            }
                            if (!allowsRealtimeVisionProto) {
                                Text(
                                    text = if (draft.primaryProtocol == "realtime_stream") {
                                        "当前方案选择了 WebSocket 实时视觉协议，但未处于「实时语音 + 独立视觉」模式。请改选 Chat / Responses，或切至「实时语音 + 独立视觉」并配合独立 HTTP 定位模型。"
                                    } else {
                                        "WebSocket 仅在「实时语音 + 独立视觉」模式下可选，需配合独立 HTTP 定位模型。"
                                    },
                                    style = MaterialTheme.typography.bodySmall,
                                    color = if (draft.primaryProtocol == "realtime_stream") palette.statusAmber else palette.quiet
                                )
                            }
                            OutlinedTextField(
                                value = draft.primaryEndpoint,
                                onValueChange = { nextUrl ->
                                    if (endpointOriginForKey(draft.primaryEndpoint) != endpointOriginForKey(nextUrl)) {
                                        primaryKeyDraft = ""
                                        clearPrimaryKeyFlag = false
                                    }
                                    draft = draft.copy(primaryEndpoint = nextUrl, selectedProviderId = null)
                                    hideSaveError = true
                                },
                                label = { Text("服务地址（HTTPS，本机调试仅限 127.0.0.1）") },
                                placeholder = { Text("https://…/v1") },
                                singleLine = true,
                                modifier = Modifier.fillMaxWidth(),
                                shape = RoundedCornerShape(11.dp)
                            )
                            OutlinedTextField(
                                value = draft.primaryModel,
                                onValueChange = {
                                    draft = draft.copy(primaryModel = it, selectedProviderId = null)
                                    hideSaveError = true
                                },
                                label = { Text("模型 ID") },
                                placeholder = { Text("例如 deepseek-v4-flash / qwen3-vl-plus") },
                                singleLine = true,
                                modifier = Modifier.fillMaxWidth(),
                                shape = RoundedCornerShape(11.dp)
                            )
                            MaskedApiKeyField(
                                label = "API 密钥（仅写入，永不回显）",
                                draftValue = primaryKeyDraft,
                                onValueChange = {
                                    primaryKeyDraft = it
                                    clearPrimaryKeyFlag = false
                                    hideSaveError = true
                                },
                                statusHint = when {
                                    clearPrimaryKeyFlag -> "保存后将清除已保存主密钥"
                                    state.hasSavedPrimaryKey -> "已在本机 Keystore 加密保存，留空保留"
                                    draft.primaryEndpoint.contains("127.0.0.1") || draft.primaryEndpoint.contains("localhost") ->
                                        "本机调试服务可留空"
                                    else -> "密钥仅存本机私有存储，不进入日志、备份或剪贴板"
                                },
                                canClearSaved = state.hasSavedPrimaryKey && primaryKeyDraft.isEmpty() && !clearPrimaryKeyFlag,
                                onClearSaved = { confirmClearKeySlot = "primary" }
                            )
                        }

                        if (draft.modeId == "realtime_plus_vision") {
                            HorizontalDivider(color = palette.rule, thickness = 0.7.dp)
                            OutlinedTextField(
                                value = draft.groundingEndpoint,
                                onValueChange = { draft = draft.copy(groundingEndpoint = it) },
                                label = { Text("独立定位地址（选填）") },
                                singleLine = true,
                                modifier = Modifier.fillMaxWidth(),
                                shape = RoundedCornerShape(11.dp)
                            )
                            OutlinedTextField(
                                value = draft.groundingModel,
                                onValueChange = { draft = draft.copy(groundingModel = it) },
                                label = { Text("独立定位模型 ID（选填）") },
                                singleLine = true,
                                modifier = Modifier.fillMaxWidth(),
                                shape = RoundedCornerShape(11.dp)
                            )
                        }
                    }

                    AirCueCard(padding = 14.dp, spacing = 10.dp) {
                        SectionTitleBadge(
                            iconRes = R.drawable.ic_layers,
                            title = "画面速度与清晰度"
                        )
                        FlowRow(
                            horizontalArrangement = Arrangement.spacedBy(8.dp),
                            verticalArrangement = Arrangement.spacedBy(8.dp)
                        ) {
                            listOf(
                                "fast" to "快速 1120px",
                                "balanced" to "均衡 1280px",
                                "precise" to "精细 1568px"
                            ).forEach { (id, label) ->
                                OptionChip(
                                    label = label,
                                    selected = draft.pace == id,
                                    onClick = { draft = draft.copy(pace = id) }
                                )
                            }
                        }
                        Text(
                            text = "默认均衡 1280px；快速档降低上传耗时与 Token，精细档适合小字密集页面。",
                            style = MaterialTheme.typography.bodySmall,
                            color = palette.quiet
                        )
                    }

                    CoordinateCalibrationCard(
                        coordinateMode = draft.coordinateMode,
                        calibrationState = state.calibrationState,
                        calibrationMessage = state.calibrationMessage,
                        isSessionLocked = isSessionLocked,
                        onSelectMode = { mode ->
                            draft = draft.copy(coordinateMode = mode)
                            hideSaveError = true
                        },
                        onSwitchAndReportOffset = { nextMode ->
                            if (!isSessionLocked) {
                                pendingCoordToggleTarget = nextMode
                                draft = draft.copy(coordinateMode = nextMode)
                                baseline = baseline.copy(coordinateMode = nextMode)
                                onToggleCoordinateMode(nextMode)
                                onReportCalibrationFeedback(true)
                            }
                        },
                        onRunCalibration = onRunCalibrationTest,
                        onFeedback = onReportCalibrationFeedback
                    )
                }

                ConfigSubPage.ADVANCED -> {
                    AirCueCard(padding = 14.dp, spacing = 10.dp) {
                        SectionTitleBadge(
                            iconRes = R.drawable.ic_brain,
                            title = "思考等级与双脑协同"
                        )
                        FlowRow(
                            horizontalArrangement = Arrangement.spacedBy(8.dp),
                            verticalArrangement = Arrangement.spacedBy(8.dp)
                        ) {
                            listOf(
                                "off" to "关闭（快）",
                                "providerDefault" to "服务默认",
                                "low" to "低思考",
                                "medium" to "中思考",
                                "high" to "高思考"
                            ).forEach { (id, label) ->
                                OptionChip(
                                    label = label,
                                    selected = draft.thinkingMode == id,
                                    onClick = {
                                        draft = draft.copy(thinkingMode = id)
                                        hideSaveError = true
                                    }
                                )
                            }
                        }
                        SwitchSettingRow(
                            title = "启用 DualBrain 快慢双脑",
                            subtitle = "实验项：当前预览版尚未接入主执行循环。预留用于常规路径低延迟直出、连续点偏或循环停滞时复用 SharedKV 前缀按需反思校准。",
                            checked = draft.dualBrainEnabled,
                            onCheckedChange = { draft = draft.copy(dualBrainEnabled = it) }
                        )
                        HorizontalDivider(color = palette.rule, thickness = 0.7.dp)
                        SwitchSettingRow(
                            title = "严格安全模式",
                            subtitle = "对更多状态变更操作（如快捷设置、返回、批量输入）弹出人工确认。",
                            checked = draft.strictMode,
                            onCheckedChange = { draft = draft.copy(strictMode = it) }
                        )
                        HorizontalDivider(color = palette.rule, thickness = 0.7.dp)
                        SwitchSettingRow(
                            title = "允许受控粘贴中文输入兜底",
                            subtitle = "仅在原生 SET_TEXT 失败且非敏感输入框时使用；Android 12+ 可能触发系统粘贴提示，操作后自动还原。",
                            checked = draft.controlledPasteEnabled,
                            onCheckedChange = { draft = draft.copy(controlledPasteEnabled = it) }
                        )
                        HorizontalDivider(color = palette.rule, thickness = 0.7.dp)
                        SwitchSettingRow(
                            title = "执行结果语音播报",
                            subtitle = "默认关闭；仅语音下发且未静音时播报，打字下发始终静音",
                            checked = draft.speakWhileExecuting,
                            onCheckedChange = { draft = draft.copy(speakWhileExecuting = it) }
                        )
                        HorizontalDivider(color = palette.rule, thickness = 0.7.dp)
                        SwitchSettingRow(
                            title = "实验性硬件回声消除（P4）",
                            subtitle = "默认使用 VOICE_RECOGNITION + 外放门控。开启后将切通话模式并挂载硬件 AEC，漏回声将自动回退。当前：${state.audioRouteLabel}",
                            checked = draft.experimentalHardwareAec,
                            onCheckedChange = { draft = draft.copy(experimentalHardwareAec = it) }
                        )
                    }

                    // Long-term preference memory CRUD
                    AirCueCard(padding = 14.dp, spacing = 10.dp) {
                        Row(
                            modifier = Modifier.fillMaxWidth(),
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.SpaceBetween
                        ) {
                            SectionTitleBadge(
                                iconRes = R.drawable.ic_sparkles,
                                title = "长期偏好记忆（本地）"
                            )
                            if (state.memories.isNotEmpty()) {
                                SoftButton(
                                    text = "清空",
                                    danger = true,
                                    enabled = !isSessionLocked,
                                    onClick = {
                                        hideSaveError = true
                                        onClearMemories()
                                    }
                                )
                            }
                        }
                        SwitchSettingRow(
                            title = "启用长期偏好记忆",
                            subtitle = "开启后，以下偏好记忆会随非敏感指令上下文发送给当前模型；关闭后仅保留本地条目，不再注入模型提示词。",
                            checked = draft.longTermMemoryEnabled,
                            onCheckedChange = { draft = draft.copy(longTermMemoryEnabled = it) }
                        )
                        HorizontalDivider(color = palette.rule, thickness = 0.7.dp)
                        Text(
                            text = "仅保存稳定的交互习惯与工具偏好（切勿写入密码/密钥/地址），任务执行时按需召回。",
                            style = MaterialTheme.typography.bodySmall,
                            color = palette.quiet
                        )
                        Row(
                            modifier = Modifier.fillMaxWidth(),
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.spacedBy(8.dp)
                        ) {
                            OutlinedTextField(
                                value = newMemoryText,
                                onValueChange = {
                                    newMemoryText = it
                                    hideSaveError = true
                                },
                                enabled = !isSessionLocked,
                                placeholder = { Text("例如：打开视频时默认调小音量") },
                                singleLine = true,
                                modifier = Modifier.weight(1f),
                                shape = RoundedCornerShape(11.dp)
                            )
                            SoftButton(
                                text = "添加",
                                emphasis = true,
                                enabled = !isSessionLocked && newMemoryText.trim().length >= 3,
                                onClick = {
                                    hideSaveError = false
                                    onAddMemory(newMemoryText.trim())
                                    newMemoryText = ""
                                }
                            )
                        }
                        if (state.memories.isEmpty()) {
                            Text(
                                text = "暂无保存的偏好记忆。",
                                style = MaterialTheme.typography.bodySmall,
                                color = palette.quiet
                            )
                        } else {
                            state.memories.forEachIndexed { idx, item ->
                                if (idx > 0) HorizontalDivider(color = palette.rule, thickness = 0.7.dp)
                                Row(
                                    modifier = Modifier
                                        .fillMaxWidth()
                                        .padding(vertical = 4.dp),
                                    verticalAlignment = Alignment.CenterVertically,
                                    horizontalArrangement = Arrangement.spacedBy(8.dp)
                                ) {
                                    Text(
                                        text = item.content,
                                        style = MaterialTheme.typography.bodySmall,
                                        color = palette.ink,
                                        modifier = Modifier.weight(1f)
                                    )
                                    Box(
                                        modifier = Modifier
                                            .size(32.dp)
                                            .clip(CircleShape)
                                            .clickable(enabled = !isSessionLocked, role = Role.Button) {
                                                hideSaveError = true
                                                onDeleteMemory(item.id)
                                            }
                                            .semantics { contentDescription = "删除该条记忆" },
                                        contentAlignment = Alignment.Center
                                    ) {
                                        Icon(
                                            painter = painterResource(R.drawable.ic_close),
                                            contentDescription = null,
                                            tint = palette.quiet,
                                            modifier = Modifier.size(14.dp)
                                        )
                                    }
                                }
                            }
                        }
                    }
                }
            }

            Spacer(Modifier.height(6.dp))
        }

        // Sticky Save / Revert Bar
        HorizontalDivider(color = palette.rule, thickness = 0.7.dp)
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .background(palette.tile)
                .padding(horizontal = 16.dp, vertical = 10.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(8.dp)
        ) {
            val visibleSaveError = if (hideSaveError) null else state.saveError
            Text(
                text = when {
                    isSessionLocked -> "停止聆听或任务后可保存"
                    visibleSaveError != null -> visibleSaveError
                    state.saveSuccess != null -> state.saveSuccess
                    hasChanges -> "有未保存的修改"
                    else -> "密钥仅存本机加密区"
                },
                style = MaterialTheme.typography.bodySmall,
                color = when {
                    isSessionLocked || visibleSaveError != null -> palette.statusAmber
                    state.saveSuccess != null -> palette.link
                    else -> palette.quiet
                },
                maxLines = 2,
                overflow = TextOverflow.Ellipsis,
                modifier = Modifier.weight(1f)
            )
            SoftButton(
                text = "还原",
                enabled = hasChanges,
                onClick = {
                    draft = baseline
                    primaryKeyDraft = ""
                    speechKeyDraft = ""
                    clearPrimaryKeyFlag = false
                    clearSpeechKeyFlag = false
                    savedApiKeyDraftSnapshot = null
                    savedSubDraftSnapshot = null
                    hideSaveError = true
                }
            )
            PrimaryButton(
                text = "保存并启用",
                enabled = !isSessionLocked && draft.name.trim().isNotEmpty(),
                onClick = {
                    val submitted = ProfileEditDraft(
                        name = draft.name.trim(),
                        modeId = draft.modeId,
                        primaryEndpoint = draft.primaryEndpoint.trim(),
                        primaryModel = draft.primaryModel.trim(),
                        primaryProtocol = draft.primaryProtocol,
                        speechEndpoint = draft.speechEndpoint.trim(),
                        speechModel = draft.speechModel.trim(),
                        speechProtocol = draft.speechProtocol,
                        groundingEndpoint = draft.groundingEndpoint.trim(),
                        groundingModel = draft.groundingModel.trim(),
                        coordinateMode = draft.coordinateMode,
                        thinkingMode = draft.thinkingMode,
                        dualBrainEnabled = draft.dualBrainEnabled,
                        strictMode = draft.strictMode,
                        controlledPasteEnabled = draft.controlledPasteEnabled,
                        experimentalHardwareAec = draft.experimentalHardwareAec,
                        allowRealtimeScreen = draft.allowRealtimeScreen,
                        newPrimaryApiKey = primaryKeyDraft.trim().takeIf { it.isNotEmpty() },
                        newSpeechApiKey = speechKeyDraft.trim().takeIf { it.isNotEmpty() },
                        clearPrimaryApiKey = clearPrimaryKeyFlag,
                        clearSpeechApiKey = clearSpeechKeyFlag,
                        longTermMemoryEnabled = draft.longTermMemoryEnabled,
                        speakWhileExecuting = draft.speakWhileExecuting,
                        pace = draft.pace,
                        authMode = draft.authMode,
                        selectedProviderId = draft.selectedProviderId
                    )
                    // Do not prematurely wipe key drafts or clear flags here: LaunchedEffect clears
                    // them only after state.saveSuccess / persisted fields update, so saveError keeps user input.
                    hideSaveError = false
                    onSaveProfile(submitted)
                }
            )
        }
    }

    // Confirmation dialogs
    confirmDiscardAction?.let { action ->
        AlertDialog(
            onDismissRequest = { confirmDiscardAction = null },
            title = { Text("放弃未保存的修改？") },
            text = { Text("已保存的方案与本机加密密钥都会保留。") },
            dismissButton = {
                TextButton(onClick = { confirmDiscardAction = null }) { Text("取消") }
            },
            confirmButton = {
                TextButton(onClick = {
                    confirmDiscardAction = null
                    primaryKeyDraft = ""
                    speechKeyDraft = ""
                    clearPrimaryKeyFlag = false
                    clearSpeechKeyFlag = false
                    savedApiKeyDraftSnapshot = null
                    savedSubDraftSnapshot = null
                    hideSaveError = true
                    action()
                }) { Text("放弃修改") }
            }
        )
    }

    if (confirmDeleteProfile) {
        AlertDialog(
            onDismissRequest = { confirmDeleteProfile = false },
            title = { Text("删除方案「${state.activeProfileName}」？") },
            text = { Text("仅删除方案配置，不自动删除同地址共用的加密密钥。") },
            dismissButton = {
                TextButton(onClick = { confirmDeleteProfile = false }) { Text("取消") }
            },
            confirmButton = {
                TextButton(onClick = {
                    confirmDeleteProfile = false
                    onDeleteProfile(state.activeProfileName)
                }) { Text("删除", color = palette.statusStop) }
            }
        )
    }

    confirmClearKeySlot?.let { slot ->
        AlertDialog(
            onDismissRequest = { confirmClearKeySlot = null },
            title = { Text("标记清除已保存密钥？") },
            text = { Text("点击「保存并启用」后将清除该接口在本机加密区保存的密钥，其他共用此地址的方案也会受影响。") },
            dismissButton = {
                TextButton(onClick = { confirmClearKeySlot = null }) { Text("取消") }
            },
            confirmButton = {
                TextButton(onClick = {
                    if (slot == "speech") clearSpeechKeyFlag = true else clearPrimaryKeyFlag = true
                    confirmClearKeySlot = null
                }) { Text("确认清除", color = palette.statusStop) }
            }
        )
    }
}

@Composable
private fun MaskedApiKeyField(
    label: String,
    draftValue: String,
    onValueChange: (String) -> Unit,
    statusHint: String,
    canClearSaved: Boolean,
    onClearSaved: () -> Unit
) {
    val palette = AirCueThemeDefaults.palette
    Column(verticalArrangement = Arrangement.spacedBy(5.dp)) {
        // Always PasswordVisualTransformation: never echoed in plaintext, no reveal button.
        OutlinedTextField(
            value = draftValue,
            onValueChange = onValueChange,
            label = { Text(label) },
            visualTransformation = PasswordVisualTransformation(),
            singleLine = true,
            modifier = Modifier.fillMaxWidth(),
            shape = RoundedCornerShape(11.dp),
            leadingIcon = {
                Icon(
                    painter = painterResource(R.drawable.ic_lock),
                    contentDescription = null,
                    tint = palette.quiet,
                    modifier = Modifier.size(16.dp)
                )
            }
        )
        Row(
            modifier = Modifier.fillMaxWidth(),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.SpaceBetween
        ) {
            Text(
                text = statusHint,
                style = MaterialTheme.typography.bodySmall,
                color = palette.quiet,
                modifier = Modifier.weight(1f)
            )
            if (canClearSaved) {
                SoftButton(
                    text = "清除密钥",
                    danger = true,
                    onClick = onClearSaved
                )
            }
        }
    }
}

@Composable
private fun CoordinateCalibrationCard(
    coordinateMode: String,
    calibrationState: CalibrationTestState,
    calibrationMessage: String,
    onSelectMode: (String) -> Unit,
    onSwitchAndReportOffset: (nextMode: String) -> Unit,
    onRunCalibration: () -> Unit,
    onFeedback: (offsetSuspected: Boolean) -> Unit,
    isSessionLocked: Boolean = false
) {
    val palette = AirCueThemeDefaults.palette
    val isPixels = coordinateMode == "IMAGE_PIXELS"

    AirCueCard(padding = 14.dp, spacing = 10.dp) {
        SectionTitleBadge(
            iconRes = R.drawable.ic_target,
            title = "坐标系与落点偏移试标测试"
        )

        Row(
            modifier = Modifier.fillMaxWidth(),
            horizontalArrangement = Arrangement.spacedBy(8.dp)
        ) {
            OptionChip(
                label = "0..1000 归一化",
                selected = !isPixels,
                enabled = !isSessionLocked,
                onClick = { onSelectMode("NORMALIZED_1000") },
                modifier = Modifier.weight(1f)
            )
            OptionChip(
                label = "原图像素 W×H",
                selected = isPixels,
                enabled = !isSessionLocked,
                onClick = { onSelectMode("IMAGE_PIXELS") },
                modifier = Modifier.weight(1f)
            )
        }

        // Visual comparison preview box
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .clip(RoundedCornerShape(12.dp))
                .background(palette.pane)
                .padding(12.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(12.dp)
        ) {
            Canvas(modifier = Modifier.size(width = 60.dp, height = 104.dp)) {
                drawRoundRect(
                    color = palette.tile,
                    cornerRadius = CornerRadius(10.dp.toPx())
                )
                drawRoundRect(
                    color = palette.accent.copy(alpha = 0.45f),
                    cornerRadius = CornerRadius(10.dp.toPx()),
                    style = Stroke(width = 1.4.dp.toPx())
                )
                // Grid lines illustrating coordinate density
                val cols = if (isPixels) 4 else 3
                val rows = if (isPixels) 7 else 5
                for (c in 1 until cols) {
                    val x = size.width * c / cols
                    drawLine(palette.rule, Offset(x, 4f), Offset(x, size.height - 4f), 1f)
                }
                for (r in 1 until rows) {
                    val y = size.height * r / rows
                    drawLine(palette.rule, Offset(4f, y), Offset(size.width - 4f, y), 1f)
                }
                val cx = size.width * 0.35f
                val cy = size.height * 0.30f
                val boxHalf = 8.dp.toPx()
                drawRoundRect(
                    color = palette.statusStop,
                    topLeft = Offset(cx - boxHalf, cy - boxHalf),
                    size = Size(boxHalf * 2f, boxHalf * 2f),
                    cornerRadius = CornerRadius(3.dp.toPx()),
                    style = Stroke(width = 1.6.dp.toPx())
                )
                drawCircle(palette.statusStop.copy(alpha = 0.16f), 5.dp.toPx(), Offset(cx, cy))
                drawLine(palette.statusStop, Offset(cx - 10f, cy), Offset(cx + 10f, cy), 2f)
                drawLine(palette.statusStop, Offset(cx, cy - 10f), Offset(cx, cy + 10f), 2f)
            }
            Column(
                modifier = Modifier.weight(1f),
                verticalArrangement = Arrangement.spacedBy(4.dp)
            ) {
                Text(
                    text = if (isPixels) "当前：原图像素 W×H" else "当前：0..1000 千分比归一化",
                    style = MaterialTheme.typography.titleSmall,
                    color = palette.ink
                )
                Text(
                    text = if (isPixels) {
                        "适用于 DeepSeek、GLM、OpenAI 等像素坐标模型；按 14px 对齐发送图直出像素，消除长屏纵横比偏移。"
                    } else {
                        "适用于豆包 Doubao、通义千问 Qwen-VL 等千分比坐标模型。"
                    },
                    style = MaterialTheme.typography.bodySmall,
                    color = palette.quiet
                )
                Text(
                    text = "若标注红框整体偏左上或右下，请切换至另一档位并复测。",
                    style = MaterialTheme.typography.labelSmall,
                    color = palette.link
                )
            }
        }

        // Calibration trial status
        val awaitingUserConfirm = calibrationState == CalibrationTestState.IDLE && calibrationMessage.isNotBlank()
        val badgeText = when {
            awaitingUserConfirm -> "待确认落点"
            calibrationState == CalibrationTestState.IDLE -> "未测试"
            calibrationState == CalibrationTestState.RUNNING -> "试标中…"
            calibrationState == CalibrationTestState.PASSED -> "落点准确"
            calibrationState == CalibrationTestState.OFFSET_SUSPECTED -> "疑似偏移"
            else -> "测试失败"
        }
        val badgeColor = when {
            awaitingUserConfirm -> palette.statusAmber
            calibrationState == CalibrationTestState.PASSED -> palette.statusOk
            calibrationState == CalibrationTestState.OFFSET_SUSPECTED -> palette.statusAmber
            calibrationState == CalibrationTestState.FAILED -> palette.statusStop
            calibrationState == CalibrationTestState.RUNNING -> palette.accent
            else -> palette.quiet
        }

        Row(
            modifier = Modifier.fillMaxWidth(),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.SpaceBetween
        ) {
            StatusPillBadge(
                text = badgeText,
                dotColor = badgeColor,
                highlighted = calibrationState != CalibrationTestState.IDLE || awaitingUserConfirm
            )
            SoftButton(
                text = "试标测试（只标不点）",
                iconRes = R.drawable.ic_target,
                emphasis = true,
                enabled = !isSessionLocked && calibrationState != CalibrationTestState.RUNNING,
                onClick = onRunCalibration
            )
        }

        if (calibrationMessage.isNotBlank()) {
            Text(
                text = calibrationMessage,
                style = MaterialTheme.typography.bodySmall,
                color = if (awaitingUserConfirm) palette.ink else palette.quiet
            )
            if (awaitingUserConfirm) {
                Text(
                    text = "红框与十字准星已绘制（4 秒后自动隐藏），请核对屏幕左上 (35%, 30%) 的落点位置后点击「标注准确」或「偏移了，换坐标系」。",
                    style = MaterialTheme.typography.labelSmall,
                    color = palette.statusAmber
                )
            }
        }

        Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            SoftButton(
                text = "标注准确",
                enabled = !isSessionLocked,
                onClick = { onFeedback(false) },
                modifier = Modifier.weight(1f)
            )
            SoftButton(
                text = "偏移了，换坐标系",
                emphasis = true,
                enabled = !isSessionLocked,
                onClick = {
                    val nextMode = if (isPixels) "NORMALIZED_1000" else "IMAGE_PIXELS"
                    onSwitchAndReportOffset(nextMode)
                },
                modifier = Modifier.weight(1f)
            )
        }
    }
}

@Composable
private fun ModeSelectorCard(
    title: String,
    subtitle: String,
    selected: Boolean,
    onClick: () -> Unit,
    enabled: Boolean = true
) {
    val palette = AirCueThemeDefaults.palette
    val containerColor = when {
        !enabled && selected -> palette.statusAmber.copy(alpha = 0.12f)
        !enabled -> palette.pane.copy(alpha = 0.45f)
        selected -> palette.accentSoft
        else -> palette.pane.copy(alpha = 0.65f)
    }
    val borderColor = when {
        !enabled && selected -> palette.statusAmber.copy(alpha = 0.55f)
        !enabled -> palette.rule.copy(alpha = 0.65f)
        selected -> palette.accent.copy(alpha = 0.7f)
        else -> palette.rule
    }
    val titleColor = if (enabled || selected) palette.ink else palette.quiet.copy(alpha = 0.65f)
    val subtitleColor = if (enabled) palette.quiet else palette.quiet.copy(alpha = 0.6f)
    Surface(
        modifier = Modifier
            .fillMaxWidth()
            .clip(RoundedCornerShape(12.dp))
            .semantics { this.selected = selected }
            .clickable(enabled = enabled, role = Role.RadioButton, onClick = onClick),
        shape = RoundedCornerShape(12.dp),
        color = containerColor,
        border = BorderStroke(
            width = if (selected) 1.2.dp else 0.7.dp,
            color = borderColor
        )
    ) {
        Row(
            modifier = Modifier.padding(horizontal = 12.dp, vertical = 11.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(10.dp)
        ) {
            Column(modifier = Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
                Text(
                    text = title,
                    style = MaterialTheme.typography.titleSmall,
                    color = titleColor
                )
                Text(
                    text = subtitle,
                    style = MaterialTheme.typography.bodySmall,
                    color = subtitleColor
                )
            }
            if (selected) {
                Icon(
                    painter = painterResource(R.drawable.ic_check_circle),
                    contentDescription = "已选中",
                    tint = if (enabled) palette.accent else palette.statusAmber,
                    modifier = Modifier.size(19.dp)
                )
            } else {
                Box(
                    modifier = Modifier
                        .size(18.dp)
                        .clip(CircleShape)
                        .border(
                            1.4.dp,
                            if (enabled) palette.quiet.copy(alpha = 0.5f) else palette.quiet.copy(alpha = 0.28f),
                            CircleShape
                        )
                )
            }
        }
    }
}

@Composable
private fun ConfigDrillRow(
    iconRes: Int,
    title: String,
    value: String,
    badge: String,
    onClick: () -> Unit
) {
    val palette = AirCueThemeDefaults.palette
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .clip(RoundedCornerShape(10.dp))
            .clickable(role = Role.Button, onClick = onClick)
            .padding(horizontal = 8.dp, vertical = 12.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(10.dp)
    ) {
        Box(
            modifier = Modifier
                .size(30.dp)
                .clip(RoundedCornerShape(8.dp))
                .background(palette.accentSoft),
            contentAlignment = Alignment.Center
        ) {
            Icon(
                painter = painterResource(iconRes),
                contentDescription = null,
                tint = palette.link,
                modifier = Modifier.size(16.dp)
            )
        }
        Column(modifier = Modifier.weight(1f)) {
            Text(
                text = title,
                style = MaterialTheme.typography.titleSmall,
                color = palette.ink,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis
            )
            Text(
                text = value,
                style = MaterialTheme.typography.bodySmall,
                color = palette.quiet,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis
            )
        }
        Text(
            text = badge,
            style = MaterialTheme.typography.labelSmall,
            color = palette.quiet
        )
        Icon(
            painter = painterResource(R.drawable.ic_chevron_right),
            contentDescription = null,
            tint = palette.quiet,
            modifier = Modifier.size(15.dp)
        )
    }
}

@Composable
private fun OptionChip(
    label: String,
    selected: Boolean,
    onClick: () -> Unit,
    modifier: Modifier = Modifier,
    enabled: Boolean = true
) {
    val palette = AirCueThemeDefaults.palette
    val containerColor = when {
        !enabled -> palette.pane.copy(alpha = 0.55f)
        selected -> palette.accentSoft
        else -> palette.pane
    }
    val borderColor = when {
        !enabled -> palette.rule.copy(alpha = 0.65f)
        selected -> palette.accent.copy(alpha = 0.65f)
        else -> palette.rule
    }
    val textColor = when {
        !enabled -> palette.quiet.copy(alpha = 0.6f)
        selected -> palette.link
        else -> palette.ink
    }
    Surface(
        modifier = modifier
            .defaultMinSize(minHeight = 38.dp)
            .clip(RoundedCornerShape(10.dp))
            .semantics { this.selected = selected }
            .clickable(enabled = enabled, role = Role.RadioButton, onClick = onClick),
        shape = RoundedCornerShape(10.dp),
        color = containerColor,
        border = BorderStroke(
            width = 0.85.dp,
            color = borderColor
        )
    ) {
        Box(
            modifier = Modifier.padding(horizontal = 12.dp, vertical = 9.dp),
            contentAlignment = Alignment.Center
        ) {
            Text(
                text = label,
                style = MaterialTheme.typography.labelMedium,
                color = textColor,
                fontWeight = if (selected && enabled) FontWeight.SemiBold else FontWeight.Medium,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis
            )
        }
    }
}

@Composable
private fun SwitchSettingRow(
    title: String,
    subtitle: String,
    checked: Boolean,
    onCheckedChange: (Boolean) -> Unit
) {
    val palette = AirCueThemeDefaults.palette
    Row(
        modifier = Modifier.fillMaxWidth(),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(12.dp)
    ) {
        Column(modifier = Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
            Text(
                text = title,
                style = MaterialTheme.typography.bodyMedium,
                fontWeight = FontWeight.Medium,
                color = palette.ink
            )
            Text(
                text = subtitle,
                style = MaterialTheme.typography.bodySmall,
                color = palette.quiet
            )
        }
        Switch(checked = checked, onCheckedChange = onCheckedChange)
    }
}
