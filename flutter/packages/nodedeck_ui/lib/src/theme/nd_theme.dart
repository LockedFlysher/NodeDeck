import 'dart:io' show Platform;

import 'package:flutter/foundation.dart' show kIsWeb;
// ignore: deprecated_member_use
import 'package:flutter/material.dart';

import 'nd_colors.dart';

/// Standard corner radii for NodeDeck v4.0 desktop and mobile surfaces.
abstract final class NdRadii {
  static const double card = 8.0;
  static const double control = 7.0;
  static const double button = 6.0;
  static const double modal = 12.0;
  static const double pill = 999.0;

  static const BorderRadius cardBorder = BorderRadius.all(Radius.circular(card));
  static const BorderRadius controlBorder = BorderRadius.all(Radius.circular(control));
  static const BorderRadius buttonBorder = BorderRadius.all(Radius.circular(button));
  static const BorderRadius modalBorder = BorderRadius.all(Radius.circular(modal));
  static const BorderRadius pillBorder = BorderRadius.all(Radius.circular(pill));
}

/// Consistent spacing scale for compact desktop-density layouts.
abstract final class NdSpacing {
  static const double xs = 4.0;
  static const double sm = 8.0;
  static const double md = 12.0;
  static const double lg = 16.0;
  static const double xl = 20.0;
  static const double xxl = 24.0;
}

/// Crisp desktop typography & tabular-figure helpers.
abstract final class NdTextStyles {
  static const String uiFontFamily = 'SF Pro Text';

  static const List<String> uiFontFallback = <String>[
    'SF Pro Display',
    'Segoe UI Variable',
    'Segoe UI',
    'PingFang SC',
    'Microsoft YaHei UI',
    'Noto Sans CJK SC',
    'Inter',
    'sans-serif',
  ];

  static const String monoFontFamily = 'SF Mono';

  static const List<String> monoFontFallback = <String>[
    'JetBrains Mono',
    'Cascadia Mono',
    'Consolas',
    'Menlo',
    'Monaco',
    'monospace',
  ];

  static TextStyle ui({
    double fontSize = 13.0,
    FontWeight fontWeight = FontWeight.w400,
    Color? color,
    double? height,
    double? letterSpacing,
    bool tabularFigures = false,
  }) {
    return TextStyle(
      fontFamily: uiFontFamily,
      fontFamilyFallback: uiFontFallback,
      fontSize: fontSize,
      fontWeight: fontWeight,
      color: color,
      height: height,
      letterSpacing: letterSpacing,
      fontFeatures: tabularFigures
          ? const <FontFeature>[FontFeature.tabularFigures()]
          : null,
    );
  }

  /// Monospace / tabular-figure helper for IPs, ports, latencies, bitrates,
  /// percentages, room codes, and process metrics.
  static TextStyle mono({
    double fontSize = 12.0,
    FontWeight fontWeight = FontWeight.w500,
    Color? color,
    double? height,
    double? letterSpacing,
  }) {
    return TextStyle(
      fontFamily: monoFontFamily,
      fontFamilyFallback: monoFontFallback,
      fontSize: fontSize,
      fontWeight: fontWeight,
      color: color,
      height: height,
      letterSpacing: letterSpacing,
      fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
    );
  }
}

/// NodeDeck v4.0 [ThemeData] factory for Light and Dark modes.
abstract final class NdTheme {
  static final ThemeData _lightTheme = _build(NdPalette.light);
  static final ThemeData _darkTheme = _build(NdPalette.dark);

  static ThemeData light() => _lightTheme;

  static ThemeData dark() => _darkTheme;

