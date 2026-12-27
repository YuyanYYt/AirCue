package com.aircue.android.ui.components

import androidx.annotation.DrawableRes
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.animation.core.tween
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.defaultMinSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.scale
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.Path
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.graphics.drawscope.scale
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.aircue.android.R
import com.aircue.android.engine.SessionPhase
import com.aircue.android.ui.state.AirCueTab
import com.aircue.android.ui.state.RiskLevelBadge
import com.aircue.android.ui.theme.AirCueThemeDefaults
import com.aircue.android.ui.theme.colorForPhase

@Composable
fun AirCueMark(
    size: Dp = 28.dp,
    modifier: Modifier = Modifier
) {
    Canvas(modifier = modifier.size(size)) {
        val radius = this.size.width * 0.24f
        drawRoundRect(
            brush = Brush.linearGradient(
                colors = listOf(Color(0xFF27292E), Color(0xFF17181B), Color(0xFF0E0F12)),
                start = Offset.Zero,
                end = Offset(this.size.width, this.size.height)
            ),
            cornerRadius = CornerRadius(radius, radius)
        )
        drawRoundRect(
            brush = Brush.verticalGradient(
                colors = listOf(Color.White.copy(alpha = 0.24f), Color.White.copy(alpha = 0.05f))
            ),
            topLeft = Offset(1f, 1f),
            size = Size(this.size.width - 2f, this.size.height - 2f),
            cornerRadius = CornerRadius((radius - 1f).coerceAtLeast(1f)),
            style = Stroke(width = 1.5f)
        )
        scale(
            scaleX = this.size.width / 128f,
            scaleY = this.size.height / 128f,
            pivot = Offset.Zero
        ) {
            drawArc(
                color = Color.White.copy(alpha = 0.56f),
                startAngle = 0f,
                sweepAngle = 84f,
                useCenter = false,
                topLeft = Offset(51f, 48f),
                size = Size(42f, 42f),
                style = Stroke(width = 5.5f, cap = StrokeCap.Round)
            )
            drawArc(
                color = Color.White.copy(alpha = 0.26f),
                startAngle = 4f,
                sweepAngle = 72f,
                useCenter = false,
                topLeft = Offset(38f, 35f),
                size = Size(68f, 68f),
                style = Stroke(width = 5f, cap = StrokeCap.Round)
            )
            val pointer = Path().apply {
                moveTo(29f, 26f)
                cubicTo(29f, 21f, 34.5f, 18.2f, 39f, 21f)
                lineTo(85f, 48f)
                cubicTo(89.5f, 50.6f, 88.8f, 57.4f, 84f, 59.2f)
                lineTo(61f, 67.5f)
                cubicTo(58.8f, 68.4f, 57.1f, 70.2f, 56.2f, 72.4f)
                lineTo(47.5f, 95f)
                cubicTo(45.6f, 99.9f, 38.8f, 100.1f, 36.6f, 95.4f)
                lineTo(29f, 30f)
                close()
            }
            drawPath(pointer, color = Color.White)
        }
    }
}

@Composable
fun AirCueCard(
    modifier: Modifier = Modifier,
    padding: Dp = 14.dp,
    spacing: Dp = 10.dp,
    accentBorder: Color? = null,
    content: @Composable ColumnScope.() -> Unit
) {
    val palette = AirCueThemeDefaults.palette
    val shape = RoundedCornerShape(15.dp)
    val borderBrush = if (accentBorder != null) {
        Brush.verticalGradient(listOf(accentBorder.copy(alpha = 0.55f), accentBorder.copy(alpha = 0.25f)))
    } else {
        Brush.verticalGradient(listOf(palette.cardBorderTop, palette.rule))
    }
    Surface(
        modifier = modifier.fillMaxWidth(),
        shape = shape,
        color = palette.tile,
        tonalElevation = 0.dp,
        shadowElevation = if (palette.isDark) 0.dp else 1.dp,
        border = BorderStroke(0.9.dp, borderBrush)
    ) {
        Column(
            modifier = Modifier.padding(padding),
            verticalArrangement = Arrangement.spacedBy(spacing),
            content = content
        )
    }
}

