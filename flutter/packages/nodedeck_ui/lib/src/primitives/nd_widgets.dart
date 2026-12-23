import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';

import '../icons/nd_icons.dart';
import '../theme/nd_colors.dart';
import '../theme/nd_theme.dart';
import 'nd_buttons.dart';

/// Deterministic rounded-square host avatar (34px sidebar / 52px detail header)
/// with hash-selected palette color and icon inferred from [alias] and [platform].
class HostAvatar extends StatelessWidget {
  const HostAvatar({
    super.key,
    required this.alias,
    this.platform = '',
    this.size = 34.0,
    this.borderRadius,
  });

  final String alias;
  final String platform;
  final double size;
  final double? borderRadius;

  static NdIconData inferIcon(String alias, String platform) {
    final low = '$alias $platform'.toLowerCase();
    if (RegExp(r'phone|ipad|iphone|android|termux').hasMatch(low)) {
      return NdIconData.phone;
    }
    if (RegExp(r'cluster|slurm|hpc').hasMatch(low)) {
      return NdIconData.cluster;
    }
    if (RegExp(r'gpu|rtx|a100|h100|4090|5090').hasMatch(low)) {
      return NdIconData.cpu;
    }
    if (RegExp(r'workstation|desktop|laptop|studio|mac|win').hasMatch(low)) {
      return NdIconData.desktop;
    }
    if (RegExp(r'cloud|vps|vm').hasMatch(low)) {
      return NdIconData.cloud;
    }
    return NdIconData.server;
  }

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    final base = p.avatarColorFor(alias);
    final fg = p.avatarForegroundFor(alias);
    final radius = borderRadius ?? (size >= 44 ? 11.0 : 8.0);
    final iconSize = size * 0.50;

    return Container(
      width: size,
      height: size,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: base.withValues(alpha: p.isDark ? 0.18 : 0.13),
        borderRadius: BorderRadius.circular(radius),
        border: Border.all(
          color: base.withValues(alpha: p.isDark ? 0.34 : 0.28),
          width: 1,
        ),
      ),
      child: NdIcon(
        inferIcon(alias, platform),
        size: iconSize,
        color: fg,
        strokeWidth: size >= 44 ? 1.9 : 1.7,
      ),
    );
  }
}

/// Animated 4-bar audio equalizer for active room voice participants.
class SpeakingWaveBars extends StatefulWidget {
  const SpeakingWaveBars({
    super.key,
    this.active = true,
    this.level = 0.7,
    this.color,
    this.height = 14.0,
    this.barWidth = 2.5,
    this.gap = 2.0,
  });

  final bool active;
  final double level;
  final Color? color;
  final double height;
  final double barWidth;
  final double gap;

  @override
  State<SpeakingWaveBars> createState() => _SpeakingWaveBarsState();
}

class _SpeakingWaveBarsState extends State<SpeakingWaveBars>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 700),
    );
    if (widget.active) {
      _controller.repeat();
    }
  }

  @override
  void didUpdateWidget(covariant SpeakingWaveBars oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.active && !_controller.isAnimating) {
      _controller.repeat();
    } else if (!widget.active && _controller.isAnimating) {
      _controller.stop();
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    final barColor = widget.color ?? p.speaking;
    final clampedLevel = widget.level.clamp(0.25, 1.0);
    const phases = <double>[0.0, 1.4, 2.7, 4.1];

    return AnimatedBuilder(
      animation: _controller,
      builder: (context, _) {
        final t = _controller.value * 2 * math.pi;
        return SizedBox(
          height: widget.height,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.center,
            children: List<Widget>.generate(4, (i) {
              final wave = widget.active
                  ? (0.28 + 0.72 * ((math.sin(t + phases[i]) + 1) / 2) * clampedLevel)
                  : 0.22;
              return Padding(
                padding: EdgeInsets.only(right: i == 3 ? 0 : widget.gap),
                child: Container(
                  width: widget.barWidth,
                  height: (widget.height * wave).clamp(3.0, widget.height),
                  decoration: BoxDecoration(
                    color: widget.active ? barColor : barColor.withValues(alpha: 0.35),
                    borderRadius: NdRadii.pillBorder,
                  ),
                ),
              );
            }),
          ),
        );
      },
    );
  }
}