  static ThemeData _build(NdPalette p) {
    final isDark = p.isDark;
    final isMobile = !kIsWeb && (Platform.isIOS || Platform.isAndroid);
    final colorScheme = ColorScheme(
      brightness: p.brightness,
      primary: p.accent,
      onPrimary: Colors.white,
      secondary: p.cloud,
      onSecondary: Colors.white,
      error: p.critical,
      onError: Colors.white,
      surface: p.cardBg,
      onSurface: p.textPrimary,
      outline: p.border,
      outlineVariant: p.divider,
    );

    final baseTextTheme = TextTheme(
      headlineSmall: NdTextStyles.ui(
        fontSize: 18,
        fontWeight: FontWeight.w600,
        color: p.textPrimary,
        letterSpacing: -0.2,
      ),
      titleLarge: NdTextStyles.ui(
        fontSize: 16,
        fontWeight: FontWeight.w600,
        color: p.textPrimary,
        letterSpacing: -0.15,
      ),
      titleMedium: NdTextStyles.ui(
        fontSize: 14,
        fontWeight: FontWeight.w600,
        color: p.textPrimary,
      ),
      titleSmall: NdTextStyles.ui(
        fontSize: 13,
        fontWeight: FontWeight.w600,
        color: p.textPrimary,
      ),
      bodyLarge: NdTextStyles.ui(
        fontSize: 13.5,
        fontWeight: FontWeight.w400,
        color: p.textPrimary,
        height: 1.4,
      ),
      bodyMedium: NdTextStyles.ui(
        fontSize: 13,
        fontWeight: FontWeight.w400,
        color: p.textPrimary,
        height: 1.4,
      ),
      bodySmall: NdTextStyles.ui(
        fontSize: 12,
        fontWeight: FontWeight.w400,
        color: p.textSecondary,
        height: 1.35,
      ),
      labelLarge: NdTextStyles.ui(
        fontSize: 12.5,
        fontWeight: FontWeight.w500,
        color: p.textPrimary,
      ),
      labelMedium: NdTextStyles.ui(
        fontSize: 11.5,
        fontWeight: FontWeight.w500,
        color: p.textSecondary,
      ),
      labelSmall: NdTextStyles.ui(
        fontSize: 10.5,
        fontWeight: FontWeight.w500,
        color: p.textTertiary,
      ),
    );

    return ThemeData(
      useMaterial3: true,
      brightness: p.brightness,
      colorScheme: colorScheme,
      scaffoldBackgroundColor: p.windowBg,
      canvasColor: p.windowBg,
      cardColor: p.cardBg,
      dividerColor: p.divider,
      fontFamily: NdTextStyles.uiFontFamily,
      fontFamilyFallback: NdTextStyles.uiFontFallback,
      textTheme: baseTextTheme,
      iconTheme: IconThemeData(color: p.textPrimary),
      splashFactory: isMobile ? null : NoSplash.splashFactory,
      highlightColor: isMobile
          ? (isDark
              ? Colors.white.withValues(alpha: 0.08)
              : Colors.black.withValues(alpha: 0.06))
          : Colors.transparent,
      splashColor: isMobile
          ? p.accent.withValues(alpha: 0.12)
          : Colors.transparent,
      hoverColor: isDark
          ? Colors.white.withValues(alpha: 0.05)
          : Colors.black.withValues(alpha: 0.04),
      focusColor: p.accent.withValues(alpha: 0.22),
      visualDensity: isMobile ? VisualDensity.standard : VisualDensity.compact,
      dividerTheme: DividerThemeData(
        color: p.divider,
        thickness: 1,
        space: 1,
      ),
      dialogTheme: DialogThemeData(
        backgroundColor: p.modalBg,
        surfaceTintColor: Colors.transparent,
        elevation: 16,
        shape: RoundedRectangleBorder(
          borderRadius: NdRadii.modalBorder,
          side: BorderSide(color: p.border, width: 1),
        ),
      ),
      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor: p.inputBg,
        isDense: true,
        contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
        hintStyle: NdTextStyles.ui(fontSize: 12.5, color: p.textTertiary),
        labelStyle: NdTextStyles.ui(fontSize: 12, color: p.textSecondary),
        border: OutlineInputBorder(
          borderRadius: NdRadii.controlBorder,
          borderSide: BorderSide(color: p.border, width: 1),
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: NdRadii.controlBorder,
          borderSide: BorderSide(color: p.border, width: 1),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: NdRadii.controlBorder,
          borderSide: BorderSide(color: p.accent, width: 1.5),
        ),
        errorBorder: OutlineInputBorder(
          borderRadius: NdRadii.controlBorder,
          borderSide: BorderSide(color: p.critical, width: 1.2),
        ),
      ),
      tooltipTheme: TooltipThemeData(
        waitDuration: const Duration(milliseconds: 450),
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
        decoration: BoxDecoration(
          color: isDark ? const Color(0xFF1A1A1D) : const Color(0xFF262629),
          borderRadius: NdRadii.buttonBorder,
          border: Border.all(
            color: Colors.white.withValues(alpha: 0.12),
            width: 1,
          ),
        ),
        textStyle: NdTextStyles.ui(fontSize: 11.5, color: const Color(0xFFF2F2F4)),
      ),
      scrollbarTheme: ScrollbarThemeData(
        thickness: WidgetStateProperty.all(6),
        radius: const Radius.circular(3),
        thumbColor: WidgetStateProperty.resolveWith((states) {
          final hovered = states.contains(WidgetState.hovered) ||
              states.contains(WidgetState.dragged);
          if (isDark) {
            return Colors.white.withValues(alpha: hovered ? 0.30 : 0.16);
          }
          return Colors.black.withValues(alpha: hovered ? 0.28 : 0.14);
        }),
      ),
      switchTheme: SwitchThemeData(
        thumbColor: WidgetStateProperty.all(Colors.white),
        trackColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.selected)) return p.accent;
          return isDark
              ? Colors.white.withValues(alpha: 0.18)
              : Colors.black.withValues(alpha: 0.16);
        }),
        trackOutlineColor: WidgetStateProperty.all(Colors.transparent),
      ),
      extensions: <ThemeExtension<dynamic>>[p],
    );
  }
}
