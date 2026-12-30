import 'dart:async';
import 'dart:io' show Platform;

import 'package:flutter/foundation.dart' show kIsWeb;
// ignore: deprecated_member_use
import 'package:flutter/material.dart';

import '../icons/nd_icons.dart';
import '../theme/nd_colors.dart';
import '../theme/nd_theme.dart';

/// Visual variants for [NdButton].
enum NdButtonVariant {
  primary,
  secondary,
  ghost,
  danger,
  iconOnly,
}

/// Compact desktop button sizes (regular 28px, small 24px).
enum NdButtonSize {
  regular,
  small,
}

/// Crisp desktop button with immediate tactile press scale and zero Material splash bloat.
class NdButton extends StatefulWidget {
  const NdButton({
    super.key,
    this.label,
    this.icon,
    this.trailingIcon,
    this.onPressed,
    this.variant = NdButtonVariant.secondary,
    this.size = NdButtonSize.regular,
    this.loading = false,
    this.expand = false,
    this.tooltip,
    this.accentColor,
  });

  final String? label;
  final NdIconData? icon;
  final NdIconData? trailingIcon;
  final VoidCallback? onPressed;
  final NdButtonVariant variant;
  final NdButtonSize size;
  final bool loading;
  final bool expand;
  final String? tooltip;
  final Color? accentColor;

  @override
  State<NdButton> createState() => _NdButtonState();
}

class _NdButtonState extends State<NdButton> {
  bool _hovered = false;
  bool _pressed = false;

  bool get _enabled => widget.onPressed != null && !widget.loading;

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    final height = widget.size == NdButtonSize.regular ? 28.0 : 24.0;
    final isIconOnly =
        widget.variant == NdButtonVariant.iconOnly || (widget.label == null || widget.label!.isEmpty);
    final iconSize = widget.size == NdButtonSize.regular ? 14.0 : 13.0;
    final fontSize = widget.size == NdButtonSize.regular ? 12.5 : 11.5;

    final (Color bg, Color bd, Color fg) = _resolveColors(p);

    final Widget content = Row(
      mainAxisSize: widget.expand ? MainAxisSize.max : MainAxisSize.min,
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        if (widget.loading) ...[
          SizedBox(
            width: 12,
            height: 12,
            child: CircularProgressIndicator(
              strokeWidth: 1.8,
              valueColor: AlwaysStoppedAnimation<Color>(fg),
            ),
          ),
          if (!isIconOnly) const SizedBox(width: 6),
        ] else if (widget.icon != null) ...[
          NdIcon(widget.icon!, size: iconSize, color: fg),
          if (!isIconOnly) const SizedBox(width: 6),
        ],
        if (!isIconOnly)
          Flexible(
            child: Text(
              widget.label!,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: NdTextStyles.ui(
                fontSize: fontSize,
                fontWeight: widget.variant == NdButtonVariant.primary
                    ? FontWeight.w600
                    : FontWeight.w500,
                color: fg,
                height: 1.1,
              ),
            ),
          ),
        if (!widget.loading && widget.trailingIcon != null && !isIconOnly) ...[
          const SizedBox(width: 5),
          NdIcon(widget.trailingIcon!, size: iconSize - 1, color: fg),
        ],
      ],
    );

    Widget button = AnimatedScale(
      scale: _pressed && _enabled ? 0.97 : 1.0,
      duration: const Duration(milliseconds: 70),
      curve: Curves.easeOut,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 100),
        curve: Curves.easeOut,
        height: height,
        width: isIconOnly ? height : (widget.expand ? double.infinity : null),
        padding: isIconOnly
            ? EdgeInsets.zero
            : EdgeInsets.symmetric(horizontal: widget.size == NdButtonSize.regular ? 10 : 8),
        alignment: (isIconOnly || widget.expand) ? Alignment.center : null,
        decoration: BoxDecoration(
          color: bg,
          borderRadius: NdRadii.buttonBorder,
          border: Border.all(color: bd, width: 1),
        ),
        child: (isIconOnly || widget.expand)
            ? content
            : Center(widthFactor: 1.0, child: content),
      ),
    );

    button = Opacity(
      opacity: _enabled ? 1.0 : (widget.loading ? 0.82 : 0.45),
      child: MouseRegion(
        cursor: _enabled ? SystemMouseCursors.click : SystemMouseCursors.basic,
        onEnter: (_) => setState(() => _hovered = true),
        onExit: (_) => setState(() {
          _hovered = false;
          _pressed = false;
        }),
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTapDown: _enabled ? (_) => setState(() => _pressed = true) : null,
          onTapUp: _enabled ? (_) => setState(() => _pressed = false) : null,
          onTapCancel: () => setState(() => _pressed = false),
          onTap: _enabled ? widget.onPressed : null,
          child: Semantics(
            button: true,
            enabled: _enabled,
            label: widget.tooltip ?? widget.label,
            child: (!kIsWeb && (Platform.isIOS || Platform.isAndroid))
                ? ConstrainedBox(
                    constraints: const BoxConstraints(minWidth: 38, minHeight: 38),
                    child: Center(widthFactor: 1.0, heightFactor: 1.0, child: button),
                  )
                : button,
          ),
        ),
      ),
    );

    if (widget.tooltip != null && widget.tooltip!.isNotEmpty) {
      return Tooltip(message: widget.tooltip!, child: button);
    }
    return button;
  }

  (Color, Color, Color) _resolveColors(NdPalette p) {
    final accent = widget.accentColor ?? p.accent;
    switch (widget.variant) {
      case NdButtonVariant.primary:
        final bg = _hovered && _enabled
            ? (widget.accentColor != null
                ? Color.alphaBlend(Colors.white.withValues(alpha: 0.08), accent)
                : p.accentHover)
            : accent;
        return (bg, Colors.transparent, Colors.white);

      case NdButtonVariant.secondary:
        final bg = _hovered && _enabled ? p.cardHover : p.cardBg;
        return (bg, p.border, p.textPrimary);

      case NdButtonVariant.ghost:
        final bg = _hovered && _enabled
            ? (p.isDark
                ? Colors.white.withValues(alpha: 0.07)
                : Colors.black.withValues(alpha: 0.055))
            : Colors.transparent;
        return (bg, Colors.transparent, p.textPrimary);

      case NdButtonVariant.danger:
        final bg = _hovered && _enabled
            ? p.critical.withValues(alpha: p.isDark ? 0.24 : 0.16)
            : p.critical.withValues(alpha: p.isDark ? 0.14 : 0.09);
        final bd = p.critical.withValues(alpha: p.isDark ? 0.42 : 0.30);
        return (bg, bd, p.critical);

      case NdButtonVariant.iconOnly:
        final bg = _hovered && _enabled
            ? (p.isDark
                ? Colors.white.withValues(alpha: 0.08)
                : Colors.black.withValues(alpha: 0.06))
            : Colors.transparent;
        return (bg, Colors.transparent, _hovered && _enabled ? p.textPrimary : p.textSecondary);
    }
  }
}

