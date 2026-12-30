// ignore: deprecated_member_use
import 'package:flutter/material.dart';

import '../icons/nd_icons.dart';
import '../theme/nd_colors.dart';
import '../theme/nd_theme.dart';

/// Semantic tone presets for [NdBadge].
enum NdBadgeTone {
  neutral,
  accent,
  cloud,
  ssh,
  online,
  warning,
  critical,
}

/// Stadium pill badge with subtle tinted background, hairline border, and crisp label.
class NdBadge extends StatelessWidget {
  const NdBadge({
    super.key,
    required this.label,
    this.tone = NdBadgeTone.neutral,
    this.color,
    this.textColor,
    this.icon,
    this.compact = false,
    this.mono = false,
    this.tooltip,
  });

  final String label;
  final NdBadgeTone tone;
  final Color? color;
  final Color? textColor;
  final NdIconData? icon;
  final bool compact;
  final bool mono;
  final String? tooltip;

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    final (Color bg, Color bd, Color fg) = _resolveColors(p);

    final Widget pill = Container(
      padding: EdgeInsets.symmetric(
        horizontal: compact ? 6 : 8,
        vertical: compact ? 2 : 3,
      ),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: NdRadii.pillBorder,
        border: Border.all(color: bd, width: 1),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (icon != null) ...[
            NdIcon(icon!, size: compact ? 10 : 12, color: fg, strokeWidth: 1.8),
            SizedBox(width: compact ? 3 : 4),
          ],
          Flexible(
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: mono
                  ? NdTextStyles.mono(
                      fontSize: compact ? 10 : 11,
                      fontWeight: FontWeight.w600,
                      color: fg,
                      height: 1.1,
                    )
                  : NdTextStyles.ui(
                      fontSize: compact ? 10 : 11,
                      fontWeight: FontWeight.w600,
                      color: fg,
                      height: 1.1,
                    ),
            ),
          ),
        ],
      ),
    );

    if (tooltip != null && tooltip!.isNotEmpty) {
      return Tooltip(message: tooltip!, child: pill);
    }
    return pill;
  }

  (Color, Color, Color) _resolveColors(NdPalette p) {
    if (color != null) {
      final fg = textColor ?? color!;
      return (
        color!.withValues(alpha: p.isDark ? 0.16 : 0.12),
        color!.withValues(alpha: p.isDark ? 0.34 : 0.28),
        fg,
      );
    }
    switch (tone) {
      case NdBadgeTone.neutral:
        return (
          p.segmentedBg,
          p.border,
          textColor ?? p.textSecondary,
        );
      case NdBadgeTone.accent:
        return (
          p.accent.withValues(alpha: p.isDark ? 0.20 : 0.12),
          p.accent.withValues(alpha: p.isDark ? 0.40 : 0.28),
          textColor ?? p.accent,
        );
      case NdBadgeTone.cloud:
        return (
          p.cloud.withValues(alpha: p.isDark ? 0.16 : 0.11),
          p.cloud.withValues(alpha: p.isDark ? 0.34 : 0.26),
          textColor ?? p.cloudText,
        );
      case NdBadgeTone.ssh:
        return (
          p.ssh.withValues(alpha: p.isDark ? 0.16 : 0.12),
          p.ssh.withValues(alpha: p.isDark ? 0.34 : 0.28),
          textColor ?? p.sshText,
        );
      case NdBadgeTone.online:
        return (
          p.online.withValues(alpha: p.isDark ? 0.18 : 0.12),
          p.online.withValues(alpha: p.isDark ? 0.38 : 0.28),
          textColor ?? p.online,
        );
      case NdBadgeTone.warning:
        return (
          p.warning.withValues(alpha: p.isDark ? 0.18 : 0.12),
          p.warning.withValues(alpha: p.isDark ? 0.38 : 0.28),
          textColor ?? p.warning,
        );
      case NdBadgeTone.critical:
        return (
          p.critical.withValues(alpha: p.isDark ? 0.18 : 0.12),
          p.critical.withValues(alpha: p.isDark ? 0.38 : 0.28),
          textColor ?? p.critical,
        );
    }
  }
}

/// Visual status indicator states for [NdStatusDot].
enum NdStatusKind { online, offline, checking, warning }

/// Crisp status dot for hosts, local service, and mesh peers.
class NdStatusDot extends StatelessWidget {
  const NdStatusDot({
    super.key,
    required this.status,
    this.size = 7.0,
    this.glow = false,
  });

  final NdStatusKind status;
  final double size;
  final bool glow;

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    final Color color = switch (status) {
      NdStatusKind.online => p.online,
      NdStatusKind.offline => p.critical,
      NdStatusKind.warning => p.warning,
      NdStatusKind.checking => p.textTertiary,
    };

    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        color: color,
        shape: BoxShape.circle,
        boxShadow: glow && status == NdStatusKind.online
            ? <BoxShadow>[
                BoxShadow(
                  color: color.withValues(alpha: p.isDark ? 0.50 : 0.35),
                  blurRadius: 6,
                  spreadRadius: 1,
                ),
              ]
            : null,
      ),
    );
  }
}

/// Rounded resource meter bar with automatic warning (>=80%) and critical (>=92%) severity color.
class NdMeterBar extends StatelessWidget {
  const NdMeterBar({
    super.key,
    required this.fraction,
    required this.baseColor,
    this.height = 5.0,
    this.applySeverity = true,
  });

