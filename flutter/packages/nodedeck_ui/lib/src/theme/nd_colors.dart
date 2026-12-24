// ignore: deprecated_member_use
import 'package:flutter/material.dart';

/// Complete NodeDeck v4.0 color system implemented as a [ThemeExtension].
///
/// Covers exact Light & Dark surface tokens, typography ink tokens, brand &
/// semantic colors, telemetry metric colors, and deterministic host avatar
/// palette helpers.
@immutable
class NdPalette extends ThemeExtension<NdPalette> {
  const NdPalette({
    required this.brightness,
    required this.windowBg,
    required this.sidebarBg,
    required this.cardBg,
    required this.cardHover,
    required this.modalBg,
    required this.inputBg,
    required this.segmentedBg,
    required this.divider,
    required this.border,
    required this.textPrimary,
    required this.textSecondary,
    required this.textTertiary,
    required this.accent,
    required this.accentHover,
    required this.cloud,
    required this.cloudText,
    required this.ssh,
    required this.sshText,
    required this.online,
    required this.warning,
    required this.critical,
    required this.speaking,
    required this.cpu,
    required this.memory,
    required this.disk,
    required this.load,
    required this.amdGpu,
    required this.avatarPalette,
  });

  final Brightness brightness;

  // Surfaces
  final Color windowBg;
  final Color sidebarBg;
  final Color cardBg;
  final Color cardHover;
  final Color modalBg;
  final Color inputBg;
  final Color segmentedBg;

  // Strokes
  final Color divider;
  final Color border;

  // Text
  final Color textPrimary;
  final Color textSecondary;
  final Color textTertiary;

  // Brand & Semantic
  final Color accent;
  final Color accentHover;
  final Color cloud;
  final Color cloudText;
  final Color ssh;
  final Color sshText;
  final Color online;
  final Color warning;
  final Color critical;
  final Color speaking;

  // Telemetry & Hardware
  final Color cpu;
  final Color memory;
  final Color disk;
  final Color load;
  final Color amdGpu;

  // Deterministic host avatar palette
  final List<Color> avatarPalette;

  static const List<Color> defaultAvatarPalette = <Color>[
    Color(0xFF1F7873), // Teal
    Color(0xFF33619E), // Cobalt
    Color(0xFF916130), // Ochre
    Color(0xFF70578C), // Plum
  ];

  static const List<Color> darkAvatarPalette = <Color>[
    Color(0xFF2DD4BF), // Bright Teal
    Color(0xFF60A5FA), // Bright Cobalt
    Color(0xFFFB923C), // Bright Ochre
    Color(0xFFC084FC), // Bright Plum
  ];

  static const NdPalette light = NdPalette(
    brightness: Brightness.light,
    windowBg: Color(0xFFF5F5F7),
    sidebarBg: Color(0xFFEBEBEF),
    cardBg: Color(0xFFFFFFFF),
    cardHover: Color(0xFFF2F2F6),
    modalBg: Color(0xFFFFFFFF),
    inputBg: Color(0xF0FFFFFF), // #FFFFFF @ 94%
    segmentedBg: Color(0x0E000000), // #000000 @ 5.5%
    divider: Color(0x16000000), // #000000 @ 8.5%
    border: Color(0x1F000000), // #000000 @ 12%
    textPrimary: Color(0xFF1C1C1E),
    textSecondary: Color(0x9E1C1C1E), // #1C1C1E @ 62%
    textTertiary: Color(0x6B1C1C1E), // #1C1C1E @ 42%
    accent: Color(0xFF148575),
    accentHover: Color(0xFF107062),
    cloud: Color(0xFF0EA5E9),
    cloudText: Color(0xFF0284C7),
    ssh: Color(0xFFF59E0B),
    sshText: Color(0xFFB45309),
    online: Color(0xFF299E5E),
    warning: Color(0xFFD6851F),
    critical: Color(0xFFC73B40),
    speaking: Color(0xFF10B981),
    cpu: Color(0xFF1A8A7A),
    memory: Color(0xFFC77326),
    disk: Color(0xFF2E6BB3),
    load: Color(0xFFAB4A4F),
    amdGpu: Color(0xFFC7473D),
    avatarPalette: defaultAvatarPalette,
  );