/// Async action button that automatically disables itself and renders an inline
/// 12px spinner while [onPressed] is running, preventing double-clicks.
class NdAsyncButton extends StatefulWidget {
  const NdAsyncButton({
    super.key,
    this.label,
    this.busyLabel,
    this.icon,
    this.trailingIcon,
    required this.onPressed,
    this.variant = NdButtonVariant.secondary,
    this.size = NdButtonSize.regular,
    this.expand = false,
    this.tooltip,
    this.accentColor,
    this.enabled = true,
  });

  final String? label;
  final String? busyLabel;
  final NdIconData? icon;
  final NdIconData? trailingIcon;
  final Future<void> Function()? onPressed;
  final NdButtonVariant variant;
  final NdButtonSize size;
  final bool expand;
  final String? tooltip;
  final Color? accentColor;
  final bool enabled;

  @override
  State<NdAsyncButton> createState() => _NdAsyncButtonState();
}

class _NdAsyncButtonState extends State<NdAsyncButton> {
  bool _busy = false;

  Future<void> _handleTap() async {
    final cb = widget.onPressed;
    if (_busy || !widget.enabled || cb == null) return;
    setState(() => _busy = true);
    try {
      await cb();
    } finally {
      if (mounted) {
        setState(() => _busy = false);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return NdButton(
      label: _busy ? (widget.busyLabel ?? widget.label) : widget.label,
      icon: widget.icon,
      trailingIcon: widget.trailingIcon,
      variant: widget.variant,
      size: widget.size,
      loading: _busy,
      expand: widget.expand,
      tooltip: widget.tooltip,
      accentColor: widget.accentColor,
      onPressed: widget.enabled && widget.onPressed != null && !_busy ? _handleTap : null,
    );
  }
}

/// Fire-and-forget button that provides a brief tactile busy pulse (e.g. copy,
/// launch terminal, open explorer) so the user gets immediate confirmation.
class NdBriefBusyButton extends StatefulWidget {
  const NdBriefBusyButton({
    super.key,
    this.label,
    this.feedbackLabel,
    this.icon,
    this.feedbackIcon = NdIconData.check,
    required this.onPressed,
    this.variant = NdButtonVariant.secondary,
    this.size = NdButtonSize.regular,
    this.pulseDuration = const Duration(milliseconds: 900),
    this.expand = false,
    this.tooltip,
  });

  final String? label;
  final String? feedbackLabel;
  final NdIconData? icon;
  final NdIconData feedbackIcon;
  final VoidCallback? onPressed;
  final NdButtonVariant variant;
  final NdButtonSize size;
  final Duration pulseDuration;
  final bool expand;
  final String? tooltip;

  @override
  State<NdBriefBusyButton> createState() => _NdBriefBusyButtonState();
}

class _NdBriefBusyButtonState extends State<NdBriefBusyButton> {
  bool _pulsing = false;
  Timer? _timer;

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  void _handleTap() {
    final cb = widget.onPressed;
    if (cb == null) return;
    cb();
    _timer?.cancel();
    setState(() => _pulsing = true);
    _timer = Timer(widget.pulseDuration, () {
      if (mounted) setState(() => _pulsing = false);
    });
  }

  @override
  Widget build(BuildContext context) {
    return NdButton(
      label: _pulsing ? (widget.feedbackLabel ?? widget.label) : widget.label,
      icon: _pulsing ? widget.feedbackIcon : widget.icon,
      variant: widget.variant,
      size: widget.size,
      expand: widget.expand,
      tooltip: widget.tooltip,
      onPressed: widget.onPressed != null ? _handleTap : null,
    );
  }
}
