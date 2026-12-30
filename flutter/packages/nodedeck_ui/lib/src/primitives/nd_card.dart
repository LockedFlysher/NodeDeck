// ignore: deprecated_member_use
import 'package:flutter/material.dart';

import '../theme/nd_colors.dart';
import '../theme/nd_theme.dart';

/// Clean bordered desktop surface with 8px radius and optional interactive hover state.
class NdCard extends StatefulWidget {
  const NdCard({
    super.key,
    required this.child,
    this.padding = const EdgeInsets.all(14),
    this.margin,
    this.backgroundColor,
    this.borderColor,
    this.borderRadius = NdRadii.card,
    this.interactive = false,
    this.onTap,
    this.onSecondaryTapDown,
  });

  final Widget child;
  final EdgeInsetsGeometry padding;
  final EdgeInsetsGeometry? margin;
  final Color? backgroundColor;
  final Color? borderColor;
  final double borderRadius;
  final bool interactive;
  final VoidCallback? onTap;
  final GestureTapDownCallback? onSecondaryTapDown;

  @override
  State<NdCard> createState() => _NdCardState();
}

class _NdCardState extends State<NdCard> {
  bool _hovered = false;
  bool _pressed = false;

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    final canHover = widget.interactive || widget.onTap != null;
    final bg = (_hovered || _pressed) && canHover
        ? p.cardHover
        : (widget.backgroundColor ?? p.cardBg);
    final border = widget.borderColor ?? p.border;

    Widget surface = AnimatedContainer(
      duration: const Duration(milliseconds: 110),
      curve: Curves.easeOut,
      margin: widget.margin,
      padding: widget.padding,
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(widget.borderRadius),
        border: Border.all(color: border, width: 1),
      ),
      child: widget.child,
    );

    if (canHover || widget.onSecondaryTapDown != null) {
      surface = MouseRegion(
        cursor: widget.onTap != null ? SystemMouseCursors.click : MouseCursor.defer,
        onEnter: (_) => setState(() => _hovered = true),
        onExit: (_) => setState(() {
          _hovered = false;
          _pressed = false;
        }),
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTapDown: canHover ? (_) => setState(() => _pressed = true) : null,
          onTapUp: canHover ? (_) => setState(() => _pressed = false) : null,
          onTapCancel: () => setState(() => _pressed = false),
          onTap: widget.onTap,
          onSecondaryTapDown: widget.onSecondaryTapDown,
          child: surface,
        ),
      );
    }

    return surface;
  }
}

/// Compact section header with title, optional subtle detail label, and trailing action.
class NdSectionHeader extends StatelessWidget {
  const NdSectionHeader({
    super.key,
    required this.title,
    this.detail,
    this.leading,
    this.trailing,
    this.padding = const EdgeInsets.only(bottom: 10),
  });

  final String title;
  final String? detail;
  final Widget? leading;
  final Widget? trailing;
  final EdgeInsetsGeometry padding;

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    final titleRow = Row(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        if (leading != null) ...[
          leading!,
          const SizedBox(width: 6),
        ],
        Flexible(
          child: Text(
            title,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: NdTextStyles.ui(
              fontSize: 13,
              fontWeight: FontWeight.w600,
              color: p.textPrimary,
            ),
          ),
        ),
        if (detail != null && detail!.isNotEmpty) ...[
          const SizedBox(width: 8),
          Flexible(
            child: Text(
              detail!,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: NdTextStyles.ui(
                fontSize: 11.5,
                color: p.textTertiary,
              ),
            ),
          ),
        ],
      ],
    );

    return Padding(
      padding: padding,
      child: trailing == null
          ? titleRow
          : Wrap(
              spacing: 10,
              runSpacing: 8,
              alignment: WrapAlignment.spaceBetween,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                titleRow,
                trailing!,
              ],
            ),
    );
  }
}
