// ignore: deprecated_member_use
import 'package:flutter/material.dart';

import '../theme/nd_colors.dart';

/// Desktop resizable horizontal split pane with a 1px hairline divider and drag
/// handle, automatically collapsing into a compact overlay drawer below
/// [compactBreakpoint] (760px by default).
class NdSplitView extends StatefulWidget {
  const NdSplitView({
    super.key,
    required this.sidebar,
    required this.detail,
    this.initialSidebarWidth = 272.0,
    this.minSidebarWidth = 220.0,
    this.maxSidebarWidth = 420.0,
    this.compactBreakpoint = 760.0,
    this.compactSidebarOpen = false,
    this.onCompactSidebarOpenChanged,
    this.onSidebarWidthChanged,
  });

  final Widget sidebar;
  final Widget detail;
  final double initialSidebarWidth;
  final double minSidebarWidth;
  final double maxSidebarWidth;
  final double compactBreakpoint;
  final bool compactSidebarOpen;
  final ValueChanged<bool>? onCompactSidebarOpenChanged;
  final ValueChanged<double>? onSidebarWidthChanged;

  @override
  State<NdSplitView> createState() => _NdSplitViewState();
}

class _NdSplitViewState extends State<NdSplitView> {
  late double _sidebarWidth;
  bool _dragging = false;
  bool _hoveringDivider = false;

  @override
  void initState() {
    super.initState();
    _sidebarWidth = widget.initialSidebarWidth.clamp(
      widget.minSidebarWidth,
      widget.maxSidebarWidth,
    );
  }

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    return LayoutBuilder(
      builder: (context, constraints) {
        final isCompact = constraints.maxWidth < widget.compactBreakpoint;
        if (isCompact) {
          final drawerWidth =
              (_sidebarWidth).clamp(240.0, (constraints.maxWidth * 0.84).clamp(240.0, 360.0));
          return Stack(
            children: [
              Positioned.fill(child: widget.detail),
              if (widget.compactSidebarOpen) ...[
                Positioned.fill(
                  child: GestureDetector(
                    onTap: () => widget.onCompactSidebarOpenChanged?.call(false),
                    child: ColoredBox(
                      color: Colors.black.withValues(alpha: p.isDark ? 0.55 : 0.28),
                    ),
                  ),
                ),
                Positioned(
                  left: 0,
                  top: 0,
                  bottom: 0,
                  width: drawerWidth,
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      color: p.sidebarBg,
                      border: Border(right: BorderSide(color: p.divider, width: 1)),
                      boxShadow: <BoxShadow>[
                        BoxShadow(
                          color: Colors.black.withValues(alpha: 0.28),
                          blurRadius: 20,
                          offset: const Offset(4, 0),
                        ),
                      ],
                    ),
                    child: widget.sidebar,
                  ),
                ),
              ],
            ],
          );
        }

        final maxAllowed = (constraints.maxWidth - 360.0)
            .clamp(widget.minSidebarWidth, widget.maxSidebarWidth);
        final effectiveWidth = _sidebarWidth.clamp(widget.minSidebarWidth, maxAllowed);

        return Row(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SizedBox(
              width: effectiveWidth,
              child: ColoredBox(
                color: p.sidebarBg,
                child: widget.sidebar,
              ),
            ),
            MouseRegion(
              cursor: SystemMouseCursors.resizeColumn,
              onEnter: (_) => setState(() => _hoveringDivider = true),
              onExit: (_) => setState(() => _hoveringDivider = false),
              child: GestureDetector(
                behavior: HitTestBehavior.translucent,
                onHorizontalDragStart: (_) => setState(() => _dragging = true),
                onHorizontalDragEnd: (_) => setState(() => _dragging = false),
                onHorizontalDragCancel: () => setState(() => _dragging = false),
                onHorizontalDragUpdate: (details) {
                  final next = (_sidebarWidth + details.delta.dx)
                      .clamp(widget.minSidebarWidth, maxAllowed);
                  if (next != _sidebarWidth) {
                    setState(() => _sidebarWidth = next);
                    widget.onSidebarWidthChanged?.call(next);
                  }
                },
                child: SizedBox(
                  width: 5,
                  child: Center(
                    child: AnimatedContainer(
                      duration: const Duration(milliseconds: 100),
                      width: (_dragging || _hoveringDivider) ? 2 : 1,
                      color: (_dragging || _hoveringDivider)
                          ? p.accent.withValues(alpha: 0.65)
                          : p.divider,
                    ),
                  ),
                ),
              ),
            ),
            Expanded(
              child: ColoredBox(
                color: p.windowBg,
                child: widget.detail,
              ),
            ),
          ],
        );
      },
    );
  }
}