@Composable
fun SectionTitleBadge(
    @DrawableRes iconRes: Int,
    title: String,
    modifier: Modifier = Modifier,
    tint: Color = AirCueThemeDefaults.palette.accent
) {
    val palette = AirCueThemeDefaults.palette
    Row(
        modifier = modifier,
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(8.dp)
    ) {
        Box(
            modifier = Modifier
                .size(26.dp)
                .clip(RoundedCornerShape(7.5.dp))
                .background(tint.copy(alpha = 0.14f)),
            contentAlignment = Alignment.Center
        ) {
            Icon(
                painter = painterResource(iconRes),
                contentDescription = null,
                tint = tint,
                modifier = Modifier.size(15.dp)
            )
        }
        Text(
            text = title,
            style = MaterialTheme.typography.titleSmall,
            color = palette.ink,
            maxLines = 1,
            overflow = TextOverflow.Ellipsis
        )
    }
}

@Composable
fun StatusPillBadge(
    text: String,
    dotColor: Color,
    highlighted: Boolean = false,
    modifier: Modifier = Modifier
) {
    val palette = AirCueThemeDefaults.palette
    Row(
        modifier = modifier
            .clip(CircleShape)
            .background(if (highlighted) dotColor.copy(alpha = 0.14f) else palette.pane)
            .padding(horizontal = 9.dp, vertical = 4.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(5.dp)
    ) {
        Box(
            modifier = Modifier
                .size(6.5.dp)
                .clip(CircleShape)
                .background(dotColor)
        )
        Text(
            text = text,
            style = MaterialTheme.typography.labelSmall,
            color = if (highlighted) dotColor else palette.quiet,
            maxLines = 1
        )
    }
}

@Composable
fun RiskBadge(
    risk: RiskLevelBadge,
    modifier: Modifier = Modifier
) {
    val palette = AirCueThemeDefaults.palette
    val tint = when (risk) {
        RiskLevelBadge.LOW -> palette.quiet
        RiskLevelBadge.MEDIUM -> palette.statusAmber
        RiskLevelBadge.HIGH -> palette.statusStop
    }
    Box(
        modifier = modifier
            .clip(CircleShape)
            .background(tint.copy(alpha = 0.13f))
            .border(0.7.dp, tint.copy(alpha = 0.35f), CircleShape)
            .padding(horizontal = 8.dp, vertical = 3.dp)
    ) {
        Text(
            text = risk.label,
            style = MaterialTheme.typography.labelSmall,
            color = tint,
            fontWeight = FontWeight.SemiBold
        )
    }
}

@Composable
fun SoftButton(
    text: String,
    onClick: () -> Unit,
    modifier: Modifier = Modifier,
    @DrawableRes iconRes: Int? = null,
    emphasis: Boolean = false,
    danger: Boolean = false,
    enabled: Boolean = true
) {
    val palette = AirCueThemeDefaults.palette
    val fg = when {
        !enabled -> palette.quiet.copy(alpha = 0.55f)
        danger -> palette.statusStop
        emphasis -> palette.link
        else -> palette.ink
    }
    val bg = when {
        danger && enabled -> palette.statusRedSoft
        emphasis && enabled -> palette.accentSoft
        else -> palette.pane
    }
    val stroke = when {
        danger && enabled -> palette.statusStop.copy(alpha = 0.30f)
        emphasis && enabled -> palette.accent.copy(alpha = 0.32f)
        else -> palette.rule
    }
    Surface(
        modifier = modifier
            .defaultMinSize(minHeight = 40.dp)
            .clip(RoundedCornerShape(10.dp))
            .clickable(enabled = enabled, role = Role.Button, onClick = onClick),
        shape = RoundedCornerShape(10.dp),
        color = bg,
        border = BorderStroke(0.8.dp, stroke)
    ) {
        Row(
            modifier = Modifier.padding(horizontal = 12.dp, vertical = 9.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(5.dp, Alignment.CenterHorizontally)
        ) {
            if (iconRes != null) {
                Icon(
                    painter = painterResource(iconRes),
                    contentDescription = null,
                    tint = fg,
                    modifier = Modifier.size(15.dp)
                )
            }
            Text(
                text = text,
                style = MaterialTheme.typography.labelMedium,
                color = fg,
                fontWeight = FontWeight.Medium,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis
            )
        }
    }
}

@Composable
fun PrimaryButton(
    text: String,
    onClick: () -> Unit,
    modifier: Modifier = Modifier,
    color: Color = AirCueThemeDefaults.palette.accent,
    enabled: Boolean = true
) {
    Button(
        onClick = onClick,
        enabled = enabled,
        modifier = modifier.defaultMinSize(minHeight = 48.dp),
        shape = RoundedCornerShape(12.dp),
        colors = ButtonDefaults.buttonColors(
            containerColor = color,
            contentColor = Color.White,
            disabledContainerColor = color.copy(alpha = 0.38f),
            disabledContentColor = Color.White.copy(alpha = 0.72f)
        ),
        contentPadding = PaddingValues(horizontal = 16.dp, vertical = 10.dp)
    ) {
        Text(
            text = text,
            style = MaterialTheme.typography.labelMedium,
            fontWeight = FontWeight.SemiBold,
            maxLines = 1,
            overflow = TextOverflow.Ellipsis
        )
    }
}

@Composable
fun VoiceOrb(
    phase: SessionPhase,
    isListening: Boolean,
    audioLevel: Float,
    enabled: Boolean,
    onClick: () -> Unit,
    modifier: Modifier = Modifier
) {
    val palette = AirCueThemeDefaults.palette
    val clampedLevel = audioLevel.coerceIn(0f, 1f)
    val scale by animateFloatAsState(
        targetValue = if (isListening) 1f + clampedLevel * 0.16f else 1f,
        animationSpec = tween(durationMillis = 120),
        label = "voice_orb_scale"
    )
    val phaseColor = palette.colorForPhase(phase)
    val active = isListening || phase == SessionPhase.EXECUTING || phase == SessionPhase.REFLECTING
    val a11yLabel = when {
        phase == SessionPhase.BLOCKED -> "当前为敏感页面，已暂停语音监听"
        isListening -> "正在聆听，轻点停止"
        else -> "轻点开始持续聆听"
    }

    Box(
        modifier = modifier
            .size(104.dp)
            .semantics { contentDescription = a11yLabel }
            .clip(CircleShape)
            .clickable(enabled = enabled, role = Role.Button, onClick = onClick),
        contentAlignment = Alignment.Center
    ) {
        Box(
            modifier = Modifier
                .size(100.dp)
                .scale(scale)
                .clip(CircleShape)
                .background(
                    if (active) phaseColor.copy(alpha = 0.16f)
                    else palette.pane.copy(alpha = if (palette.isDark) 0.75f else 0.9f)
                )
        )
        Box(
            modifier = Modifier
                .size(74.dp)
                .clip(CircleShape)
                .background(
                    if (active) {
                        Brush.linearGradient(listOf(phaseColor, phaseColor.copy(alpha = 0.84f)))
                    } else {
                        Brush.linearGradient(listOf(Color(0xFF282A30), Color(0xFF141519)))
                    }
                )
                .border(
                    width = 1.dp,
                    color = Color.White.copy(alpha = if (active) 0.28f else 0.14f),
                    shape = CircleShape
                ),
            contentAlignment = Alignment.Center
        ) {
            Icon(
                painter = painterResource(
                    if (isListening) R.drawable.ic_waveform else R.drawable.ic_mic
                ),
                contentDescription = null,
                tint = Color.White.copy(alpha = if (enabled) 1f else 0.5f),
                modifier = Modifier.size(30.dp)
            )
        }
    }
}

@Composable
fun FlashBanner(
    message: String,
    isError: Boolean,
    onDismiss: () -> Unit,
    modifier: Modifier = Modifier
) {
    val palette = AirCueThemeDefaults.palette
    val tint = if (isError) palette.statusStop else palette.statusAmber
    val bg = if (isError) palette.statusRedSoft else palette.statusAmberSoft
    Row(
        modifier = modifier
            .fillMaxWidth()
            .clip(RoundedCornerShape(11.dp))
            .background(bg)
            .border(0.7.dp, tint.copy(alpha = 0.30f), RoundedCornerShape(11.dp))
            .padding(start = 12.dp, top = 8.dp, bottom = 8.dp, end = 4.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(8.dp)
    ) {
        Icon(
            painter = painterResource(if (isError) R.drawable.ic_warning else R.drawable.ic_info),
            contentDescription = null,
            tint = tint,
            modifier = Modifier.size(16.dp)
        )
        Text(
            text = message,
            style = MaterialTheme.typography.bodySmall,
            color = palette.ink,
            modifier = Modifier.weight(1f),
            maxLines = 3,
            overflow = TextOverflow.Ellipsis
        )
        Box(
            modifier = Modifier
                .size(36.dp)
                .clip(CircleShape)
                .clickable(role = Role.Button, onClick = onDismiss)
                .semantics { contentDescription = "关闭提示" },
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

@Composable
fun AirCueTabBar(
    selectedTab: AirCueTab,
    hasMissingPermissions: Boolean,
    onSelect: (AirCueTab) -> Unit,
    modifier: Modifier = Modifier
) {
    val palette = AirCueThemeDefaults.palette
    Row(
        modifier = modifier
            .fillMaxWidth()
            .clip(RoundedCornerShape(14.dp))
            .background(palette.pane)
            .border(0.7.dp, palette.rule, RoundedCornerShape(14.dp))
            .padding(4.dp),
        horizontalArrangement = Arrangement.spacedBy(4.dp)
    ) {
        AirCueTab.entries.forEach { tab ->
            val isSelected = tab == selectedTab
            val iconRes = when (tab) {
                AirCueTab.HOME -> R.drawable.ic_sparkles
                AirCueTab.MODELS -> R.drawable.ic_sliders
                AirCueTab.PERMISSIONS -> R.drawable.ic_shield
                AirCueTab.DIAGNOSTICS -> R.drawable.ic_pulse
            }
            Box(
                modifier = Modifier
                    .weight(1f)
                    .defaultMinSize(minHeight = 48.dp)
                    .clip(RoundedCornerShape(10.dp))
                    .background(if (isSelected) palette.tile else Color.Transparent)
                    .border(
                        width = if (isSelected) 0.7.dp else 0.dp,
                        color = if (isSelected) palette.rule else Color.Transparent,
                        shape = RoundedCornerShape(10.dp)
                    )
                    .semantics {
                        selected = isSelected
                        contentDescription = tab.title + if (tab == AirCueTab.PERMISSIONS && hasMissingPermissions) "，有待授权项" else ""
                    }
                    .clickable(role = Role.Tab) { onSelect(tab) },
                contentAlignment = Alignment.Center
            ) {
                Column(
                    horizontalAlignment = Alignment.CenterHorizontally,
                    verticalArrangement = Arrangement.spacedBy(2.dp)
                ) {
                    Box {
                        Icon(
                            painter = painterResource(iconRes),
                            contentDescription = null,
                            tint = if (isSelected) palette.link else palette.quiet,
                            modifier = Modifier.size(18.dp)
                        )
                        if (tab == AirCueTab.PERMISSIONS && hasMissingPermissions) {
                            Box(
                                modifier = Modifier
                                    .size(7.dp)
                                    .align(Alignment.TopEnd)
                                    .clip(CircleShape)
                                    .background(palette.statusAmber)
                            )
                        }
                    }
                    Text(
                        text = tab.title,
                        fontSize = 10.5.sp,
                        fontWeight = if (isSelected) FontWeight.SemiBold else FontWeight.Medium,
                        color = if (isSelected) palette.link else palette.quiet,
                        maxLines = 1
                    )
                }
            }
        }
    }
}

@Composable
fun KeyHintBadge(text: String, modifier: Modifier = Modifier) {
    val palette = AirCueThemeDefaults.palette
    Box(
        modifier = modifier
            .clip(RoundedCornerShape(6.dp))
            .background(palette.pane)
            .border(0.7.dp, palette.rule, RoundedCornerShape(6.dp))
            .padding(horizontal = 7.dp, vertical = 2.dp)
    ) {
        Text(
            text = text,
            style = MaterialTheme.typography.labelSmall,
            color = palette.quiet
        )
    }
}
