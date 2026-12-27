package com.aircue.android.ui.screens

import androidx.compose.animation.AnimatedVisibility
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.rotate
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import com.aircue.android.R
import com.aircue.android.engine.PermissionAction
import com.aircue.android.engine.PermissionHealthState
import com.aircue.android.ui.components.AirCueCard
import com.aircue.android.ui.components.SectionTitleBadge
import com.aircue.android.ui.components.SoftButton
import com.aircue.android.ui.components.StatusPillBadge
import com.aircue.android.ui.state.OemGuideItems
import com.aircue.android.ui.state.OemTipItem
import com.aircue.android.ui.state.matchOemTipId
import com.aircue.android.ui.theme.AirCueThemeDefaults

@Composable
fun PermissionsScreen(
    state: PermissionHealthState,
    onAction: (PermissionAction) -> Unit,
    onRefresh: () -> Unit,
    modifier: Modifier = Modifier
) {
    val palette = AirCueThemeDefaults.palette
    val matchedOemId = remember(state.deviceBrand) { matchOemTipId(state.deviceBrand) }
    var restrictedExpanded by remember(state.showRestrictedSettingsGuide) {
        mutableStateOf(state.showRestrictedSettingsGuide)
    }
    var expandedOemId by remember(matchedOemId) { mutableStateOf(matchedOemId) }

    val a11yReady = state.accessibilitySettingOn && state.accessibilityConnected && !state.accessibilityZombie

    Column(
        modifier = modifier
            .fillMaxSize()
            .verticalScroll(rememberScrollState())
            .padding(horizontal = 16.dp, vertical = 8.dp),
        verticalArrangement = Arrangement.spacedBy(12.dp)
    ) {
        // Step 0: Device & platform compatibility note
        AirCueCard(
            padding = 14.dp,
            spacing = 8.dp,
            accentBorder = if (state.harmonyNextUnsupported) palette.statusStop else null
        ) {
            Row(
                modifier = Modifier.fillMaxWidth(),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.SpaceBetween
            ) {
                SectionTitleBadge(
                    iconRes = R.drawable.ic_info,
                    title = "分步授权与设备检查",
                    tint = if (state.harmonyNextUnsupported) palette.statusStop else palette.accent
                )
                SoftButton(
                    text = "重新检查",
                    iconRes = R.drawable.ic_refresh,
                    onClick = onRefresh
                )
            }
            Text(
                text = buildString {
                    if (state.deviceBrand.isNotBlank()) append("当前设备：${state.deviceBrand}。")
                    append("敏感页面（银行、密码管理器、支付、锁屏）默认自动硬静音并清空缓存。")
                },
                style = MaterialTheme.typography.bodySmall,
                color = palette.quiet
            )
            Text(
                text = stringResource(R.string.harmonyos_next_notice),
                style = MaterialTheme.typography.bodySmall,
                color = if (state.harmonyNextUnsupported) palette.statusStop else palette.quiet
            )
        }

        // Core permissions card (Steps 1–6)
        AirCueCard(padding = 14.dp, spacing = 12.dp) {
            PermissionStepRow(
                stepLabel = "1",
                iconRes = R.drawable.ic_bell,
                title = "通知权限（Android 13+）",
                subtitle = "用于常驻显示语音/投屏运行状态，并提供「一键急停」快捷入口。",
                statusText = if (state.notificationsGranted) "已开启" else "未开启",
                statusDot = if (state.notificationsGranted) palette.statusOk else palette.statusAmber,
                actionLabel = if (state.notificationsGranted) null else "允许通知",
                emphasis = !state.notificationsGranted,
                onClick = { onAction(PermissionAction.REQUEST_NOTIFICATIONS) }
            )

            HorizontalDivider(color = palette.rule, thickness = 0.7.dp)

            PermissionStepRow(
                stepLabel = "2",
                iconRes = R.drawable.ic_mic,
                title = "麦克风权限",
                subtitle = buildString {
                    append("仅在你启动会话时采集语音指令；锁屏或敏感页面自动硬静音。Android 12+ 状态栏绿点属系统隐私指示。")
                    if (state.micPreemptedWarning) append("\n当前检测到持续静音，可能被通话或其他应用抢占。")
                },
                statusText = when {
                    state.micPreemptedWarning -> "被抢占"
                    state.microphoneGranted -> "已授权"
                    else -> "未授权"
                },
                statusDot = when {
                    state.micPreemptedWarning -> palette.statusAmber
                    state.microphoneGranted -> palette.statusOk
                    else -> palette.statusAmber
                },
                actionLabel = if (state.microphoneGranted) null else "允许录音",
                emphasis = !state.microphoneGranted,
                onClick = { onAction(PermissionAction.REQUEST_MICROPHONE) }
            )

            HorizontalDivider(color = palette.rule, thickness = 0.7.dp)

            PermissionStepRow(
                stepLabel = "3",
                iconRes = R.drawable.ic_layers,
                title = "悬浮窗权限",
                subtitle = if (!state.overlayGranted && state.overlayUsingFallback) {
                    "当前已使用无障碍浮窗兜底；开启「显示在其他应用上层」可获得 Android 15 后台语音服务可见豁免。"
                } else {
                    "用于绘制不挡点击的引导标注与底部「急停 / 文字插话」控制条。"
                },
                statusText = when {
                    state.overlayGranted -> "已开启"
                    state.overlayUsingFallback -> "兜底中"
                    else -> "可选"
                },
                statusDot = if (state.overlayGranted) palette.statusOk else palette.quiet,
                actionLabel = if (state.overlayGranted) null else "去开启",
                onClick = { onAction(PermissionAction.OPEN_OVERLAY_SETTINGS) }
            )

            HorizontalDivider(color = palette.rule, thickness = 0.7.dp)

            PermissionStepRow(
                stepLabel = "4",
                iconRes = R.drawable.ic_accessibility,
                title = "无障碍服务（核心）",
                subtitle = buildString {
                    append("用于读取当前界面控件结构并代为执行点击、滑动、返回与文本输入。部分国产 ROM 会出现 10 秒风险确认倒计时。")
                    if (state.accessibilityZombie) {
                        append("\n⚠ 检测到开关已开启但服务未连接（假死），请先关闭再重新开启一次。")
                    }
                },
                statusText = when {
                    state.accessibilityZombie -> "假死需重开"
                    a11yReady -> "已连接"
                    else -> "未开启"
                },
                statusDot = when {
                    state.accessibilityZombie -> palette.statusStop
                    a11yReady -> palette.statusOk
                    else -> palette.statusAmber
                },
                actionLabel = if (a11yReady) "设置" else "去开启",
                emphasis = !a11yReady,
                onClick = { onAction(PermissionAction.OPEN_ACCESSIBILITY) }
            )

            HorizontalDivider(color = palette.rule, thickness = 0.7.dp)

            PermissionStepRow(
                stepLabel = "5",
                iconRes = R.drawable.ic_battery,
                title = "电池优化白名单",
                subtitle = "避免后台服务被省电策略清理导致无障碍自动关闭。请在列表中将 AirCue 设为「无限制 / 不优化」。",
                statusText = if (state.batteryOptimizationIgnored) "无限制" else "受优化限制",
                statusDot = if (state.batteryOptimizationIgnored) palette.statusOk else palette.statusAmber,
                actionLabel = if (state.batteryOptimizationIgnored) null else "去设置",
                onClick = { onAction(PermissionAction.OPEN_BATTERY_OPTIMIZATION) }
            )

            HorizontalDivider(color = palette.rule, thickness = 0.7.dp)

            // MediaProjection single-use honest state: NEVER show green permanently granted checkmark!
            PermissionStepRow(
                stepLabel = "6",
                iconRes = R.drawable.ic_screen,
                title = "屏幕共享（MediaProjection · 单次）",
                subtitle = "Android 14+ 要求每次会话单独授权；锁屏或点击顶部状态栏投屏图标后会自动停止。未授权时将使用低频无障碍截屏兜底（≥380ms/帧）。",
                statusText = if (state.mediaProjectionActive) "本次已激活" else "未激活（单次）",
                statusDot = if (state.mediaProjectionActive) palette.accent else palette.quiet,
                actionLabel = if (state.mediaProjectionActive) null else "发起本次授权",
                onClick = { onAction(PermissionAction.REQUEST_MEDIA_PROJECTION) }
            )
        }

        // Android 13+ Restricted Settings unlock card
        AirCueCard(
            padding = 14.dp,
            spacing = 8.dp,
            accentBorder = if (state.showRestrictedSettingsGuide && !a11yReady) palette.statusAmber else null
        ) {
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .clip(RoundedCornerShape(8.dp))
                    .clickable(role = Role.Button) { restrictedExpanded = !restrictedExpanded }
                    .padding(vertical = 2.dp),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.SpaceBetween
            ) {
                SectionTitleBadge(
                    iconRes = R.drawable.ic_lock,
                    title = "Android 13+「受限制的设置」解锁说明",
                    tint = palette.statusAmber
                )
                Icon(
                    painter = painterResource(R.drawable.ic_chevron_down),
                    contentDescription = if (restrictedExpanded) "收起" else "展开",
                    tint = palette.quiet,
                    modifier = Modifier
                        .size(18.dp)
                        .rotate(if (restrictedExpanded) 180f else 0f)
                )
            }
            AnimatedVisibility(visible = restrictedExpanded) {
                Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    Text(
                        text = "侧载安装的 APK 开启无障碍时开关可能为灰色。请按以下 3 步安全解锁：\n" +
                            "① 先点下方「去无障碍触发提示」，点一次灰开关后点确定；\n" +
                            "② 点击「打开应用信息」→ 右上角「⋮」→「允许受限制的设置」并通过指纹/PIN 确认；\n" +
                            "③ 返回无障碍页面重新开启开关。",
                        style = MaterialTheme.typography.bodySmall,
                        color = palette.ink
                    )
                    Text(
                        text = "提示：部分 HyperOS / ColorOS 15 机型右上角可能没有「⋮」，请向下滑动查找应用权限/安全子项或展开下方对应厂商贴士。",
                        style = MaterialTheme.typography.bodySmall,
                        color = palette.quiet
                    )
                    Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        SoftButton(
                            text = "① 去无障碍触发提示",
                            onClick = { onAction(PermissionAction.OPEN_ACCESSIBILITY) },
                            modifier = Modifier.weight(1f)
                        )
                        SoftButton(
                            text = "② 打开应用信息",
                            emphasis = true,
                            onClick = { onAction(PermissionAction.OPEN_APP_DETAILS_RESTRICTED) },
                            modifier = Modifier.weight(1f)
                        )
                    }
                }
            }
        }

        // Domestic OEM anti-kill collapsible cards (honest manual-check label)
        AirCueCard(padding = 14.dp, spacing = 8.dp) {
            Row(
                modifier = Modifier.fillMaxWidth(),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.SpaceBetween
            ) {
                SectionTitleBadge(
                    iconRes = R.drawable.ic_shield,
                    title = "国产 ROM 防杀与后台弹窗贴士"
                )
                StatusPillBadge(
                    text = "请手动确认",
                    dotColor = palette.quiet
                )
            }
            Text(
                text = "系统不提供查询厂商私有自启动/后台弹窗开关的公开接口，以下状态需手动核对；点击按钮后如厂商升级改动入口，将自动降级至应用详情页。",
                style = MaterialTheme.typography.bodySmall,
                color = palette.quiet
            )

            OemGuideItems.forEachIndexed { index, item ->
                if (index > 0) {
                    HorizontalDivider(color = palette.rule, thickness = 0.7.dp)
                }
                OemTipAccordionRow(
                    item = item,
                    isCurrentDevice = item.id == matchedOemId,
                    expanded = expandedOemId == item.id,
                    onToggle = {
                        expandedOemId = if (expandedOemId == item.id) "" else item.id
                    },
                    onAction = onAction
                )
            }
        }

        Spacer(Modifier.height(4.dp))
    }
}

