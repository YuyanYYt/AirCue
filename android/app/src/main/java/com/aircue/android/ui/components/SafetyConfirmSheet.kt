package com.aircue.android.ui.components

import android.graphics.BitmapFactory
import androidx.activity.compose.BackHandler
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import com.aircue.android.R
import com.aircue.android.engine.PrivacyLevel
import com.aircue.android.engine.SafetyConfirmCardUi
import com.aircue.android.engine.SteeringPillState
import com.aircue.android.ui.state.RiskLevelBadge
import com.aircue.android.ui.theme.AirCueThemeDefaults
import com.aircue.android.ui.theme.MonoTextStyle
import com.aircue.android.ui.theme.colorForPhase
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

/**
 * Safety confirmation modal card (LOW / MEDIUM / HIGH).
 * Hard-block actions (`isHardBlock` or `actionKind` in BLOCK/SHELL/HARD_BLOCK) never display an Allow button.
 */
@Composable
fun SafetyConfirmSheet(
    card: SafetyConfirmCardUi,
    onDecision: (cardId: String, approved: Boolean) -> Unit,
    modifier: Modifier = Modifier
) {
    val palette = AirCueThemeDefaults.palette
    val risk = RiskLevelBadge.fromRaw(card.riskLevel)
    val isHardBlock = card.isHardBlock ||
        card.actionKind.uppercase() in setOf("BLOCK", "SHELL", "HARD_BLOCK")
    val headerTint = if (risk == RiskLevelBadge.HIGH || isHardBlock) {
        palette.statusStop
    } else {
        palette.statusAmber
    }

    var thumbnail by remember(card.cardId, card.thumbnailJpeg) {
        mutableStateOf<ImageBitmap?>(null)
    }
    LaunchedEffect(card.cardId, card.thumbnailJpeg) {
        val bytes = card.thumbnailJpeg
        thumbnail = if (bytes == null || bytes.isEmpty() || bytes.size > 512_000) {
            null
        } else {
            withContext(Dispatchers.Default) {
                decodeBoundedThumbnail(bytes, maxEdgePx = 480)
            }
        }
    }

    val parsedPoint = parseNormHint(card.coordinateHint)

    Dialog(
        onDismissRequest = { onDecision(card.cardId, false) },
        properties = DialogProperties(
            dismissOnBackPress = true,
            dismissOnClickOutside = false,
            usePlatformDefaultWidth = false
        )
    ) {
        BackHandler { onDecision(card.cardId, false) }

        Box(
            modifier = modifier
                .fillMaxWidth()
                .padding(horizontal = 16.dp)
                .navigationBarsPadding()
                .imePadding(),
            contentAlignment = Alignment.Center
        ) {
            Surface(
                modifier = Modifier.fillMaxWidth(),
                shape = RoundedCornerShape(20.dp),
                color = palette.tile,
                tonalElevation = 0.dp,
                shadowElevation = 12.dp,
                border = BorderStroke(1.dp, headerTint.copy(alpha = 0.35f))
            ) {
                Column(
                    modifier = Modifier.padding(18.dp),
                    verticalArrangement = Arrangement.spacedBy(12.dp)
                ) {
                    Row(
                        modifier = Modifier.fillMaxWidth(),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(8.dp)
                    ) {
                        Box(
                            modifier = Modifier
                                .size(30.dp)
                                .clip(CircleShape)
                                .background(headerTint.copy(alpha = 0.14f)),
                            contentAlignment = Alignment.Center
                        ) {
                            Icon(
                                painter = painterResource(
                                    if (isHardBlock || risk == RiskLevelBadge.HIGH) R.drawable.ic_warning
                                    else R.drawable.ic_shield
                                ),
                                contentDescription = null,
                                tint = headerTint,
                                modifier = Modifier.size(17.dp)
                            )
                        }
                        Text(
                            text = card.title,
                            style = MaterialTheme.typography.titleMedium,
                            color = palette.ink,
                            modifier = Modifier.weight(1f),
                            maxLines = 2,
                            overflow = TextOverflow.Ellipsis
                        )
                        RiskBadge(risk = risk)
                    }

                    if (card.appName.isNotBlank()) {
                        Row(
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.spacedBy(6.dp)
                        ) {
                            Text(
                                text = "目标应用",
                                style = MaterialTheme.typography.labelSmall,
                                color = palette.quiet
                            )
                            Text(
                                text = card.appName,
                                style = MaterialTheme.typography.labelMedium,
                                color = palette.ink,
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis
                            )
                        }
                    }

                    if (thumbnail != null) {
                        val bmp = thumbnail!!
                        val bmpAspect = (bmp.width.toFloat() / bmp.height.coerceAtLeast(1).toFloat()).coerceIn(0.25f, 4f)
                        BoxWithConstraints(
                            modifier = Modifier
                                .fillMaxWidth()
                                .heightIn(max = 200.dp)
                                .clip(RoundedCornerShape(12.dp))
                                .background(palette.pane)
                                .border(0.8.dp, palette.rule, RoundedCornerShape(12.dp)),
                            contentAlignment = Alignment.Center
                        ) {
                            // Compute exact rendered bitmap bounds so crosshair aligns with zero letterbox drift.
                            val containerW = maxWidth
                            val containerH = if (maxHeight.value.isFinite()) maxHeight else 200.dp
                            val containerAspect = (containerW.value / containerH.value.coerceAtLeast(1f))
                            val renderW = if (bmpAspect >= containerAspect) containerW else containerH * bmpAspect
                            val renderH = if (bmpAspect >= containerAspect) containerW / bmpAspect else containerH
                            Box(modifier = Modifier.width(renderW).height(renderH)) {
                                Image(
                                    bitmap = bmp,
                                    contentDescription = "待确认操作的目标画面预览",
                                    contentScale = ContentScale.FillBounds,
                                    modifier = Modifier.fillMaxSize()
                                )
                                if (parsedPoint != null) {
                                    Canvas(modifier = Modifier.fillMaxSize()) {
                                        val px = size.width * (parsedPoint.first.coerceIn(0, 1000) / 1000f)
                                        val py = size.height * (parsedPoint.second.coerceIn(0, 1000) / 1000f)
                                        drawCircle(
                                            color = palette.accent.copy(alpha = 0.22f),
                                            radius = 18.dp.toPx(),
                                            center = Offset(px, py)
                                        )
                                        drawCircle(
                                            color = palette.accent,
                                            radius = 18.dp.toPx(),
                                            center = Offset(px, py),
                                            style = Stroke(width = 2.dp.toPx())
                                        )
                                        drawCircle(
                                            color = palette.accent,
                                            radius = 3.5.dp.toPx(),
                                            center = Offset(px, py)
                                        )
                                    }
                                }
                            }
                        }
                    }

                    Box(
                        modifier = Modifier
                            .fillMaxWidth()
                            .heightIn(max = 96.dp)
                            .clip(RoundedCornerShape(11.dp))
                            .background(palette.pane)
                            .padding(11.dp)
                            .verticalScroll(rememberScrollState())
                    ) {
                        Text(
                            text = card.detail.ifBlank { card.actionKind },
                            style = MonoTextStyle,
                            color = palette.ink
                        )
                    }

                    Text(
                        text = card.reason,
                        style = MaterialTheme.typography.bodySmall,
                        color = palette.quiet
                    )

                    Row(
                        modifier = Modifier.fillMaxWidth(),
                        horizontalArrangement = Arrangement.spacedBy(10.dp),
                        verticalAlignment = Alignment.CenterVertically
                    ) {
                        SoftButton(
                            text = if (isHardBlock) "知道了" else "取消任务",
                            onClick = { onDecision(card.cardId, false) },
                            modifier = Modifier.weight(1f)
                        )
                        if (!isHardBlock) {
                            PrimaryButton(
                                text = "仅允许这一步",
                                color = if (risk == RiskLevelBadge.HIGH) palette.statusStop else palette.accent,
                                onClick = { onDecision(card.cardId, true) },
                                modifier = Modifier.weight(1f)
                            )
                        }
                    }
                }
            }
        }
    }
}