  final double fraction;
  final Color baseColor;
  final double height;
  final bool applySeverity;

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    final clamped = fraction.isNaN ? 0.0 : fraction.clamp(0.0, 1.0);
    final fillColor = applySeverity ? p.severityColor(clamped, baseColor) : baseColor;
    final displayFraction = clamped > 0 ? clamped.clamp(0.02, 1.0) : 0.0;
    final trackColor = fillColor.withValues(alpha: p.isDark ? 0.22 : 0.14);

    return ClipRRect(
      borderRadius: NdRadii.pillBorder,
      child: SizedBox(
        height: height,
        width: double.infinity,
        child: ColoredBox(
          color: trackColor,
          child: Align(
            alignment: Alignment.centerLeft,
            child: AnimatedFractionallySizedBox(
              duration: const Duration(milliseconds: 220),
              curve: Curves.easeOutCubic,
              widthFactor: displayFraction,
              child: Container(
                height: height,
                decoration: BoxDecoration(
                  color: fillColor,
                  borderRadius: NdRadii.pillBorder,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Option descriptor for [NdSegmentedBar].
@immutable
class NdSegmentItem<T> {
  const NdSegmentItem({
    required this.value,
    required this.label,
    this.icon,
    this.count,
  });

  final T value;
  final String label;
  final NdIconData? icon;
  final int? count;
}

/// Crisp macOS-style segmented control with equal-width or intrinsic segments.
class NdSegmentedBar<T> extends StatelessWidget {
  const NdSegmentedBar({
    super.key,
    required this.items,
    required this.selected,
    required this.onChanged,
    this.expand = false,
    this.compact = false,
  });

  final List<NdSegmentItem<T>> items;
  final T selected;
  final ValueChanged<T> onChanged;
  final bool expand;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    return Container(
      padding: const EdgeInsets.all(2),
      decoration: BoxDecoration(
        color: p.segmentedBg,
        borderRadius: NdRadii.controlBorder,
        border: Border.all(color: p.divider, width: 1),
      ),
      child: Row(
        mainAxisSize: expand ? MainAxisSize.max : MainAxisSize.min,
        children: items.map((item) {
          final isSelected = item.value == selected;
          final child = _NdSegmentChip(
            item: item,
            selected: isSelected,
            compact: compact,
            onTap: () {
              if (!isSelected) onChanged(item.value);
            },
          );
          return expand ? Expanded(child: child) : child;
        }).toList(growable: false),
      ),
    );
  }
}

class _NdSegmentChip<T> extends StatefulWidget {
  const _NdSegmentChip({
    required this.item,
    required this.selected,
    required this.compact,
    required this.onTap,
  });

  final NdSegmentItem<T> item;
  final bool selected;
  final bool compact;
  final VoidCallback onTap;

  @override
  State<_NdSegmentChip<T>> createState() => _NdSegmentChipState<T>();
}

class _NdSegmentChipState<T> extends State<_NdSegmentChip<T>> {
  bool _hovered = false;
  bool _pressed = false;

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    final fg = widget.selected
        ? p.textPrimary
        : ((_hovered || _pressed) ? p.textPrimary : p.textSecondary);
    final bg = widget.selected
        ? p.cardBg
        : ((_hovered || _pressed)
            ? (p.isDark
                ? Colors.white.withValues(alpha: _pressed ? 0.08 : 0.04)
                : Colors.black.withValues(alpha: _pressed ? 0.06 : 0.03))
            : Colors.transparent);

    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() {
        _hovered = false;
        _pressed = false;
      }),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTapDown: (_) => setState(() => _pressed = true),
        onTapUp: (_) => setState(() => _pressed = false),
        onTapCancel: () => setState(() => _pressed = false),
        onTap: widget.onTap,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 110),
          curve: Curves.easeOut,
          padding: EdgeInsets.symmetric(
            horizontal: widget.compact ? 8 : 10,
            vertical: widget.compact ? 4 : 5,
          ),
          decoration: BoxDecoration(
            color: bg,
            borderRadius: BorderRadius.circular(5),
            border: widget.selected
                ? Border.all(color: p.border, width: 0.8)
                : Border.all(color: Colors.transparent, width: 0.8),
            boxShadow: widget.selected && !p.isDark
                ? <BoxShadow>[
                    BoxShadow(
                      color: Colors.black.withValues(alpha: 0.06),
                      blurRadius: 2,
                      offset: const Offset(0, 1),
                    ),
                  ]
                : null,
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              if (widget.item.icon != null) ...[
                NdIcon(widget.item.icon!, size: widget.compact ? 12 : 13, color: fg),
                const SizedBox(width: 5),
              ],
              Flexible(
                child: Text(
                  widget.item.label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: NdTextStyles.ui(
                    fontSize: widget.compact ? 11.5 : 12,
                    fontWeight: widget.selected ? FontWeight.w600 : FontWeight.w500,
                    color: fg,
                    height: 1.1,
                  ),
                ),
              ),
              if (widget.item.count != null) ...[
                const SizedBox(width: 4),
                Text(
                  '${widget.item.count}',
                  style: NdTextStyles.mono(
                    fontSize: widget.compact ? 10 : 10.5,
                    fontWeight: FontWeight.w600,
                    color: widget.selected ? p.textSecondary : p.textTertiary,
                    height: 1.1,
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}
