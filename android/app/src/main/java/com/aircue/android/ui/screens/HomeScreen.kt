package com.aircue.android.ui.screens

import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ExperimentalLayoutApi
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.defaultMinSize
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.aircue.android.R
import com.aircue.android.engine.HomeUiState
import com.aircue.android.engine.PermissionHealthState
import com.aircue.android.engine.PrivacyLevel
import com.aircue.android.engine.SessionPhase
import com.aircue.android.ui.components.AirCueCard
import com.aircue.android.ui.components.SectionTitleBadge
import com.aircue.android.ui.components.SoftButton
import com.aircue.android.ui.components.StatusPillBadge
import com.aircue.android.ui.components.VoiceOrb
import com.aircue.android.ui.state.coordinateModeLabel
import com.aircue.android.ui.state.formatLatencyMs
import com.aircue.android.ui.state.modeDisplayTitle
import com.aircue.android.ui.theme.AirCueThemeDefaults
import com.aircue.android.ui.theme.MonoTextStyle
import com.aircue.android.ui.theme.colorForPhase

@OptIn(ExperimentalLayoutApi::class)
@Composable
fun HomeScreen(
    state: HomeUiState,
    micLevel: Float,
    audioRouteLabel: String,
    onToggleListening: () -> Unit,
    onEmergencyStop: () -> Unit,
    onSubmitInstruction: (String) -> Unit,
    onSetGuideMode: (Boolean) -> Unit,
    onSetOverlayEnabled: (Boolean) -> Unit,
    onSetMuted: (Boolean) -> Unit,
    onClearAnnotations: () -> Unit,
    onSwitchProfile: (String) -> Unit,
    onOpenModels: () -> Unit,
    onOpenPermissions: () -> Unit,
    onOpenDiagnostics: () -> Unit,
    modifier: Modifier = Modifier
) {
    val palette = AirCueThemeDefaults.palette
    var draft by remember { mutableStateOf("") }
    var profileMenuExpanded by remember { mutableStateOf(false) }

    val activeProfile = state.activeProfileSummary
    val isBusy = state.sessionPhase in setOf(
        SessionPhase.THINKING,
        SessionPhase.EXECUTING,
        SessionPhase.REFLECTING
    )
    val isBlocked = state.sessionPhase == SessionPhase.BLOCKED ||
        state.privacyLevel == PrivacyLevel.HARD_BLOCK_RED

    val headline = when {
        isBlocked -> "敏感页面 · 已暂停操控"
        isBusy -> state.sessionPhase.displayLabel
        state.isListening -> "正在聆听"
        activeProfile == null -> "先添加一个模型方案"
        state.guideMode -> "引导模式 · 只标不点"
        else -> "轻点开始说话"
    }

    val subheadline = when {
        isBlocked -> state.privacyBadge.ifBlank { "已硬静音并清空近期时间轴缓存，切离敏感页面后自动恢复。" }
        state.isListening && state.heardPartial.isNotBlank() -> state.heardPartial
        state.bubbleReply.isNotBlank() -> state.bubbleReply
        activeProfile == null -> "支持共用实时模型、实时语音 + 独立视觉，或流式 ASR + OpenAI 兼容视觉。"
        else -> "说出操控指令，或在下方输入文字随时插话纠偏。"
    }

    Column(
        modifier = modifier
            .fillMaxSize()
            .verticalScroll(rememberScrollState())
            .padding(horizontal = 16.dp, vertical = 8.dp),
        verticalArrangement = Arrangement.spacedBy(12.dp)
    ) {
        // Privacy / mic preemption status banner
        if (state.privacyLevel == PrivacyLevel.PRIVACY_PAUSE_AMBER) {
            StatusNoticeStrip(
                iconRes = R.drawable.ic_shield,
                tint = palette.statusAmber,
                bg = palette.statusAmberSoft,
                text = state.privacyBadge.ifBlank { "提示：当前应用可能含敏感内容，涉及密码或支付请手动接管" }
            )
        } else if (state.privacyLevel == PrivacyLevel.HARD_BLOCK_RED) {
            StatusNoticeStrip(
                iconRes = R.drawable.ic_lock,
                tint = palette.statusStop,
                bg = palette.statusRedSoft,
                text = state.privacyBadge.ifBlank { "敏感页面 · 已硬静音并清空缓存" }
            )
        }

        if (state.permissions.micPreemptedWarning) {
            StatusNoticeStrip(
                iconRes = R.drawable.ic_warning,
                tint = palette.statusAmber,
                bg = palette.statusAmberSoft,
                text = "检测到麦克风持续静音，可能被通话或系统其他应用抢占。"
            )
        }

        state.permissions.fgsStartFailureReason?.takeIf { it.isNotBlank() }?.let { reason ->
            StatusNoticeStrip(
                iconRes = R.drawable.ic_warning,
                tint = palette.statusStop,
                bg = palette.statusRedSoft,
                text = "后台服务启动受阻：$reason"
            )
        }

        // Hero Voice Orb card
        AirCueCard(padding = 18.dp, spacing = 10.dp) {
            Column(
                modifier = Modifier.fillMaxWidth(),
                horizontalAlignment = Alignment.CenterHorizontally
            ) {
                VoiceOrb(
                    phase = state.sessionPhase,
                    isListening = state.isListening,
                    audioLevel = micLevel,
                    enabled = !isBlocked && activeProfile != null,
                    onClick = onToggleListening
                )
                Spacer(Modifier.height(6.dp))
                Text(
                    text = headline,
                    style = MaterialTheme.typography.headlineSmall,
                    color = palette.ink,
                    textAlign = TextAlign.Center
                )
                Spacer(Modifier.height(4.dp))
                Text(
                    text = subheadline,
                    style = MaterialTheme.typography.bodySmall,
                    color = if (state.isListening && state.heardPartial.isNotBlank()) palette.link else palette.quiet,
                    textAlign = TextAlign.Center,
                    maxLines = 2,
                    overflow = TextOverflow.Ellipsis,
                    modifier = Modifier.padding(horizontal = 8.dp)
                )

                if (state.isListening || isBusy) {
                    Spacer(Modifier.height(10.dp))
                    SoftButton(
                        text = "紧急停止",
                        iconRes = R.drawable.ic_stop,
                        danger = true,
                        onClick = onEmergencyStop
                    )
                }

                Spacer(Modifier.height(14.dp))

                // Command / mid-task steering bar
                Row(
                    modifier = Modifier
                        .fillMaxWidth()
                        .defaultMinSize(minHeight = 48.dp)
                        .clip(RoundedCornerShape(14.dp))
                        .background(palette.pane)
                        .border(0.8.dp, palette.rule, RoundedCornerShape(14.dp))
                        .padding(start = 12.dp, end = 6.dp, top = 4.dp, bottom = 4.dp),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(8.dp)
                ) {
                    Icon(
                        painter = painterResource(R.drawable.ic_sparkles),
                        contentDescription = null,
                        tint = palette.link,
                        modifier = Modifier.size(16.dp)
                    )
                    Box(modifier = Modifier.weight(1f)) {
                        if (draft.isEmpty()) {
                            Text(
                                text = if (isBusy) "输入补充或纠偏指令…" else "输入操控指令或问题…",
                                style = MaterialTheme.typography.bodyMedium,
                                color = palette.quiet,
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis
                            )
                        }
                        BasicTextField(
                            value = draft,
                            onValueChange = { draft = it },
                            singleLine = true,
                            textStyle = TextStyle(
                                color = palette.ink,
                                fontSize = 13.5.sp
                            ),
                            cursorBrush = SolidColor(palette.accent),
                            keyboardOptions = KeyboardOptions(imeAction = ImeAction.Send),
                            keyboardActions = KeyboardActions(
                                onSend = {
                                    val trimmed = draft.trim()
                                    if (trimmed.isNotEmpty() && !isBlocked && activeProfile != null) {
                                        onSubmitInstruction(trimmed)
                                        draft = ""
                                    }
                                }
                            ),
                            modifier = Modifier.fillMaxWidth()
                        )
                    }
                    if (draft.isNotEmpty()) {
                        Box(
                            modifier = Modifier
                                .size(32.dp)
                                .clip(CircleShape)
                                .clickable(role = Role.Button) { draft = "" }
                                .semantics { contentDescription = "清空输入" },
                            contentAlignment = Alignment.Center
                        ) {
                            Icon(
                                painter = painterResource(R.drawable.ic_close),
                                contentDescription = null,
                                tint = palette.quiet,
                                modifier = Modifier.size(13.dp)
                            )
                        }
                    }
                    val canSend = draft.trim().isNotEmpty() && !isBlocked && activeProfile != null
                    Box(
                        modifier = Modifier
                            .size(36.dp)
                            .clip(CircleShape)
                            .background(if (canSend) palette.accent else palette.tile)
                            .border(
                                width = if (canSend) 0.dp else 0.7.dp,
                                color = palette.rule,
                                shape = CircleShape
                            )
                            .clickable(enabled = canSend, role = Role.Button) {
                                val trimmed = draft.trim()
                                if (trimmed.isNotEmpty()) {
                                    onSubmitInstruction(trimmed)
                                    draft = ""
                                }
                            }
                            .semantics { contentDescription = "发送指令" },
                        contentAlignment = Alignment.Center
                    ) {
                        Icon(
                            painter = painterResource(R.drawable.ic_send),
                            contentDescription = null,
                            tint = if (canSend) Color.White else palette.quiet.copy(alpha = 0.55f),
                            modifier = Modifier.size(16.dp)
                        )
                    }
                }
            }
        }

        // Quick action chips: Guide mode + Clear annotations + Floating pill
        FlowRow(
            modifier = Modifier.fillMaxWidth(),
            horizontalArrangement = Arrangement.spacedBy(8.dp),
            verticalArrangement = Arrangement.spacedBy(8.dp)
        ) {
            ToggleChipPill(
                iconRes = R.drawable.ic_highlighter,
                label = if (state.guideMode) "引导标注：只标不点" else "引导标注：关",
                active = state.guideMode,
                onClick = { onSetGuideMode(!state.guideMode) }
            )
            ToggleChipPill(
                iconRes = R.drawable.ic_layers,
                label = if (state.overlayEnabled) "悬浮控制条：开" else "悬浮控制条：关",
                active = state.overlayEnabled,
                onClick = { onSetOverlayEnabled(!state.overlayEnabled) }
            )
            ToggleChipPill(
                iconRes = if (state.isMuted) R.drawable.ic_volume_off else R.drawable.ic_volume_up,
                label = if (state.isMuted) "静音：开" else "静音：关",
                active = state.isMuted,
                onClick = { onSetMuted(!state.isMuted) }
            )
            if (state.activeAnnotationsCount > 0) {
                ToggleChipPill(
                    iconRes = R.drawable.ic_eraser,
                    label = "清标注 (${state.activeAnnotationsCount})",
                    active = false,
                    onClick = onClearAnnotations
                )
            }
        }

        // Active Model Profile Card with switcher
        AirCueCard(padding = 14.dp, spacing = 10.dp) {
            Row(
                modifier = Modifier.fillMaxWidth(),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.SpaceBetween
            ) {
                Row(
                    modifier = Modifier
                        .weight(1f)
                        .clip(RoundedCornerShape(8.dp))
                        .clickable(role = Role.Button, onClick = onOpenModels)
                        .padding(vertical = 2.dp),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(6.dp)
                ) {
                    Icon(
                        painter = painterResource(R.drawable.ic_sliders),
                        contentDescription = null,
                        tint = palette.link,
                        modifier = Modifier.size(16.dp)
                    )
                    Text(
                        text = activeProfile?.name?.ifBlank { "未命名方案" } ?: "配置模型方案",
                        style = MaterialTheme.typography.titleSmall,
                        color = palette.ink,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis
                    )
                    Icon(
                        painter = painterResource(R.drawable.ic_chevron_right),
                        contentDescription = null,
                        tint = palette.quiet,
                        modifier = Modifier.size(14.dp)
                    )
                }

                if (state.profiles.size > 1) {
                    Box {
                        SoftButton(
                            text = "切换方案",
                            iconRes = R.drawable.ic_chevron_down,
                            enabled = !state.isListening && !isBusy,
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
                                            text = profile.name + if (profile.isActive) "（当前）" else "",
                                            maxLines = 1,
                                            overflow = TextOverflow.Ellipsis
                                        )
                                    },
                                    onClick = {
                                        profileMenuExpanded = false
                                        onSwitchProfile(profile.name)
                                    }
                                )
                            }
                        }
                    }
                } else {
                    SoftButton(
                        text = if (activeProfile == null) "去配置" else "编辑",
                        emphasis = activeProfile == null,
                        onClick = onOpenModels
                    )
                }
            }

            HorizontalDivider(color = palette.rule, thickness = 0.7.dp)

            Row(
                modifier = Modifier.fillMaxWidth(),
                horizontalArrangement = Arrangement.spacedBy(10.dp)
            ) {
                SpecMiniCell(
                    iconRes = R.drawable.ic_waveform,
                    caption = activeProfile?.let { modeDisplayTitle(it.modeId) } ?: "语音通道",
                    value = activeProfile?.speechModel?.ifBlank { "未填模型" } ?: "待配置",
                    onClick = onOpenModels,
                    modifier = Modifier.weight(1f)
                )
                Box(
                    modifier = Modifier
                        .size(width = 0.8.dp, height = 34.dp)
                        .background(palette.rule)
                        .align(Alignment.CenterVertically)
                )
                SpecMiniCell(
                    iconRes = R.drawable.ic_target,
                    caption = activeProfile?.let { "坐标 · ${coordinateModeLabel(it.coordinateMode)}" } ?: "视觉定位",
                    value = activeProfile?.visionModel?.ifBlank { "未填模型" } ?: "待配置",
                    onClick = onOpenModels,
                    modifier = Modifier.weight(1f)
                )
            }
        }

        // Realtime Permission Health Card
        PermissionHealthCard(
            perms = state.permissions,
            onOpenPermissions = onOpenPermissions
        )

        // Last Action & Latency Summary Card
        AirCueCard(padding = 14.dp, spacing = 8.dp) {
            Row(
                modifier = Modifier.fillMaxWidth(),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.SpaceBetween
            ) {
                SectionTitleBadge(
                    iconRes = R.drawable.ic_pulse,
                    title = "最近动作与链路摘要"
                )
                SoftButton(
                    text = "诊断",
                    onClick = onOpenDiagnostics
                )
            }
            val last = state.lastActionSummary
            if (last == null || last.description.isBlank()) {
                Text(
                    text = "暂无执行记录。当前音频路径：$audioRouteLabel",
                    style = MaterialTheme.typography.bodySmall,
                    color = palette.quiet
                )
            } else {
                Row(
                    modifier = Modifier.fillMaxWidth(),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(8.dp)
                ) {
                    StatusPillBadge(
                        text = if (last.succeeded) "成功" else "失败",
                        dotColor = if (last.succeeded) palette.statusOk else palette.statusStop,
                        highlighted = true
                    )
                    Text(
                        text = last.description,
                        style = MaterialTheme.typography.bodyMedium,
                        color = palette.ink,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                        modifier = Modifier.weight(1f)
                    )
                    Text(
                        text = formatLatencyMs(last.latencyMs),
                        style = MonoTextStyle,
                        color = palette.quiet
                    )
                }
                Text(
                    text = buildString {
                        if (last.path.isNotBlank()) append("路径：${last.path} · ")
                        append("音频：$audioRouteLabel")
                    },
                    style = MaterialTheme.typography.bodySmall,
                    color = palette.quiet
                )
            }
        }

        Spacer(Modifier.height(4.dp))
    }
}