/// Member avatar with an animated green speaking pulse ring and support for
/// base64 photo data URIs or deterministic vector fallback badge.
class SpeakingAvatarPulse extends StatefulWidget {
  const SpeakingAvatarPulse({
    super.key,
    required this.name,
    this.avatarData,
    this.speaking = false,
    this.size = 36.0,
    this.isHost = false,
  });

  final String name;
  final String? avatarData;
  final bool speaking;
  final double size;
  final bool isHost;

  @override
  State<SpeakingAvatarPulse> createState() => _SpeakingAvatarPulseState();
}

class _SpeakingAvatarPulseState extends State<SpeakingAvatarPulse>
    with SingleTickerProviderStateMixin {
  late final AnimationController _pulse;
  Uint8List? _decodedBytes;

  @override
  void initState() {
    super.initState();
    _pulse = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1100),
    );
    _decodeAvatar();
    if (widget.speaking) {
      _pulse.repeat(reverse: true);
    }
  }

  @override
  void didUpdateWidget(covariant SpeakingAvatarPulse oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.avatarData != widget.avatarData) {
      _decodeAvatar();
    }
    if (widget.speaking && !_pulse.isAnimating) {
      _pulse.repeat(reverse: true);
    } else if (!widget.speaking && _pulse.isAnimating) {
      _pulse.stop();
      _pulse.value = 0;
    }
  }

  void _decodeAvatar() {
    final raw = (widget.avatarData ?? '').trim();
    if (raw.isEmpty) {
      _decodedBytes = null;
      return;
    }
    try {
      final commaIdx = raw.indexOf(',');
      final b64 = raw.startsWith('data:image/') && commaIdx >= 0
          ? raw.substring(commaIdx + 1)
          : (raw.length > 64 && !raw.contains(' ') ? raw : '');
      _decodedBytes = b64.isEmpty ? null : base64Decode(b64);
    } catch (_) {
      _decodedBytes = null;
    }
  }

  @override
  void dispose() {
    _pulse.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    final bg = p.avatarColorFor(widget.name);
    final fg = p.avatarForegroundFor(widget.name);

    return AnimatedBuilder(
      animation: _pulse,
      builder: (context, child) {
        final ringAlpha = widget.speaking ? (0.35 + 0.55 * _pulse.value) : 0.0;
        final spread = widget.speaking ? (1.5 + 2.5 * _pulse.value) : 0.0;
        return Container(
          width: widget.size,
          height: widget.size,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            border: Border.all(
              color: widget.speaking ? p.speaking : p.border,
              width: widget.speaking ? 2.0 : 1.0,
            ),
            boxShadow: widget.speaking
                ? <BoxShadow>[
                    BoxShadow(
                      color: p.speaking.withValues(alpha: ringAlpha),
                      blurRadius: 8,
                      spreadRadius: spread,
                    ),
                  ]
                : null,
          ),
          child: child,
        );
      },
      child: ClipOval(
        child: _decodedBytes != null
            ? Image.memory(
                _decodedBytes!,
                width: widget.size,
                height: widget.size,
                fit: BoxFit.cover,
                errorBuilder: (_, __, ___) => _fallbackGlyph(bg, fg),
              )
            : _fallbackGlyph(bg, fg),
      ),
    );
  }

  Widget _fallbackGlyph(Color bg, Color fg) {
    return ColoredBox(
      color: bg.withValues(alpha: 0.22),
      child: Center(
        child: NdIcon(
          widget.isHost ? NdIconData.crown : NdIconData.user,
          size: widget.size * 0.48,
          color: fg,
        ),
      ),
    );
  }
}