@Composable
private fun PermissionStepRow(
    stepLabel: String,
    iconRes: Int,
    title: String,
    subtitle: String,
    statusText: String,
    statusDot: androidx.compose.ui.graphics.Color,
    actionLabel: String?,
    emphasis: Boolean = false,
    onClick: () -> Unit
) {
    val palette = AirCueThemeDefaults.palette
    Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
        Row(
            modifier = Modifier.fillMaxWidth(),
            verticalAlignment = Alignment.Top,
            horizontalArrangement = Arrangement.spacedBy(10.dp)
        ) {
            Box(
                modifier = Modifier
                    .size(30.dp)
                    .clip(RoundedCornerShape(8.5.dp))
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
            Column(
                modifier = Modifier.weight(1f),
                verticalArrangement = Arrangement.spacedBy(3.dp)
            ) {
                Row(
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(6.dp)
                ) {
                    Text(
                        text = "$stepLabel. $title",
                        style = MaterialTheme.typography.titleSmall,
                        color = palette.ink,
                        modifier = Modifier.weight(1f)
                    )
                }
                Text(
                    text = subtitle,
                    style = MaterialTheme.typography.bodySmall,
                    color = palette.quiet
                )
                Row(
                    modifier = Modifier
                        .fillMaxWidth()
                        .padding(top = 4.dp),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.SpaceBetween
                ) {
                    StatusPillBadge(
                        text = statusText,
                        dotColor = statusDot,
                        highlighted = emphasis
                    )
                    if (actionLabel != null) {
                        SoftButton(
                            text = actionLabel,
                            emphasis = emphasis,
                            onClick = onClick
                        )
                    }
                }
            }
        }
    }
}

