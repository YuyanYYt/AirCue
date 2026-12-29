package com.aircue.android.ui.screens

import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ExperimentalLayoutApi
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import com.aircue.android.R
import com.aircue.android.engine.DiagnosticsUiState
import com.aircue.android.engine.StageLatencyUi
import com.aircue.android.ui.components.AirCueCard
import com.aircue.android.ui.components.RiskBadge
import com.aircue.android.ui.components.SectionTitleBadge
import com.aircue.android.ui.components.SoftButton
import com.aircue.android.ui.components.StatusPillBadge
import com.aircue.android.ui.state.RiskLevelBadge
import com.aircue.android.ui.state.formatTokensCompact
import com.aircue.android.ui.state.stageChineseLabel
import com.aircue.android.ui.state.stageShortCode
import com.aircue.android.ui.theme.AirCueThemeDefaults
import com.aircue.android.ui.theme.MonoTextStyle
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale

@OptIn(ExperimentalLayoutApi::class)
@Composable
fun DiagnosticsScreen(
    state: DiagnosticsUiState,
    onCopyLogs: () -> Unit,
    onClearLogs: () -> Unit,
    onClearDiskLogs: () -> Unit = {},
    modifier: Modifier = Modifier
) {
    val palette = AirCueThemeDefaults.palette
    val maxP90 = remember(state.stageStats) {
        state.stageStats.maxOfOrNull { maxOf(it.p90Ms, it.p50Ms) }?.coerceAtLeast(50L) ?: 100L
    }
    val timeFormatter = remember { SimpleDateFormat("HH:mm:ss", Locale.CHINA) }
    var confirmClearDiskLogs by remember { mutableStateOf(false) }
    var diskLogsClearedFeedback by remember { mutableStateOf(false) }

    Column(
        modifier = modifier
            .fillMaxSize()
            .verticalScroll(rememberScrollState())
            .padding(horizontal = 16.dp, vertical = 8.dp),
        verticalArrangement = Arrangement.spacedBy(12.dp)
    ) {
        // KPI 2x2 Grid (honest usage display: show "—" when usageAvailable == false)
        Row(
            modifier = Modifier.fillMaxWidth(),
            horizontalArrangement = Arrangement.spacedBy(10.dp)
        ) {
            MetricKpiCard(
                label = "KV 缓存命中率",
                value = if (state.usageAvailable) {
                    // Contract: cacheHitRate is a 0.0..1.0 ratio matching BenchmarkReport.
                    String.format(Locale.CHINA, "%.1f%%", (state.cacheHitRate * 100.0).coerceIn(0.0, 100.0))
                } else "—",
                hint = if (state.usageAvailable) {
                    "命中 ${formatTokensCompact(state.cachedPromptTokensOrZero())}"
                } else "待模型返回 usage",
                modifier = Modifier.weight(1f)
            )
            MetricKpiCard(
                label = "Token 统计",
                value = if (state.usageAvailable) {
                    formatTokensCompact(state.visualTokens + state.voiceTokens)
                } else "—",
                hint = if (state.usageAvailable) {
                    "视觉 ${formatTokensCompact(state.visualTokens)} · 语音 ${formatTokensCompact(state.voiceTokens)}"
                } else "待模型返回 usage",
                modifier = Modifier.weight(1f)
            )
        }

        Row(
            modifier = Modifier.fillMaxWidth(),
            horizontalArrangement = Arrangement.spacedBy(10.dp)
        ) {
            MetricKpiCard(
                label = "帧差分自适应周期",
                value = if (state.frameDeltaIntervalMs > 0L) "${state.frameDeltaIntervalMs}ms" else "—",
                hint = "采帧源：${captureSourceLabel(state.activeCaptureSource)}",
                modifier = Modifier.weight(1f)
            )
            MetricKpiCard(
                label = "Settle / KV 重置",
                value = state.lastExitReason.ifBlank { "—" },
                hint = "KV 重置 ${state.kvResetCount} 次" +
                    if (state.droppedLogCount > 0L) " · 丢日志 ${state.droppedLogCount}" else "",
                modifier = Modifier.weight(1f)
            )
        }

        // T0 → T10 P50 / P90 Waterfall Bar Chart
        AirCueCard(padding = 14.dp, spacing = 10.dp) {
            Row(
                modifier = Modifier.fillMaxWidth(),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.SpaceBetween
            ) {
                SectionTitleBadge(
                    iconRes = R.drawable.ic_pulse,
                    title = "T0→T10 时间链路（P50 / P90）"
                )
                Row(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalAlignment = Alignment.CenterVertically) {
                    LegendDot(color = palette.accent, text = "P50")
                    LegendDot(color = palette.accent.copy(alpha = 0.35f), text = "P90")
                }
            }

            if (state.stageStats.isEmpty()) {
                Text(
                    text = "暂无实时采样数据。完成一次语音或文字任务后，这里将展示各阶段实测 P50 / P90 延迟（不含任何占位假数据）。",
                    style = MaterialTheme.typography.bodySmall,
                    color = palette.quiet
                )
            } else {
                Column(verticalArrangement = Arrangement.spacedBy(9.dp)) {
                    state.stageStats.forEach { stat ->
                        WaterfallStageRow(stat = stat, maxScaleMs = maxP90)
                    }
                }
            }
        }

        // Risk Block History Card
        AirCueCard(padding = 14.dp, spacing = 10.dp) {
            Row(
                modifier = Modifier.fillMaxWidth(),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.SpaceBetween
            ) {
                SectionTitleBadge(
                    iconRes = R.drawable.ic_shield,
                    title = "风险拦截历史",
                    tint = palette.statusAmber
                )
                StatusPillBadge(
                    text = "${state.recentRiskBlocks.size} 条",
                    dotColor = if (state.recentRiskBlocks.isEmpty()) palette.quiet else palette.statusAmber
                )
            }
            if (state.recentRiskBlocks.isEmpty()) {
                Text(
                    text = "暂无拦截记录。",
                    style = MaterialTheme.typography.bodySmall,
                    color = palette.quiet
                )
            } else {
                state.recentRiskBlocks.take(20).forEachIndexed { index, record ->
                    if (index > 0) HorizontalDivider(color = palette.rule, thickness = 0.7.dp)
                    Row(
                        modifier = Modifier
                            .fillMaxWidth()
                            .padding(vertical = 3.dp),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(8.dp)
                    ) {
                        RiskBadge(risk = RiskLevelBadge.fromRaw(record.riskLevel))
                        Column(modifier = Modifier.weight(1f)) {
                            Text(
                                text = record.ruleName,
                                style = MaterialTheme.typography.bodySmall,
                                fontWeight = FontWeight.Medium,
                                color = palette.ink,
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis
                            )
                            Text(
                                text = "${record.redactedApp} · ${record.actionKind}",
                                style = MaterialTheme.typography.labelSmall,
                                color = palette.quiet,
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis
                            )
                        }
                        Text(
                            text = timeFormatter.format(Date(record.timestampMs)),
                            style = MonoTextStyle,
                            color = palette.quiet
                        )
                    }
                }
            }
        }

        // Redacted Logs Viewer & One-tap Copy
        AirCueCard(padding = 14.dp, spacing = 10.dp) {
            SectionTitleBadge(
                iconRes = R.drawable.ic_lock,
                title = "脱敏诊断日志"
            )
            FlowRow(
                horizontalArrangement = Arrangement.spacedBy(8.dp),
                verticalArrangement = Arrangement.spacedBy(8.dp)
            ) {
                SoftButton(
                    text = "复制",
                    iconRes = R.drawable.ic_copy,
                    enabled = state.recentLogs.isNotEmpty(),
                    onClick = onCopyLogs
                )
                SoftButton(
                    text = "清视图",
                    enabled = state.recentLogs.isNotEmpty(),
                    onClick = onClearLogs
                )
                SoftButton(
                    text = "删历史日志",
                    iconRes = R.drawable.ic_trash,
                    danger = true,
                    onClick = { confirmClearDiskLogs = true }
                )
            }
            Text(
                text = if (diskLogsClearedFeedback) {
                    "已请求删除历史诊断日志。日志仅记录脱敏元数据与耗时，严禁包含 API 密钥、截图、音频或密码内容。"
                } else {
                    "日志仅记录脱敏元数据与耗时，严禁包含 API 密钥、截图、音频或密码内容。"
                },
                style = MaterialTheme.typography.bodySmall,
                color = if (diskLogsClearedFeedback) palette.link else palette.quiet
            )
            Box(
                modifier = Modifier
                    .fillMaxWidth()
                    .heightIn(min = 84.dp, max = 220.dp)
                    .clip(RoundedCornerShape(11.dp))
                    .background(palette.pane)
                    .border(0.7.dp, palette.rule, RoundedCornerShape(11.dp))
                    .padding(10.dp)
                    .verticalScroll(rememberScrollState())
            ) {
                if (state.recentLogs.isEmpty()) {
                    Text(
                        text = "暂无日志。",
                        style = MonoTextStyle,
                        color = palette.quiet
                    )
                } else {
                    Text(
                        text = state.recentLogs.joinToString("\n"),
                        style = MonoTextStyle,
                        color = palette.ink
                    )
                }
            }
        }

        Spacer(Modifier.height(4.dp))
    }

    if (confirmClearDiskLogs) {
        AlertDialog(
            onDismissRequest = { confirmClearDiskLogs = false },
            title = { Text("删除历史日志？") },
            text = { Text("将删除本机保存的所有轮转 JSONL 历史诊断日志文件，此操作不可撤销。") },
            dismissButton = {
                TextButton(onClick = { confirmClearDiskLogs = false }) { Text("取消") }
            },
            confirmButton = {
                TextButton(onClick = {
                    confirmClearDiskLogs = false
                    diskLogsClearedFeedback = true
                    onClearDiskLogs()
                }) { Text("删除", color = palette.statusStop) }
            }
        )
    }
}