/// Clean bordered desktop dialog wrapper with compact title bar, scrollable body,
/// and aligned footer actions.
class NdDialog extends StatelessWidget {
  const NdDialog({
    super.key,
    required this.title,
    required this.body,
    this.subtitle,
    this.icon,
    this.actions = const <Widget>[],
    this.maxWidth = 480.0,
    this.maxHeight = 620.0,
    this.showCloseButton = true,
    this.onClose,
  });

  final String title;
  final String? subtitle;
  final NdIconData? icon;
  final Widget body;
  final List<Widget> actions;
  final double maxWidth;
  final double maxHeight;
  final bool showCloseButton;
  final VoidCallback? onClose;

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    return Dialog(
      backgroundColor: p.modalBg,
      surfaceTintColor: Colors.transparent,
      insetPadding: const EdgeInsets.symmetric(horizontal: 24, vertical: 24),
      shape: RoundedRectangleBorder(
        borderRadius: NdRadii.modalBorder,
        side: BorderSide(color: p.border, width: 1),
      ),
      child: ConstrainedBox(
        constraints: BoxConstraints(maxWidth: maxWidth, maxHeight: maxHeight),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 14, 12, 12),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.center,
                children: [
                  if (icon != null) ...[
                    NdIcon(icon!, size: 17, color: p.accent),
                    const SizedBox(width: 8),
                  ],
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          title,
                          style: NdTextStyles.ui(
                            fontSize: 14.5,
                            fontWeight: FontWeight.w600,
                            color: p.textPrimary,
                          ),
                        ),
                        if (subtitle != null && subtitle!.isNotEmpty) ...[
                          const SizedBox(height: 2),
                          Text(
                            subtitle!,
                            style: NdTextStyles.ui(
                              fontSize: 12,
                              color: p.textSecondary,
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                  if (showCloseButton)
                    NdButton(
                      icon: NdIconData.close,
                      variant: NdButtonVariant.iconOnly,
                      size: NdButtonSize.small,
                      onPressed: onClose ?? () => Navigator.of(context).maybePop(),
                    ),
                ],
              ),
            ),
            Divider(height: 1, thickness: 1, color: p.divider),
            Flexible(
              child: SingleChildScrollView(
                padding: const EdgeInsets.all(16),
                child: body,
              ),
            ),
            if (actions.isNotEmpty) ...[
              Divider(height: 1, thickness: 1, color: p.divider),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.end,
                  children: [
                    for (var i = 0; i < actions.length; i++) ...[
                      if (i > 0) const SizedBox(width: 8),
                      actions[i],
                    ],
                  ],
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// Centered empty state with crisp vector icon, title, subtitle, and optional actions.
class NdEmptyState extends StatelessWidget {
  const NdEmptyState({
    super.key,
    required this.icon,
    required this.title,
    this.subtitle,
    this.actions = const <Widget>[],
  });

  final NdIconData icon;
  final String title;
  final String? subtitle;
  final List<Widget> actions;

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 380),
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 48,
                height: 48,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: p.segmentedBg,
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: p.border, width: 1),
                ),
                child: NdIcon(icon, size: 22, color: p.textSecondary),
              ),
              const SizedBox(height: 14),
              Text(
                title,
                textAlign: TextAlign.center,
                style: NdTextStyles.ui(
                  fontSize: 15,
                  fontWeight: FontWeight.w600,
                  color: p.textPrimary,
                ),
              ),
              if (subtitle != null && subtitle!.isNotEmpty) ...[
                const SizedBox(height: 6),
                Text(
                  subtitle!,
                  textAlign: TextAlign.center,
                  style: NdTextStyles.ui(
                    fontSize: 12.5,
                    color: p.textSecondary,
                    height: 1.45,
                  ),
                ),
              ],
              if (actions.isNotEmpty) ...[
                const SizedBox(height: 16),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  alignment: WrapAlignment.center,
                  children: actions,
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}