/**
 * Compose visual counterpart of the pure-Kotlin `SteeringPillState` rendered natively by `OverlayManager`.
 */
@Composable
fun SteeringPillPreview(
    state: SteeringPillState,
    onEmergencyStop: () -> Unit,
    onConfirmDecision: (cardId: String, approved: Boolean) -> Unit,
    modifier: Modifier = Modifier
) {
    val palette = AirCueThemeDefaults.palette
    val phaseColor = palette.colorForPhase(state.phase)
    val privacyColor = when (state.privacyLevel) {
        PrivacyLevel.HARD_BLOCK_RED -> palette.statusStop
        PrivacyLevel.PRIVACY_PAUSE_AMBER -> palette.statusAmber
        PrivacyLevel.NONE -> phaseColor
    }

    Surface(
        modifier = modifier.fillMaxWidth(),
        shape = RoundedCornerShape(18.dp),
        color = Color(0xEB18191B),
        border = BorderStroke(0.9.dp, privacyColor.copy(alpha = 0.45f)),
        shadowElevation = 6.dp
    ) {
        Column(
            modifier = Modifier.padding(horizontal = 12.dp, vertical = 9.dp),
            verticalArrangement = Arrangement.spacedBy(7.dp)
        ) {
            Row(
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(8.dp)
            ) {
                Box(
                    modifier = Modifier
                        .size(8.dp)
                        .clip(CircleShape)
                        .background(privacyColor)
                )
                Text(
                    text = when {
                        state.privacyBadge.isNotBlank() -> state.privacyBadge
                        state.heardPartial.isNotBlank() -> state.heardPartial
                        state.bubbleReply.isNotBlank() -> state.bubbleReply
                        state.guideMode -> "${state.phase.displayLabel} · 只标不点"
                        else -> state.phase.displayLabel
                    },
                    style = MaterialTheme.typography.bodySmall,
                    color = Color(0xFFF3F4F6),
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                    modifier = Modifier.weight(1f)
                )
                if (state.lastLatencyMs > 0L) {
                    Text(
                        text = "${state.lastLatencyMs}ms",
                        style = MonoTextStyle,
                        color = Color(0xFF9CA3B0)
                    )
                }
                Surface(
                    onClick = onEmergencyStop,
                    shape = CircleShape,
                    color = Color(0xFFFF3B30).copy(alpha = 0.88f)
                ) {
                    Row(
                        modifier = Modifier.padding(horizontal = 9.dp, vertical = 4.dp),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(4.dp)
                    ) {
                        Icon(
                            painter = painterResource(R.drawable.ic_stop),
                            contentDescription = "急停",
                            tint = Color.White,
                            modifier = Modifier.size(11.dp)
                        )
                        Text(
                            text = "急停",
                            style = MaterialTheme.typography.labelSmall,
                            color = Color.White,
                            fontWeight = FontWeight.SemiBold
                        )
                    }
                }
            }

            if (state.micPreemptedWarning) {
                Text(
                    text = "麦克风似乎被其他应用抢占（持续静音）",
                    style = MaterialTheme.typography.labelSmall,
                    color = Color(0xFFFFB020)
                )
            }

            val inline = state.pendingConfirm
            if (inline != null) {
                val inlineHardBlock = inline.isHardBlock ||
                    inline.actionKind.uppercase() in setOf("BLOCK", "SHELL", "HARD_BLOCK")
                val inlineRisk = RiskLevelBadge.fromRaw(inline.riskLevel)
                val inlineDetail = inline.detail.trim().takeIf { it.isNotEmpty() && it != inline.title.trim() }
                Row(
                    modifier = Modifier
                        .fillMaxWidth()
                        .clip(RoundedCornerShape(10.dp))
                        .background(
                            if (inlineHardBlock) Color(0x38FF3B30)
                            else Color.White.copy(alpha = 0.08f)
                        )
                        .padding(horizontal = 9.dp, vertical = 6.dp),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(8.dp)
                ) {
                    Column(
                        modifier = Modifier.weight(1f),
                        verticalArrangement = Arrangement.spacedBy(2.dp)
                    ) {
                        Row(
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.spacedBy(6.dp)
                        ) {
                            Text(
                                text = inlineRisk.label,
                                style = MaterialTheme.typography.labelSmall,
                                fontWeight = FontWeight.SemiBold,
                                color = when {
                                    inlineHardBlock || inlineRisk == RiskLevelBadge.HIGH -> Color(0xFFFF8A80)
                                    inlineRisk == RiskLevelBadge.MEDIUM -> Color(0xFFFFB020)
                                    else -> Color(0xFF9CA3B0)
                                }
                            )
                            Text(
                                text = if (inlineHardBlock) "已拦截 · ${inline.title}" else inline.title,
                                style = MaterialTheme.typography.labelSmall,
                                color = if (inlineHardBlock) Color(0xFFFF8A80) else Color.White,
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis,
                                modifier = Modifier.weight(1f)
                            )
                        }
                        if (inlineDetail != null) {
                            Text(
                                text = inlineDetail,
                                style = MaterialTheme.typography.labelSmall,
                                color = Color(0xFFD1D5DB),
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis
                            )
                        }
                    }
                    Surface(
                        onClick = { onConfirmDecision(inline.cardId, false) },
                        shape = RoundedCornerShape(7.dp),
                        color = Color.White.copy(alpha = 0.14f)
                    ) {
                        Text(
                            text = if (inlineHardBlock) "知道了" else "取消",
                            style = MaterialTheme.typography.labelSmall,
                            color = Color.White,
                            modifier = Modifier.padding(horizontal = 8.dp, vertical = 4.dp)
                        )
                    }
                    if (!inlineHardBlock) {
                        Surface(
                            onClick = { onConfirmDecision(inline.cardId, true) },
                            shape = RoundedCornerShape(7.dp),
                            color = Color(0xFF0A84FF)
                        ) {
                            Text(
                                text = "允许",
                                style = MaterialTheme.typography.labelSmall,
                                color = Color.White,
                                fontWeight = FontWeight.SemiBold,
                                modifier = Modifier.padding(horizontal = 8.dp, vertical = 4.dp)
                            )
                        }
                    }
                }
            }
        }
    }
}

