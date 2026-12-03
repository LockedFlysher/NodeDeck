package com.nodedeck.android.ui.theme

import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Typography
import androidx.compose.material3.darkColorScheme
import androidx.compose.material3.lightColorScheme
import androidx.compose.runtime.Composable
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.sp

enum class AppThemeMode(val storageKey: String) {
    SYSTEM("system"),
    LIGHT("light"),
    DARK("dark");

    fun next(): AppThemeMode = when (this) {
        SYSTEM -> LIGHT
        LIGHT -> DARK
        DARK -> SYSTEM
    }

    companion object {
        fun fromKey(key: String?): AppThemeMode =
            entries.firstOrNull { it.storageKey == key } ?: SYSTEM
    }
}

object NodeDeckColors {
    // 1:1 macOS / Windows / Linux Flagship Palette
    val Accent = Color(0xFF0F7D6E)
    val AccentLight = Color(0xFF1CB39D)
    val AccentContainerDark = Color(0xFF103731)
    val AccentContainerLight = Color(0xFFD6F2ED)

    val Online = Color(0xFF22A05B)
    val Offline = Color(0xFFD14348)
    val Warning = Color(0xFFD98218)
    val Cobalt = Color(0xFF3378CC)
    val GpuNvidia = Color(0xFF6FAF08)
    val GpuAmd = Color(0xFFC94A3E)

    // Platform tint accents
    val PlatformMac = Color(0xFF5E6AD2)
    val PlatformWindows = Color(0xFF2B7CE9)
    val PlatformLinux = Color(0xFF0F7D6E)
    val PlatformMobile = Color(0xFFD98218)

    // Deep warm charcoal Dark Mode
    val DarkBg = Color(0xFF131416)
    val DarkSurface = Color(0xFF1C1E21)
    val DarkSurfaceVariant = Color(0xFF26292E)
    val DarkOutline = Color(0xFF31353C)

    // Crisp Apple-style Light Mode
    val LightBg = Color(0xFFF3F4F6)
    val LightSurface = Color(0xFFFFFFFF)
    val LightSurfaceVariant = Color(0xFFE8EAEE)
    val LightOutline = Color(0xFFDFE2E8)
}

private val DarkColors = darkColorScheme(
    primary = NodeDeckColors.AccentLight,
    onPrimary = Color(0xFF042621),
    primaryContainer = NodeDeckColors.AccentContainerDark,
    onPrimaryContainer = Color(0xFFC2F5EC),
    secondary = Color(0xFF5698E8),
    onSecondary = Color(0xFFFFFFFF),
    secondaryContainer = NodeDeckColors.AccentContainerDark,
    onSecondaryContainer = Color(0xFFC2F5EC),
    background = NodeDeckColors.DarkBg,
    onBackground = Color(0xFFF3F4F6),
    surface = NodeDeckColors.DarkSurface,
    onSurface = Color(0xFFF3F4F6),
    surfaceVariant = NodeDeckColors.DarkSurfaceVariant,
    onSurfaceVariant = Color(0xFF9CA3AF),
    outline = NodeDeckColors.DarkOutline,
    outlineVariant = Color(0xFF282B30),
    error = Color(0xFFE05257)
)

private val LightColors = lightColorScheme(
    primary = NodeDeckColors.Accent,
    onPrimary = Color.White,
    primaryContainer = NodeDeckColors.AccentContainerLight,
    onPrimaryContainer = Color(0xFF083831),
    secondary = NodeDeckColors.Cobalt,
    onSecondary = Color.White,
    secondaryContainer = NodeDeckColors.AccentContainerLight,
    onSecondaryContainer = Color(0xFF083831),
    background = NodeDeckColors.LightBg,
    onBackground = Color(0xFF141619),
    surface = NodeDeckColors.LightSurface,
    onSurface = Color(0xFF141619),
    surfaceVariant = NodeDeckColors.LightSurfaceVariant,
    onSurfaceVariant = Color(0xFF5F6672),
    outline = NodeDeckColors.LightOutline,
    outlineVariant = Color(0xFFE6E8ED),
    error = Color(0xFFD14348)
)

private val NodeDeckTypography = Typography(
    titleLarge = TextStyle(
        fontWeight = FontWeight.Bold,
        fontSize = 19.sp,
        lineHeight = 24.sp,
        letterSpacing = (-0.2).sp
    ),
    titleMedium = TextStyle(
        fontWeight = FontWeight.SemiBold,
        fontSize = 15.5.sp,
        lineHeight = 20.sp,
        letterSpacing = (-0.1).sp
    ),
    titleSmall = TextStyle(
        fontWeight = FontWeight.SemiBold,
        fontSize = 13.5.sp,
        lineHeight = 18.sp
    ),
    bodyMedium = TextStyle(
        fontSize = 13.5.sp,
        lineHeight = 19.sp
    ),
    bodySmall = TextStyle(
        fontSize = 12.sp,
        lineHeight = 16.sp
    ),
    labelMedium = TextStyle(
        fontWeight = FontWeight.Medium,
        fontSize = 12.sp,
        lineHeight = 16.sp
    ),
    labelSmall = TextStyle(
        fontWeight = FontWeight.Medium,
        fontSize = 10.5.sp,
        lineHeight = 13.sp,
        fontFamily = FontFamily.Monospace
    )
)

@Composable
fun NodeDeckTheme(
    darkTheme: Boolean = isSystemInDarkTheme(),
    content: @Composable () -> Unit
) {
    MaterialTheme(
        colorScheme = if (darkTheme) DarkColors else LightColors,
        typography = NodeDeckTypography,
        content = content
    )
}