  static const NdPalette dark = NdPalette(
    brightness: Brightness.dark,
    windowBg: Color(0xFF1E1E1E),
    sidebarBg: Color(0xFF252527),
    cardBg: Color(0xFF29292C),
    cardHover: Color(0xFF303034),
    modalBg: Color(0xFF27272A),
    inputBg: Color(0xB8141416), // #141416 @ 72%
    segmentedBg: Color(0x8C141416), // #141416 @ 55%
    divider: Color(0x16FFFFFF), // #FFFFFF @ 8.5%
    border: Color(0x1CFFFFFF), // #FFFFFF @ 11%
    textPrimary: Color(0xFFF2F2F4),
    textSecondary: Color(0x9EEBEBF5), // #EBEBF5 @ 62%
    textTertiary: Color(0x5CEBEBF5), // #EBEBF5 @ 36%
    accent: Color(0xFF22B8A6),
    accentHover: Color(0xFF2DD4BF),
    cloud: Color(0xFF38BDF8),
    cloudText: Color(0xFF38BDF8),
    ssh: Color(0xFFF59E0B),
    sshText: Color(0xFFFBBF24),
    online: Color(0xFF34D399),
    warning: Color(0xFFF59E0B),
    critical: Color(0xFFF87171),
    speaking: Color(0xFF34D399),
    cpu: Color(0xFF2DD4BF),
    memory: Color(0xFFFB923C),
    disk: Color(0xFF60A5FA),
    load: Color(0xFFF87171),
    amdGpu: Color(0xFFFB7185),
    avatarPalette: darkAvatarPalette,
  );

  bool get isDark => brightness == Brightness.dark;

  /// Returns [critical] when [fraction] >= 0.92, [warning] when >= 0.80,
  /// otherwise [base].
  Color severityColor(double fraction, Color base) {
    if (fraction >= 0.92) return critical;
    if (fraction >= 0.80) return warning;
    return base;
  }

  /// Deterministically maps a host [alias] to one of [avatarPalette] colors,
  /// matching macOS `AppTheme.avatarColor` and `02_core_nav.js` UTF-16 sum hash.
  Color avatarColorFor(String alias) {
    final palette = avatarPalette.isEmpty
        ? (isDark ? darkAvatarPalette : defaultAvatarPalette)
        : avatarPalette;
    var sum = 0;
    for (final unit in alias.codeUnits) {
      sum += unit;
    }
    return palette[sum % palette.length];
  }

  /// Brightened, high-contrast icon foreground on dark surfaces, or crisp
  /// saturated ink on light surfaces.
  Color avatarForegroundFor(String alias) {
    final base = avatarColorFor(alias);
    if (!isDark) {
      return base;
    }
    if (base.computeLuminance() >= 0.25) {
      return Color.lerp(base, Colors.white, 0.22)!;
    }
    final r = ((base.r * 255.0).round() + 58).clamp(0, 255);
    final g = ((base.g * 255.0).round() + 58).clamp(0, 255);
    final b = ((base.b * 255.0).round() + 58).clamp(0, 255);
    return Color.fromARGB(255, r, g, b);
  }