private fun DiagnosticsUiState.cachedPromptTokensOrZero(): Long = cachedTokens

@Composable
private fun MetricKpiCard(
    label: String,
    value: String,
    hint: String,
    modifier: Modifier = Modifier
) {
    val palette = AirCueThemeDefaults.palette
    AirCueCard(modifier = modifier, padding = 12.dp, spacing = 4.dp) {
        Text(
            text = label,
            style = MaterialTheme.typography.labelSmall,
            color = palette.quiet,
            maxLines = 1,
            overflow = TextOverflow.Ellipsis
        )
        Text(
            text = value,
            style = MaterialTheme.typography.headlineSmall.copy(
                fontFeatureSettings = "tnum"
            ),
            color = palette.ink,
            maxLines = 1,
            overflow = TextOverflow.Ellipsis
        )
        Text(
            text = hint,
            style = MaterialTheme.typography.labelSmall,
            color = palette.quiet,
            maxLines = 1,
            overflow = TextOverflow.Ellipsis
        )
    }
}

@Composable
private fun WaterfallStageRow(
    stat: StageLatencyUi,
    maxScaleMs: Long
) {
    val palette = AirCueThemeDefaults.palette
    val p50Fraction = (stat.p50Ms.toFloat() / maxScaleMs.toFloat()).coerceIn(0f, 1f)
    val p90Fraction = (stat.p90Ms.toFloat() / maxScaleMs.toFloat()).coerceIn(p50Fraction, 1f)

    Column(verticalArrangement = Arrangement.spacedBy(3.dp)) {
        Row(
            modifier = Modifier.fillMaxWidth(),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.SpaceBetween
        ) {
            Row(
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(6.dp),
                modifier = Modifier.weight(1f)
            ) {
                Text(
                    text = stageShortCode(stat.stage),
                    style = MonoTextStyle.copy(fontWeight = FontWeight.SemiBold),
                    color = palette.link
                )
                Text(
                    text = stageChineseLabel(stat.stage),
                    style = MaterialTheme.typography.bodySmall,
                    color = palette.ink,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis
                )
            }
            Text(
                text = "${stat.p50Ms}/${stat.p90Ms}ms · n=${stat.count}",
                style = MonoTextStyle,
                color = palette.quiet
            )
        }
        Box(
            modifier = Modifier
                .fillMaxWidth()
                .height(8.dp)
                .clip(RoundedCornerShape(4.dp))
                .background(palette.pane)
        ) {
            if (p90Fraction > 0f) {
                Box(
                    modifier = Modifier
                        .fillMaxWidth(p90Fraction)
                        .fillMaxHeight()
                        .clip(RoundedCornerShape(4.dp))
                        .background(palette.accent.copy(alpha = 0.30f))
                )
            }
            if (p50Fraction > 0f) {
                Box(
                    modifier = Modifier
                        .fillMaxWidth(p50Fraction)
                        .fillMaxHeight()
                        .clip(RoundedCornerShape(4.dp))
                        .background(palette.accent)
                )
            }
        }
    }
}

@Composable
private fun LegendDot(color: androidx.compose.ui.graphics.Color, text: String) {
    val palette = AirCueThemeDefaults.palette
    Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(4.dp)) {
        Box(
            modifier = Modifier
                .width(10.dp)
                .height(6.dp)
                .clip(RoundedCornerShape(3.dp))
                .background(color)
        )
        Text(text = text, style = MaterialTheme.typography.labelSmall, color = palette.quiet)
    }
}

private fun captureSourceLabel(source: String): String = when (source) {
    "media_projection" -> "MediaProjection"
    "a11y_screenshot" -> "无障碍截屏兜底"
    "a11y_window" -> "窗口截图"
    else -> "未采帧"
}