@OptIn(ExperimentalLayoutApi::class)
@Composable
private fun PermissionHealthCard(
    perms: PermissionHealthState,
    onOpenPermissions: () -> Unit
) {
    val palette = AirCueThemeDefaults.palette
    val a11yReady = perms.accessibilitySettingOn && perms.accessibilityConnected && !perms.accessibilityZombie
    val needAttention = !a11yReady || !perms.microphoneGranted || !perms.notificationsGranted

    AirCueCard(
        padding = 14.dp,
        spacing = 10.dp,
        accentBorder = if (perms.accessibilityZombie) palette.statusStop else if (needAttention) palette.statusAmber else null
    ) {
        Row(
            modifier = Modifier.fillMaxWidth(),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.SpaceBetween
        ) {
            SectionTitleBadge(
                iconRes = R.drawable.ic_shield,
                title = "权限健康状态",
                tint = if (perms.accessibilityZombie) palette.statusStop else if (needAttention) palette.statusAmber else palette.statusOk
            )
            SoftButton(
                text = if (needAttention) "去授权" else "管理",
                emphasis = needAttention,
                onClick = onOpenPermissions
            )
        }

        if (perms.accessibilityZombie) {
            Text(
                text = "无障碍开关已打开但服务未连接（假死），请先关闭再重新开启。",
                style = MaterialTheme.typography.bodySmall,
                color = palette.statusStop
            )
        }

        FlowRow(
            horizontalArrangement = Arrangement.spacedBy(7.dp),
            verticalArrangement = Arrangement.spacedBy(7.dp)
        ) {
            StatusPillBadge(
                text = when {
                    perms.accessibilityZombie -> "无障碍：假死"
                    a11yReady -> "无障碍：已连接"
                    else -> "无障碍：未开"
                },
                dotColor = when {
                    perms.accessibilityZombie -> palette.statusStop
                    a11yReady -> palette.statusOk
                    else -> palette.statusAmber
                },
                highlighted = !a11yReady
            )
            StatusPillBadge(
                text = if (perms.microphoneGranted) "麦克风：已授" else "麦克风：未授",
                dotColor = if (perms.microphoneGranted) palette.statusOk else palette.statusAmber,
                highlighted = !perms.microphoneGranted
            )
            StatusPillBadge(
                text = if (perms.notificationsGranted) "通知：已授" else "通知：未授",
                dotColor = if (perms.notificationsGranted) palette.statusOk else palette.statusAmber,
                highlighted = !perms.notificationsGranted
            )
            StatusPillBadge(
                text = when {
                    perms.overlayGranted -> "悬浮窗：已开"
                    perms.overlayUsingFallback -> "悬浮窗：兜底"
                    else -> "悬浮窗：未开"
                },
                dotColor = if (perms.overlayGranted) palette.statusOk else palette.quiet
            )
            // MediaProjection is single-use: never render as permanently green
            StatusPillBadge(
                text = if (perms.mediaProjectionActive) "投屏：本次已授" else "投屏：按需单次",
                dotColor = if (perms.mediaProjectionActive) palette.accent else palette.quiet,
                highlighted = perms.mediaProjectionActive
            )
            StatusPillBadge(
                text = if (perms.batteryOptimizationIgnored) "电池：无限制" else "电池：受限",
                dotColor = if (perms.batteryOptimizationIgnored) palette.statusOk else palette.statusAmber
            )
        }
    }
}