@Composable
private fun OemTipAccordionRow(
    item: OemTipItem,
    isCurrentDevice: Boolean,
    expanded: Boolean,
    onToggle: () -> Unit,
    onAction: (PermissionAction) -> Unit
) {
    val palette = AirCueThemeDefaults.palette
    Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .clip(RoundedCornerShape(8.dp))
                .clickable(role = Role.Button, onClick = onToggle)
                .padding(vertical = 8.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(8.dp)
        ) {
            Text(
                text = item.title,
                style = MaterialTheme.typography.bodyMedium,
                fontWeight = if (isCurrentDevice) FontWeight.SemiBold else FontWeight.Medium,
                color = palette.ink,
                modifier = Modifier.weight(1f)
            )
            if (isCurrentDevice) {
                StatusPillBadge(
                    text = "当前机型",
                    dotColor = palette.accent,
                    highlighted = true
                )
            }
            Icon(
                painter = painterResource(R.drawable.ic_chevron_down),
                contentDescription = if (expanded) "收起" else "展开",
                tint = palette.quiet,
                modifier = Modifier
                    .size(16.dp)
                    .rotate(if (expanded) 180f else 0f)
            )
        }
        AnimatedVisibility(visible = expanded) {
            Column(
                modifier = Modifier.padding(bottom = 6.dp),
                verticalArrangement = Arrangement.spacedBy(8.dp)
            ) {
                Text(
                    text = item.summary,
                    style = MaterialTheme.typography.bodySmall,
                    color = palette.quiet
                )
                Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    if (item.primaryAction != null && item.primaryActionLabel != null) {
                        SoftButton(
                            text = item.primaryActionLabel,
                            emphasis = isCurrentDevice,
                            onClick = { onAction(item.primaryAction) },
                            modifier = Modifier.weight(1f)
                        )
                    }
                    if (item.secondaryAction != null && item.secondaryActionLabel != null) {
                        SoftButton(
                            text = item.secondaryActionLabel,
                            onClick = { onAction(item.secondaryAction) },
                            modifier = Modifier.weight(1f)
                        )
                    }
                }
            }
        }
    }
}