  @override
  NdPalette copyWith({
    Brightness? brightness,
    Color? windowBg,
    Color? sidebarBg,
    Color? cardBg,
    Color? cardHover,
    Color? modalBg,
    Color? inputBg,
    Color? segmentedBg,
    Color? divider,
    Color? border,
    Color? textPrimary,
    Color? textSecondary,
    Color? textTertiary,
    Color? accent,
    Color? accentHover,
    Color? cloud,
    Color? cloudText,
    Color? ssh,
    Color? sshText,
    Color? online,
    Color? warning,
    Color? critical,
    Color? speaking,
    Color? cpu,
    Color? memory,
    Color? disk,
    Color? load,
    Color? amdGpu,
    List<Color>? avatarPalette,
  }) {
    return NdPalette(
      brightness: brightness ?? this.brightness,
      windowBg: windowBg ?? this.windowBg,
      sidebarBg: sidebarBg ?? this.sidebarBg,
      cardBg: cardBg ?? this.cardBg,
      cardHover: cardHover ?? this.cardHover,
      modalBg: modalBg ?? this.modalBg,
      inputBg: inputBg ?? this.inputBg,
      segmentedBg: segmentedBg ?? this.segmentedBg,
      divider: divider ?? this.divider,
      border: border ?? this.border,
      textPrimary: textPrimary ?? this.textPrimary,
      textSecondary: textSecondary ?? this.textSecondary,
      textTertiary: textTertiary ?? this.textTertiary,
      accent: accent ?? this.accent,
      accentHover: accentHover ?? this.accentHover,
      cloud: cloud ?? this.cloud,
      cloudText: cloudText ?? this.cloudText,
      ssh: ssh ?? this.ssh,
      sshText: sshText ?? this.sshText,
      online: online ?? this.online,
      warning: warning ?? this.warning,
      critical: critical ?? this.critical,
      speaking: speaking ?? this.speaking,
      cpu: cpu ?? this.cpu,
      memory: memory ?? this.memory,
      disk: disk ?? this.disk,
      load: load ?? this.load,
      amdGpu: amdGpu ?? this.amdGpu,
      avatarPalette: avatarPalette ?? this.avatarPalette,
    );
  }

  @override
  NdPalette lerp(covariant ThemeExtension<NdPalette>? other, double t) {
    if (other is! NdPalette) return this;
    return NdPalette(
      brightness: t < 0.5 ? brightness : other.brightness,
      windowBg: Color.lerp(windowBg, other.windowBg, t)!,
      sidebarBg: Color.lerp(sidebarBg, other.sidebarBg, t)!,
      cardBg: Color.lerp(cardBg, other.cardBg, t)!,
      cardHover: Color.lerp(cardHover, other.cardHover, t)!,
      modalBg: Color.lerp(modalBg, other.modalBg, t)!,
      inputBg: Color.lerp(inputBg, other.inputBg, t)!,
      segmentedBg: Color.lerp(segmentedBg, other.segmentedBg, t)!,
      divider: Color.lerp(divider, other.divider, t)!,
      border: Color.lerp(border, other.border, t)!,
      textPrimary: Color.lerp(textPrimary, other.textPrimary, t)!,
      textSecondary: Color.lerp(textSecondary, other.textSecondary, t)!,
      textTertiary: Color.lerp(textTertiary, other.textTertiary, t)!,
      accent: Color.lerp(accent, other.accent, t)!,
      accentHover: Color.lerp(accentHover, other.accentHover, t)!,
      cloud: Color.lerp(cloud, other.cloud, t)!,
      cloudText: Color.lerp(cloudText, other.cloudText, t)!,
      ssh: Color.lerp(ssh, other.ssh, t)!,
      sshText: Color.lerp(sshText, other.sshText, t)!,
      online: Color.lerp(online, other.online, t)!,
      warning: Color.lerp(warning, other.warning, t)!,
      critical: Color.lerp(critical, other.critical, t)!,
      speaking: Color.lerp(speaking, other.speaking, t)!,
      cpu: Color.lerp(cpu, other.cpu, t)!,
      memory: Color.lerp(memory, other.memory, t)!,
      disk: Color.lerp(disk, other.disk, t)!,
      load: Color.lerp(load, other.load, t)!,
      amdGpu: Color.lerp(amdGpu, other.amdGpu, t)!,
      avatarPalette: t < 0.5 ? avatarPalette : other.avatarPalette,
    );
  }
}

/// Convenience accessor for [NdPalette] on [BuildContext].
extension NdPaletteContext on BuildContext {
  NdPalette get nd {
    final ext = Theme.of(this).extension<NdPalette>();
    if (ext != null) return ext;
    return Theme.of(this).brightness == Brightness.dark
        ? NdPalette.dark
        : NdPalette.light;
  }
}
