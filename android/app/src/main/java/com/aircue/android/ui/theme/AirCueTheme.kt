package com.aircue.android.ui.theme

import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Shapes
import androidx.compose.material3.Typography
import androidx.compose.material3.darkColorScheme
import androidx.compose.material3.lightColorScheme
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.Immutable
import androidx.compose.runtime.staticCompositionLocalOf
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.aircue.android.engine.SessionPhase

/**
 * Restrained Obsidian / Graphite / Silver + Apple Blue design tokens inspired by Sources/Design.swift.
 */
@Immutable
data class AirCuePalette(
    val isDark: Boolean,
    val paper: Color,
    val pane: Color,
    val tile: Color,
    val ink: Color,
    val quiet: Color,
    val rule: Color,
    val accent: Color,
    val accentSoft: Color,
    val link: Color,
    val statusListening: Color,
    val statusExecuting: Color,
    val statusReflecting: Color,
    val statusStop: Color,
    val statusBlocked: Color,
    val statusOk: Color,
    val statusAmber: Color,
    val statusAmberSoft: Color,
    val statusRedSoft: Color,
    val cardBorderTop: Color
)

private val LightPalette = AirCuePalette(
    isDark = false,
    paper = Color(0xFFF4F5F7),
    pane = Color(0xFFE7E9EE),
    tile = Color(0xFFFFFFFF),
    ink = Color(0xFF141518),
    quiet = Color(0xFF6D727D),
    rule = Color(0x17141518),
    accent = Color(0xFF007AFF),
    accentSoft = Color(0x1F007AFF),
    link = Color(0xFF005BC5),
    statusListening = Color(0xFF007AFF),
    statusExecuting = Color(0xFF008AA6),
    statusReflecting = Color(0xFFD97706),
    statusStop = Color(0xFFE03131),
    statusBlocked = Color(0xFFB42318),
    statusOk = Color(0xFF28A745),
    statusAmber = Color(0xFFD97706),
    statusAmberSoft = Color(0x1EFF9500),
    statusRedSoft = Color(0x18E03131),
    cardBorderTop = Color(0xCCFFFFFF)
)

private val DarkPalette = AirCuePalette(
    isDark = true,
    paper = Color(0xFF111317),
    pane = Color(0xFF1C1F26),
    tile = Color(0xFF22252C),
    ink = Color(0xFFF3F4F6),
    quiet = Color(0xFF9CA3B0),
    rule = Color(0x1CFFFFFF),
    accent = Color(0xFF0A84FF),
    accentSoft = Color(0x2E0A84FF),
    link = Color(0xFF67B6FF),
    statusListening = Color(0xFF0A84FF),
    statusExecuting = Color(0xFF22B8CF),
    statusReflecting = Color(0xFFFFB020),
    statusStop = Color(0xFFFF453A),
    statusBlocked = Color(0xFFFF6B6B),
    statusOk = Color(0xFF34C759),
    statusAmber = Color(0xFFFF9F0A),
    statusAmberSoft = Color(0x29FF9F0A),
    statusRedSoft = Color(0x29FF453A),
    cardBorderTop = Color(0x28FFFFFF)
)

val LocalAirCuePalette = staticCompositionLocalOf { LightPalette }

object AirCueThemeDefaults {
    val palette: AirCuePalette
        @Composable get() = LocalAirCuePalette.current
}

fun AirCuePalette.colorForPhase(phase: SessionPhase): Color = when (phase) {
    SessionPhase.IDLE -> statusOk
    SessionPhase.LISTENING -> statusListening
    SessionPhase.THINKING -> accent
    SessionPhase.EXECUTING -> statusExecuting
    SessionPhase.REFLECTING -> statusReflecting
    SessionPhase.EMERGENCY_STOP -> statusStop
    SessionPhase.BLOCKED -> statusBlocked
}

private val LightColorScheme = lightColorScheme(
    primary = Color(0xFF007AFF),
    onPrimary = Color.White,
    primaryContainer = Color(0xFFDCEBFF),
    onPrimaryContainer = Color(0xFF003B85),
    secondary = Color(0xFF6D727D),
    onSecondary = Color.White,
    background = Color(0xFFF4F5F7),
    onBackground = Color(0xFF141518),
    surface = Color(0xFFFFFFFF),
    onSurface = Color(0xFF141518),
    surfaceVariant = Color(0xFFE7E9EE),
    onSurfaceVariant = Color(0xFF5A5F6A),
    outline = Color(0x26141518),
    error = Color(0xFFE03131),
    onError = Color.White
)

private val DarkColorScheme = darkColorScheme(
    primary = Color(0xFF0A84FF),
    onPrimary = Color.White,
    primaryContainer = Color(0xFF0E2B4D),
    onPrimaryContainer = Color(0xFF9CD0FF),
    secondary = Color(0xFF9CA3B0),
    onSecondary = Color(0xFF111317),
    background = Color(0xFF111317),
    onBackground = Color(0xFFF3F4F6),
    surface = Color(0xFF22252C),
    onSurface = Color(0xFFF3F4F6),
    surfaceVariant = Color(0xFF1C1F26),
    onSurfaceVariant = Color(0xFF9CA3B0),
    outline = Color(0x2EFFFFFF),
    error = Color(0xFFFF453A),
    onError = Color.White
)

private val AirCueTypography = Typography(
    headlineSmall = TextStyle(
        fontSize = 20.sp,
        lineHeight = 26.sp,
        fontWeight = FontWeight.SemiBold,
        letterSpacing = (-0.2).sp
    ),
    titleMedium = TextStyle(
        fontSize = 15.sp,
        lineHeight = 21.sp,
        fontWeight = FontWeight.SemiBold
    ),
    titleSmall = TextStyle(
        fontSize = 13.5.sp,
        lineHeight = 19.sp,
        fontWeight = FontWeight.SemiBold
    ),
    bodyMedium = TextStyle(
        fontSize = 13.sp,
        lineHeight = 19.sp,
        fontWeight = FontWeight.Normal
    ),
    bodySmall = TextStyle(
        fontSize = 11.5.sp,
        lineHeight = 16.5.sp,
        fontWeight = FontWeight.Normal
    ),
    labelMedium = TextStyle(
        fontSize = 12.sp,
        lineHeight = 16.sp,
        fontWeight = FontWeight.Medium
    ),
    labelSmall = TextStyle(
        fontSize = 10.5.sp,
        lineHeight = 14.sp,
        fontWeight = FontWeight.Medium
    )
)

val MonoTextStyle = TextStyle(
    fontFamily = FontFamily.Monospace,
    fontSize = 11.5.sp,
    lineHeight = 16.sp,
    fontFeatureSettings = "tnum"
)

private val AirCueShapes = Shapes(
    small = RoundedCornerShape(8.dp),
    medium = RoundedCornerShape(12.dp),
    large = RoundedCornerShape(16.dp),
    extraLarge = RoundedCornerShape(22.dp)
)

@Composable
fun AirCueTheme(
    darkTheme: Boolean = isSystemInDarkTheme(),
    content: @Composable () -> Unit
) {
    val palette = if (darkTheme) DarkPalette else LightPalette
    val scheme = if (darkTheme) DarkColorScheme else LightColorScheme
    CompositionLocalProvider(LocalAirCuePalette provides palette) {
        MaterialTheme(
            colorScheme = scheme,
            typography = AirCueTypography,
            shapes = AirCueShapes,
            content = content
        )
    }
}