@Composable
private fun ToggleChipPill(
    iconRes: Int,
    label: String,
    active: Boolean,
    onClick: () -> Unit
) {
    val palette = AirCueThemeDefaults.palette
    Surface(
        modifier = Modifier
            .defaultMinSize(minHeight = 48.dp)
            .clip(CircleShape)
            .clickable(role = Role.Switch, onClick = onClick),
        shape = CircleShape,
        color = if (active) palette.accentSoft else palette.tile,
        border = BorderStroke(
            0.8.dp,
            if (active) palette.accent.copy(alpha = 0.35f) else palette.rule
        )
    ) {
        Row(
            modifier = Modifier.padding(horizontal = 12.dp, vertical = 9.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(5.dp)
        ) {
            Icon(
                painter = painterResource(iconRes),
                contentDescription = null,
                tint = if (active) palette.link else palette.quiet,
                modifier = Modifier.size(14.dp)
            )
            Text(
                text = label,
                style = MaterialTheme.typography.labelMedium,
                color = if (active) palette.link else palette.ink,
                maxLines = 1
            )
        }
    }
}

@Composable
private fun SpecMiniCell(
    iconRes: Int,
    caption: String,
    value: String,
    onClick: () -> Unit,
    modifier: Modifier = Modifier
) {
    val palette = AirCueThemeDefaults.palette
    Row(
        modifier = modifier
            .clip(RoundedCornerShape(8.dp))
            .clickable(role = Role.Button, onClick = onClick)
            .padding(vertical = 3.dp, horizontal = 2.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(7.dp)
    ) {
        Box(
            modifier = Modifier
                .size(26.dp)
                .clip(RoundedCornerShape(7.dp))
                .background(palette.accentSoft),
            contentAlignment = Alignment.Center
        ) {
            Icon(
                painter = painterResource(iconRes),
                contentDescription = null,
                tint = palette.link,
                modifier = Modifier.size(14.dp)
            )
        }
        Column(modifier = Modifier.weight(1f)) {
            Text(
                text = caption,
                style = MaterialTheme.typography.labelSmall,
                color = palette.quiet,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis
            )
            Text(
                text = value,
                style = MaterialTheme.typography.labelMedium,
                fontWeight = FontWeight.SemiBold,
                color = palette.ink,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis
            )
        }
    }
}

@Composable
private fun StatusNoticeStrip(
    iconRes: Int,
    tint: Color,
    bg: Color,
    text: String
) {
    val palette = AirCueThemeDefaults.palette
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .clip(RoundedCornerShape(12.dp))
            .background(bg)
            .border(0.7.dp, tint.copy(alpha = 0.30f), RoundedCornerShape(12.dp))
            .padding(horizontal = 12.dp, vertical = 9.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(8.dp)
    ) {
        Icon(
            painter = painterResource(iconRes),
            contentDescription = null,
            tint = tint,
            modifier = Modifier.size(16.dp)
        )
        Text(
            text = text,
            style = MaterialTheme.typography.bodySmall,
            color = palette.ink
        )
    }
}