private fun decodeBoundedThumbnail(bytes: ByteArray, maxEdgePx: Int): ImageBitmap? {
    val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
    BitmapFactory.decodeByteArray(bytes, 0, bytes.size, bounds)
    if (bounds.outWidth <= 0 || bounds.outHeight <= 0) return null
    var sampleSize = 1
    var largest = maxOf(bounds.outWidth, bounds.outHeight)
    while (largest / sampleSize > maxEdgePx) {
        sampleSize *= 2
    }
    val opts = BitmapFactory.Options().apply { inSampleSize = sampleSize }
    return BitmapFactory.decodeByteArray(bytes, 0, bytes.size, opts)?.asImageBitmap()
}

private fun parseNormHint(hint: String?): Pair<Int, Int>? {
    if (hint.isNullOrBlank()) return null
    val trimmed = hint.trim()
    // Only plot normalized 0..1000 coordinates; reject pixel hints (e.g. "px" / "×")
    if (trimmed.contains("px", ignoreCase = true) || trimmed.contains('×')) return null
    val kvMatch = Regex("""x\s*[=:]\s*(\d{1,4})\D{1,8}y\s*[=:]\s*(\d{1,4})""", RegexOption.IGNORE_CASE).find(trimmed)
    val match = kvMatch ?: Regex("""^\(?(\d{1,4})\s*[,，]\s*(\d{1,4})\)?$""").find(trimmed) ?: return null
    val x = match.groupValues[1].toIntOrNull() ?: return null
    val y = match.groupValues[2].toIntOrNull() ?: return null
    if (x !in 0..1000 || y !in 0..1000) return null
    return x to y
}
