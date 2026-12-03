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
    // 1:1 macOS Flagship Theme Tokens
    val Accent = Color(0xFF148575)
    val AccentLight = Color(0xFF1A9E8B)
    val AccentContainerDark = Color(0xFF123D37)
    val AccentContainerLight = Color(0xFFD2EFEA)

    val Online = Color(0xFF299E5E)
    val Offline = Color(0xFFC74045)
    val Warning = Color(0xFFD6851F)
    val GpuNvidia = Color(0xFF76B900)
    val GpuAmd = Color(0xFFC7473D)

    // Warm neutral charcoal (matches macOS/Windows/Linux Dark Mode)
    val DarkBg = Color(0xFF1E1E1E)
    val DarkSurface = Color(0xFF252527)
    val DarkSurfaceVariant = Color(0xFF2C2C30)
    val DarkOutline = Color(0xFF3A3A3F)

    // Crisp Apple-style Light Mode (matches macOS/Windows/Linux Light Mode)
    val LightBg = Color(0xFFF5F5F7)
    val LightSurface = Color(0xFFFFFFFF)
    val LightSurfaceVariant = Color(0xFFEBEBEF)
    val LightOutline = Color(0xFFD2D2D7)
}

private val DarkColors = darkColorScheme(
    primary = NodeDeckColors.AccentLight,
    onPrimary = Color(0xFFFFFFFF),
    primaryContainer = NodeDeckColors.AccentContainerDark,
    onPrimaryContainer = Color(0xFFC0F2EA),
    secondary = Color(0xFF2E7ABF),
    onSecondary = Color(0xFFFFFFFF),
    secondaryContainer = NodeDeckColors.AccentContainerDark,
    onSecondaryContainer = Color(0xFFC0F2EA),
    background = NodeDeckColors.DarkBg,
    onBackground = Color(0xFFF2F2F4),
    surface = NodeDeckColors.DarkSurface,
    onSurface = Color(0xFFF2F2F4),
    surfaceVariant = NodeDeckColors.DarkSurfaceVariant,
    onSurfaceVariant = Color(0xFFA0A0A8),
    outline = NodeDeckColors.DarkOutline,
    error = Color(0xFFC73B40)
)

private val LightColors = lightColorScheme(
    primary = NodeDeckColors.Accent,
    onPrimary = Color.White,
    primaryContainer = NodeDeckColors.AccentContainerLight,
    onPrimaryContainer = Color(0xFF0A3630),
    secondary = Color(0xFF2E7ABF),
    onSecondary = Color.White,
    secondaryContainer = NodeDeckColors.AccentContainerLight,
    onSecondaryContainer = Color(0xFF0A3630),
    background = NodeDeckColors.LightBg,
    onBackground = Color(0xFF1C1C1E),
    surface = NodeDeckColors.LightSurface,
    onSurface = Color(0xFF1C1C1E),
    surfaceVariant = NodeDeckColors.LightSurfaceVariant,
    onSurfaceVariant = Color(0xFF636366),
    outline = NodeDeckColors.LightOutline,
    error = Color(0xFFC73B40)
)

private val NodeDeckTypography = Typography(
    titleLarge = TextStyle(
        fontWeight = FontWeight.SemiBold,
        fontSize = 20.sp,
        lineHeight = 26.sp
    ),
    titleMedium = TextStyle(
        fontWeight = FontWeight.SemiBold,
        fontSize = 16.sp,
        lineHeight = 22.sp
    ),
    titleSmall = TextStyle(
        fontWeight = FontWeight.Medium,
        fontSize = 14.sp,
        lineHeight = 20.sp
    ),
    bodyMedium = TextStyle(
        fontSize = 14.sp,
        lineHeight = 20.sp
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
        fontSize = 11.sp,
        lineHeight = 14.sp,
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
