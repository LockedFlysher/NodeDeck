import 'dart:math' as math;

// ignore: deprecated_member_use
import 'package:flutter/material.dart';

import '../theme/nd_colors.dart';

/// Complete set of crisp vector icons used across NodeDeck v4.0.
///
/// Drawn purely via Flutter [CustomPainter] on a 24x24 geometric grid with
/// uniform rounded-cap strokes — zero icon-font loading, zero SVG parsing
/// overhead, and zero emoji anywhere in the UI.
enum NdIconData {
  terminal,
  desktop,
  playDisplay,
  display2,
  server,
  cpu,
  cluster,
  phone,
  cloud,
  gamepad,
  assist,
  gear,
  user,
  userCheck,
  plus,
  refresh,
  search,
  pin,
  pinFilled,
  edit,
  trash,
  copy,
  link,
  key,
  lock,
  shield,
  eye,
  eyeOff,
  sliders,
  bolt,
  network,
  gauge,
  transfer,
  sendRight,
  sendLeft,
  folder,
  folderPlus,
  file,
  drive,
  memory,
  wave,
  mic,
  micOff,
  crown,
  users,
  image,
  downloadCircle,
  sun,
  moon,
  themeAuto,
  chevronRight,
  arrowLeft,
  arrowUp,
  home,
  scale,
  heartCode,
  check,
  close,
  moreHorizontal,
  info,
  warning,
  logOut,
  externalLink,
}

/// Renders an [NdIconData] vector glyph at any DPI using pure [CustomPainter].
class NdIcon extends StatelessWidget {
  const NdIcon(
    this.icon, {
    super.key,
    this.size = 16.0,
    this.color,
    this.strokeWidth = 1.8,
    this.semanticLabel,
  });

  final NdIconData icon;
  final double size;
  final Color? color;
  final double strokeWidth;
  final String? semanticLabel;

  @override
  Widget build(BuildContext context) {
    final resolvedColor =
        color ?? IconTheme.of(context).color ?? DefaultTextStyle.of(context).style.color ?? context.nd.textPrimary;

    final painter = RepaintBoundary(
      child: SizedBox(
        width: size,
        height: size,
        child: CustomPaint(
          painter: _NdIconPainter(
            icon: icon,
            color: resolvedColor,
            strokeWidth: strokeWidth,
          ),
        ),
      ),
    );

    if (semanticLabel != null) {
      return Semantics(
        label: semanticLabel,
        child: ExcludeSemantics(child: painter),
      );
    }
    return painter;
  }
}

class _NdIconPainter extends CustomPainter {
  const _NdIconPainter({
    required this.icon,
    required this.color,
    required this.strokeWidth,
  });

  final NdIconData icon;
  final Color color;
  final double strokeWidth;

  @override
  void paint(Canvas canvas, Size size) {
    final side = math.min(size.width, size.height);
    if (side <= 0) return;

    canvas.save();
    final dx = (size.width - side) / 2;
    final dy = (size.height - side) / 2;
    canvas.translate(dx, dy);
    final scale = side / 24.0;
    canvas.scale(scale, scale);

    // Keep stroke visually uniform across desktop sizes (12..28px) while scaling
    // gently for very small (<12px) or very large (>28px) icons.
    final effectiveStroke = (strokeWidth / scale).clamp(1.35, 2.6);

    final stroke = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = effectiveStroke
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round
      ..isAntiAlias = true;

    final fill = Paint()
      ..color = color
      ..style = PaintingStyle.fill
      ..isAntiAlias = true;

    _drawIcon(canvas, stroke, fill);
    canvas.restore();
  }

  void _drawIcon(Canvas canvas, Paint s, Paint f) {
    switch (icon) {
      case NdIconData.terminal:
        canvas.drawRRect(
          RRect.fromRectAndRadius(const Rect.fromLTWH(2.5, 4, 19, 16), const Radius.circular(3)),
          s,
        );
        final chevron = Path()
          ..moveTo(7, 9.5)
          ..lineTo(10.5, 12.5)
          ..lineTo(7, 15.5);
        canvas.drawPath(chevron, s);
        canvas.drawLine(const Offset(12.5, 15.5), const Offset(17, 15.5), s);

      case NdIconData.desktop:
        canvas.drawRRect(
          RRect.fromRectAndRadius(const Rect.fromLTWH(2.5, 3.5, 19, 13), const Radius.circular(2.5)),
          s,
        );
        canvas.drawLine(const Offset(12, 16.5), const Offset(12, 20.5), s);
        canvas.drawLine(const Offset(8, 20.5), const Offset(16, 20.5), s);

      case NdIconData.playDisplay:
        canvas.drawRRect(
          RRect.fromRectAndRadius(const Rect.fromLTWH(2.5, 3.5, 19, 13), const Radius.circular(2.5)),
          s,
        );
        canvas.drawLine(const Offset(12, 16.5), const Offset(12, 20.5), s);
        canvas.drawLine(const Offset(8, 20.5), const Offset(16, 20.5), s);
        final tri = Path()
          ..moveTo(10.2, 7.4)
          ..lineTo(15.2, 10)
          ..lineTo(10.2, 12.6)
          ..close();
        canvas.drawPath(tri, f);

      case NdIconData.display2:
        // Primary monitor (left-back) + secondary monitor (right-front)
        canvas.drawRRect(
          RRect.fromRectAndRadius(const Rect.fromLTWH(2, 4, 13, 9.5), const Radius.circular(2)),
          s,
        );
        canvas.drawLine(const Offset(6.5, 16.5), const Offset(10.5, 16.5), s);
        canvas.drawLine(const Offset(8.5, 13.5), const Offset(8.5, 16.5), s);
        canvas.drawRRect(
          RRect.fromRectAndRadius(const Rect.fromLTWH(10.5, 10, 11.5, 8.5), const Radius.circular(2)),
          s,
        );
        canvas.drawLine(const Offset(14.2, 21), const Offset(18.2, 21), s);
        canvas.drawLine(const Offset(16.2, 18.5), const Offset(16.2, 21), s);

      case NdIconData.server:
        canvas.drawRRect(
          RRect.fromRectAndRadius(const Rect.fromLTWH(3, 3.5, 18, 7), const Radius.circular(2)),
          s,
        );
        canvas.drawRRect(
          RRect.fromRectAndRadius(const Rect.fromLTWH(3, 13.5, 18, 7), const Radius.circular(2)),
          s,
        );
        canvas.drawCircle(const Offset(6.8, 7), 1.0, f);
        canvas.drawCircle(const Offset(6.8, 17), 1.0, f);
        canvas.drawLine(const Offset(11, 7), const Offset(17.5, 7), s);
        canvas.drawLine(const Offset(11, 17), const Offset(17.5, 17), s);

      case NdIconData.cpu:
        canvas.drawRRect(
          RRect.fromRectAndRadius(const Rect.fromLTWH(6, 6, 12, 12), const Radius.circular(2)),
          s,
        );
        canvas.drawRRect(
          RRect.fromRectAndRadius(const Rect.fromLTWH(9.5, 9.5, 5, 5), const Radius.circular(1)),
          s,
        );
        for (final pos in const [9.0, 15.0]) {
          canvas.drawLine(Offset(pos, 2.5), Offset(pos, 6), s);
          canvas.drawLine(Offset(pos, 18), Offset(pos, 21.5), s);
          canvas.drawLine(Offset(2.5, pos), Offset(6, pos), s);
          canvas.drawLine(Offset(18, pos), Offset(21.5, pos), s);
        }

      case NdIconData.cluster:
        // Three interconnected compute nodes
        canvas.drawRRect(
          RRect.fromRectAndRadius(const Rect.fromLTWH(9, 2.5, 6, 5.5), const Radius.circular(1.5)),
          s,
        );
        canvas.drawRRect(
          RRect.fromRectAndRadius(const Rect.fromLTWH(2.5, 15.5, 6, 5.5), const Radius.circular(1.5)),
          s,
        );
        canvas.drawRRect(
          RRect.fromRectAndRadius(const Rect.fromLTWH(15.5, 15.5, 6, 5.5), const Radius.circular(1.5)),
          s,
        );
        canvas.drawLine(const Offset(12, 8), const Offset(12, 12), s);
        canvas.drawLine(const Offset(5.5, 12), const Offset(18.5, 12), s);
        canvas.drawLine(const Offset(5.5, 12), const Offset(5.5, 15.5), s);
        canvas.drawLine(const Offset(18.5, 12), const Offset(18.5, 15.5), s);

      case NdIconData.phone:
        canvas.drawRRect(
          RRect.fromRectAndRadius(const Rect.fromLTWH(6.5, 2.5, 11, 19), const Radius.circular(2.5)),
          s,
        );
        canvas.drawLine(const Offset(10.5, 18.2), const Offset(13.5, 18.2), s);

      case NdIconData.cloud:
        final p = Path()
          ..moveTo(7.2, 18.5)
          ..lineTo(17.5, 18.5)
          ..cubicTo(20.1, 18.5, 21.8, 16.6, 21.8, 14.2)
          ..cubicTo(21.8, 12.0, 20.2, 10.2, 18.1, 10.0)
          ..cubicTo(17.5, 6.9, 14.8, 4.8, 11.6, 4.8)
          ..cubicTo(8.3, 4.8, 5.7, 7.2, 5.3, 10.3)
          ..cubicTo(3.4, 10.8, 2.2, 12.4, 2.2, 14.4)
          ..cubicTo(2.2, 16.7, 4.2, 18.5, 7.2, 18.5)
          ..close();
        canvas.drawPath(p, s);

      case NdIconData.gamepad:
        final body = Path()
          ..moveTo(6.2, 7)
          ..lineTo(17.8, 7)
          ..cubicTo(20.4, 7, 21.8, 9.2, 21.6, 12.2)
          ..lineTo(20.8, 16.6)
          ..cubicTo(20.4, 18.4, 18.7, 19.2, 17.2, 18.1)
          ..lineTo(14.8, 16.2)
          ..lineTo(9.2, 16.2)
          ..lineTo(6.8, 18.1)
          ..cubicTo(5.3, 19.2, 3.6, 18.4, 3.2, 16.6)
          ..lineTo(2.4, 12.2)
          ..cubicTo(2.2, 9.2, 3.6, 7, 6.2, 7)
          ..close();
        canvas.drawPath(body, s);
        canvas.drawLine(const Offset(6.2, 11.5), const Offset(9.8, 11.5), s);
        canvas.drawLine(const Offset(8, 9.7), const Offset(8, 13.3), s);
        canvas.drawCircle(const Offset(15.6, 10.6), 1.0, f);
        canvas.drawCircle(const Offset(17.6, 12.4), 1.0, f);

      case NdIconData.assist:
        // Lifebuoy / remote collaboration ring
        canvas.drawCircle(const Offset(12, 12), 9.2, s);
        canvas.drawCircle(const Offset(12, 12), 4.0, s);
        canvas.drawLine(const Offset(5.5, 5.5), const Offset(9.2, 9.2), s);
        canvas.drawLine(const Offset(14.8, 14.8), const Offset(18.5, 18.5), s);
        canvas.drawLine(const Offset(18.5, 5.5), const Offset(14.8, 9.2), s);
        canvas.drawLine(const Offset(9.2, 14.8), const Offset(5.5, 18.5), s);

      case NdIconData.gear:
        canvas.drawCircle(const Offset(12, 12), 3.2, s);
        const outerR = 9.4;
        const innerR = 7.0;
        const teeth = 8;
        final path = Path();
        for (var i = 0; i < teeth; i++) {
          final a0 = (i * 2 * math.pi / teeth) - 0.17;
          final a1 = (i * 2 * math.pi / teeth) + 0.17;
          final a2 = ((i + 0.5) * 2 * math.pi / teeth) - 0.17;
          final a3 = ((i + 0.5) * 2 * math.pi / teeth) + 0.17;
          final p0 = Offset(12 + outerR * math.cos(a0), 12 + outerR * math.sin(a0));
          final p1 = Offset(12 + outerR * math.cos(a1), 12 + outerR * math.sin(a1));
          final p2 = Offset(12 + innerR * math.cos(a2), 12 + innerR * math.sin(a2));
          final p3 = Offset(12 + innerR * math.cos(a3), 12 + innerR * math.sin(a3));
          if (i == 0) {
            path.moveTo(p0.dx, p0.dy);
          } else {
            path.lineTo(p0.dx, p0.dy);
          }
          path.lineTo(p1.dx, p1.dy);
          path.lineTo(p2.dx, p2.dy);
          path.lineTo(p3.dx, p3.dy);
        }
        path.close();
        canvas.drawPath(path, s);

      case NdIconData.user:
        canvas.drawCircle(const Offset(12, 8), 3.8, s);
        final arc = Path()
          ..moveTo(4.5, 20.5)
          ..cubicTo(4.5, 16.5, 7.6, 14.5, 12, 14.5)
          ..cubicTo(16.4, 14.5, 19.5, 16.5, 19.5, 20.5);
        canvas.drawPath(arc, s);

      case NdIconData.userCheck:
        canvas.drawCircle(const Offset(9.5, 8), 3.6, s);
        final arc = Path()
          ..moveTo(3, 20)
          ..cubicTo(3, 16.5, 5.8, 14.5, 9.5, 14.5)
          ..cubicTo(11.6, 14.5, 13.4, 15.2, 14.6, 16.4);
        canvas.drawPath(arc, s);
        final chk = Path()
          ..moveTo(15.2, 12.2)
          ..lineTo(17.5, 14.6)
          ..lineTo(21.5, 10.2);
        canvas.drawPath(chk, s);

      case NdIconData.plus:
        canvas.drawLine(const Offset(12, 5), const Offset(12, 19), s);
        canvas.drawLine(const Offset(5, 12), const Offset(19, 12), s);

      case NdIconData.refresh:
        // Clockwise 284-degree arc ending at top-right (-36 deg -> 18.07, 7.59)
        // with arrowhead vertex anchored directly on the arc endpoint.
        const r = 7.5;
        const startAngle = 0.22 * math.pi;
        const sweepAngle = 1.58 * math.pi;
        const endAngle = startAngle + sweepAngle; // 1.80*pi == -0.20*pi
        final tipX = 12.0 + r * math.cos(endAngle);
        final tipY = 12.0 + r * math.sin(endAngle);
        final arc1 = Path()
          ..addArc(
            Rect.fromCircle(center: const Offset(12, 12), radius: r),
            startAngle,
            sweepAngle,
          );
        canvas.drawPath(arc1, s);
        final head = Path()
          ..moveTo(tipX, tipY - 4.0)
          ..lineTo(tipX, tipY)
          ..lineTo(tipX - 4.0, tipY);
        canvas.drawPath(head, s);

      case NdIconData.search:
        canvas.drawCircle(const Offset(10.5, 10.5), 6.5, s);
        canvas.drawLine(const Offset(15.4, 15.4), const Offset(20.5, 20.5), s);

      case NdIconData.pin:
        final p = Path()
          ..moveTo(9, 4)
          ..lineTo(15, 4)
          ..lineTo(14.2, 10.5)
          ..lineTo(17.5, 13.5)
          ..lineTo(6.5, 13.5)
          ..lineTo(9.8, 10.5)
          ..close();
        canvas.drawPath(p, s);
        canvas.drawLine(const Offset(12, 13.5), const Offset(12, 20.5), s);

      case NdIconData.pinFilled:
        final p = Path()
          ..moveTo(9, 4)
          ..lineTo(15, 4)
          ..lineTo(14.2, 10.5)
          ..lineTo(17.5, 13.5)
          ..lineTo(6.5, 13.5)
          ..lineTo(9.8, 10.5)
          ..close();
        canvas.drawPath(p, f);
        canvas.drawPath(p, s);
        canvas.drawLine(const Offset(12, 13.5), const Offset(12, 20.5), s);

      case NdIconData.edit:
        final pencil = Path()
          ..moveTo(15.2, 4.2)
          ..lineTo(19.8, 8.8)
          ..lineTo(9.2, 19.4)
          ..lineTo(4.2, 19.8)
          ..lineTo(4.6, 14.8)
          ..close();
        canvas.drawPath(pencil, s);
        canvas.drawLine(const Offset(13.2, 6.2), const Offset(17.8, 10.8), s);

      case NdIconData.trash:
        canvas.drawLine(const Offset(4, 6.5), const Offset(20, 6.5), s);
        canvas.drawRRect(
          RRect.fromRectAndRadius(const Rect.fromLTWH(9, 3.2, 6, 3.3), const Radius.circular(1)),
          s,
        );
        final bin = Path()
          ..moveTo(6, 6.5)
          ..lineTo(7, 19.5)
          ..quadraticBezierTo(7.1, 20.8, 8.5, 20.8)
          ..lineTo(15.5, 20.8)
          ..quadraticBezierTo(16.9, 20.8, 17, 19.5)
          ..lineTo(18, 6.5);
        canvas.drawPath(bin, s);
        canvas.drawLine(const Offset(10, 10.5), const Offset(10, 17), s);
        canvas.drawLine(const Offset(14, 10.5), const Offset(14, 17), s);

      case NdIconData.copy:
        canvas.drawRRect(
          RRect.fromRectAndRadius(const Rect.fromLTWH(8.5, 8.5, 12, 12), const Radius.circular(2)),
          s,
        );
        final back = Path()
          ..moveTo(6, 15.5)
          ..lineTo(5.2, 15.5)
          ..quadraticBezierTo(3.5, 15.5, 3.5, 13.8)
          ..lineTo(3.5, 5.2)
          ..quadraticBezierTo(3.5, 3.5, 5.2, 3.5)
          ..lineTo(13.8, 3.5)
          ..quadraticBezierTo(15.5, 3.5, 15.5, 5.2)
          ..lineTo(15.5, 6);
        canvas.drawPath(back, s);

      case NdIconData.link:
        canvas.save();
        canvas.translate(12, 12);
        canvas.rotate(-math.pi / 4);
        canvas.drawRRect(
          RRect.fromRectAndRadius(const Rect.fromLTWH(-9.5, -3.5, 8.5, 7), const Radius.circular(3.5)),
          s,
        );
        canvas.drawRRect(
          RRect.fromRectAndRadius(const Rect.fromLTWH(1.0, -3.5, 8.5, 7), const Radius.circular(3.5)),
          s,
        );
        canvas.drawLine(const Offset(-3.2, 0), const Offset(3.2, 0), s);
        canvas.restore();

      case NdIconData.key:
        canvas.drawCircle(const Offset(8, 15.5), 4.2, s);
        canvas.drawLine(const Offset(11.1, 12.4), const Offset(19.5, 4.0), s);
        canvas.drawLine(const Offset(16.8, 6.7), const Offset(19.4, 9.3), s);
        canvas.drawLine(const Offset(14.2, 9.3), const Offset(16.4, 11.5), s);

      case NdIconData.lock:
        canvas.drawRRect(
          RRect.fromRectAndRadius(const Rect.fromLTWH(4.5, 10.5, 15, 10), const Radius.circular(2.5)),
          s,
        );
        final shackle = Path()
          ..moveTo(8, 10.5)
          ..lineTo(8, 7.5)
          ..arcToPoint(const Offset(16, 7.5), radius: const Radius.circular(4))
          ..lineTo(16, 10.5);
        canvas.drawPath(shackle, s);
        canvas.drawCircle(const Offset(12, 15.2), 1.3, f);

      case NdIconData.shield:
        final p = Path()
          ..moveTo(12, 2.8)
          ..lineTo(19.5, 5.8)
          ..lineTo(19.5, 11.8)
          ..cubicTo(19.5, 16.5, 16.2, 19.8, 12, 21.3)
          ..cubicTo(7.8, 19.8, 4.5, 16.5, 4.5, 11.8)
          ..lineTo(4.5, 5.8)
          ..close();
        canvas.drawPath(p, s);

      case NdIconData.eye:
        final p = Path()
          ..moveTo(2.5, 12)
          ..cubicTo(5.2, 6.8, 8.8, 5.2, 12, 5.2)
          ..cubicTo(15.2, 5.2, 18.8, 6.8, 21.5, 12)
          ..cubicTo(18.8, 17.2, 15.2, 18.8, 12, 18.8)
          ..cubicTo(8.8, 18.8, 5.2, 17.2, 2.5, 12)
          ..close();
        canvas.drawPath(p, s);
        canvas.drawCircle(const Offset(12, 12), 2.8, s);

      case NdIconData.eyeOff:
        final p = Path()
          ..moveTo(3, 12)
          ..cubicTo(5.4, 7.4, 8.7, 5.6, 12, 5.6)
          ..cubicTo(15.3, 5.6, 18.6, 7.4, 21, 12)
          ..cubicTo(18.6, 16.6, 15.3, 18.4, 12, 18.4)
          ..cubicTo(8.7, 18.4, 5.4, 16.6, 3, 12);
        canvas.drawPath(p, s);
        canvas.drawCircle(const Offset(12, 12), 2.4, s);
        canvas.drawLine(const Offset(3.5, 3.5), const Offset(20.5, 20.5), s);

      case NdIconData.sliders:
        canvas.drawLine(const Offset(3.5, 6.5), const Offset(20.5, 6.5), s);
        canvas.drawLine(const Offset(3.5, 12), const Offset(20.5, 12), s);
        canvas.drawLine(const Offset(3.5, 17.5), const Offset(20.5, 17.5), s);
        canvas.drawCircle(const Offset(8.5, 6.5), 2.1, f);
        canvas.drawCircle(const Offset(15.5, 12), 2.1, f);
        canvas.drawCircle(const Offset(10.5, 17.5), 2.1, f);

      case NdIconData.bolt:
        final p = Path()
          ..moveTo(13.2, 2.5)
          ..lineTo(5.5, 13.2)
          ..lineTo(11.6, 13.2)
          ..lineTo(10.8, 21.5)
          ..lineTo(18.5, 10.8)
          ..lineTo(12.4, 10.8)
          ..close();
        canvas.drawPath(p, s);

      case NdIconData.network:
        canvas.drawCircle(const Offset(12, 12), 8.8, s);
        canvas.drawOval(Rect.fromCenter(center: const Offset(12, 12), width: 8.6, height: 17.6), s);
        canvas.drawLine(const Offset(3.5, 12), const Offset(20.5, 12), s);

      case NdIconData.gauge:
        final arc = Path()
          ..addArc(Rect.fromCircle(center: const Offset(12, 13.5), radius: 8.5), math.pi * 0.82, math.pi * 1.36);
        canvas.drawPath(arc, s);
        canvas.drawLine(const Offset(12, 13.5), const Offset(16.8, 8.8), s);
        canvas.drawCircle(const Offset(12, 13.5), 1.6, f);

      case NdIconData.transfer:
        // Right arrow (top)
        canvas.drawLine(const Offset(4, 8), const Offset(20, 8), s);
        canvas.drawPath(
          Path()
            ..moveTo(15.5, 4.2)
            ..lineTo(20, 8)
            ..lineTo(15.5, 11.8),
          s,
        );
        // Left arrow (bottom)
        canvas.drawLine(const Offset(20, 16), const Offset(4, 16), s);
        canvas.drawPath(
          Path()
            ..moveTo(8.5, 12.2)
            ..lineTo(4, 16)
            ..lineTo(8.5, 19.8),
          s,
        );

      case NdIconData.sendRight:
        canvas.drawLine(const Offset(4, 12), const Offset(19.5, 12), s);
        canvas.drawPath(
          Path()
            ..moveTo(13.8, 6.5)
            ..lineTo(19.5, 12)
            ..lineTo(13.8, 17.5),
          s,
        );

      case NdIconData.sendLeft:
        canvas.drawLine(const Offset(20, 12), const Offset(4.5, 12), s);
        canvas.drawPath(
          Path()
            ..moveTo(10.2, 6.5)
            ..lineTo(4.5, 12)
            ..lineTo(10.2, 17.5),
          s,
        );

      case NdIconData.folder:
        final p = Path()
          ..moveTo(3, 7.2)
          ..quadraticBezierTo(3, 5.2, 5, 5.2)
          ..lineTo(9.4, 5.2)
          ..lineTo(11.4, 7.6)
          ..lineTo(19, 7.6)
          ..quadraticBezierTo(21, 7.6, 21, 9.6)
          ..lineTo(21, 17.5)
          ..quadraticBezierTo(21, 19.5, 19, 19.5)
          ..lineTo(5, 19.5)
          ..quadraticBezierTo(3, 19.5, 3, 17.5)
          ..close();
        canvas.drawPath(p, s);

      case NdIconData.folderPlus:
        final p = Path()
          ..moveTo(3, 7.2)
          ..quadraticBezierTo(3, 5.2, 5, 5.2)
          ..lineTo(9.4, 5.2)
          ..lineTo(11.4, 7.6)
          ..lineTo(19, 7.6)
          ..quadraticBezierTo(21, 7.6, 21, 9.6)
          ..lineTo(21, 17.5)
          ..quadraticBezierTo(21, 19.5, 19, 19.5)
          ..lineTo(5, 19.5)
          ..quadraticBezierTo(3, 19.5, 3, 17.5)
          ..close();
        canvas.drawPath(p, s);
        canvas.drawLine(const Offset(12, 11), const Offset(12, 16.2), s);
        canvas.drawLine(const Offset(9.4, 13.6), const Offset(14.6, 13.6), s);

      case NdIconData.file:
        final p = Path()
          ..moveTo(6, 3.2)
          ..lineTo(14, 3.2)
          ..lineTo(18.5, 7.7)
          ..lineTo(18.5, 19.5)
          ..quadraticBezierTo(18.5, 20.8, 17.2, 20.8)
          ..lineTo(6, 20.8)
          ..quadraticBezierTo(4.7, 20.8, 4.7, 19.5)
          ..lineTo(4.7, 4.5)
          ..quadraticBezierTo(4.7, 3.2, 6, 3.2)
          ..close();
        canvas.drawPath(p, s);
        final fold = Path()
          ..moveTo(13.8, 3.2)
          ..lineTo(13.8, 8)
          ..lineTo(18.5, 8);
        canvas.drawPath(fold, s);

      case NdIconData.drive:
        canvas.drawRRect(
          RRect.fromRectAndRadius(const Rect.fromLTWH(3, 13, 18, 7), const Radius.circular(2.2)),
          s,
        );
        final top = Path()
          ..moveTo(3.4, 14)
          ..lineTo(6.2, 5.6)
          ..quadraticBezierTo(6.6, 4.4, 8, 4.4)
          ..lineTo(16, 4.4)
          ..quadraticBezierTo(17.4, 4.4, 17.8, 5.6)
          ..lineTo(20.6, 14);
        canvas.drawPath(top, s);
        canvas.drawCircle(const Offset(16.8, 16.5), 1.1, f);
        canvas.drawLine(const Offset(6.5, 16.5), const Offset(11.5, 16.5), s);

      case NdIconData.memory:
        canvas.drawRRect(
          RRect.fromRectAndRadius(const Rect.fromLTWH(2.5, 6.5, 19, 10), const Radius.circular(2)),
          s,
        );
        canvas.drawRRect(
          RRect.fromRectAndRadius(const Rect.fromLTWH(6, 9.5, 3.5, 4), const Radius.circular(0.6)),
          s,
        );
        canvas.drawRRect(
          RRect.fromRectAndRadius(const Rect.fromLTWH(14.5, 9.5, 3.5, 4), const Radius.circular(0.6)),
          s,
        );
        for (final x in const [6.0, 9.5, 14.5, 18.0]) {
          canvas.drawLine(Offset(x, 16.5), Offset(x, 19.5), s);
        }

      case NdIconData.wave:
        canvas.drawLine(const Offset(4, 10), const Offset(4, 14), s);
        canvas.drawLine(const Offset(8, 6.5), const Offset(8, 17.5), s);
        canvas.drawLine(const Offset(12, 4), const Offset(12, 20), s);
        canvas.drawLine(const Offset(16, 7.5), const Offset(16, 16.5), s);
        canvas.drawLine(const Offset(20, 10), const Offset(20, 14), s);

      case NdIconData.mic:
        canvas.drawRRect(
          RRect.fromRectAndRadius(const Rect.fromLTWH(8.8, 3, 6.4, 10.5), const Radius.circular(3.2)),
          s,
        );
        final cup = Path()
          ..addArc(Rect.fromCenter(center: const Offset(12, 11.2), width: 12.5, height: 11.5), 0, math.pi);
        canvas.drawPath(cup, s);
        canvas.drawLine(const Offset(12, 17), const Offset(12, 21), s);
        canvas.drawLine(const Offset(8.5, 21), const Offset(15.5, 21), s);

      case NdIconData.micOff:
        canvas.drawRRect(
          RRect.fromRectAndRadius(const Rect.fromLTWH(8.8, 3, 6.4, 10.5), const Radius.circular(3.2)),
          s,
        );
        final cup = Path()
          ..addArc(Rect.fromCenter(center: const Offset(12, 11.2), width: 12.5, height: 11.5), 0, math.pi);
        canvas.drawPath(cup, s);
        canvas.drawLine(const Offset(12, 17), const Offset(12, 21), s);
        canvas.drawLine(const Offset(8.5, 21), const Offset(15.5, 21), s);
        canvas.drawLine(const Offset(3.5, 3.5), const Offset(20.5, 20.5), s);

      case NdIconData.crown:
        final p = Path()
          ..moveTo(3.5, 17.5)
          ..lineTo(4.8, 7.5)
          ..lineTo(9.2, 11.5)
          ..lineTo(12, 5.5)
          ..lineTo(14.8, 11.5)
          ..lineTo(19.2, 7.5)
          ..lineTo(20.5, 17.5)
          ..close();
        canvas.drawPath(p, s);
        canvas.drawLine(const Offset(4, 20), const Offset(20, 20), s);

      case NdIconData.users:
        canvas.drawCircle(const Offset(9, 8.2), 3.2, s);
        canvas.drawPath(
          Path()
            ..moveTo(3, 19.5)
            ..cubicTo(3, 16.0, 5.5, 14.2, 9, 14.2)
            ..cubicTo(12.5, 14.2, 15, 16.0, 15, 19.5),
          s,
        );
        canvas.drawCircle(const Offset(16.2, 9.2), 2.5, s);
        canvas.drawPath(
          Path()
            ..moveTo(16.2, 14.5)
            ..cubicTo(19, 14.5, 21, 16.1, 21, 19.2),
          s,
        );

      case NdIconData.image:
        canvas.drawRRect(
          RRect.fromRectAndRadius(const Rect.fromLTWH(3, 4, 18, 16), const Radius.circular(2.5)),
          s,
        );
        canvas.drawCircle(const Offset(8.5, 9), 1.5, f);
        canvas.drawPath(
          Path()
            ..moveTo(4.5, 18.2)
            ..lineTo(10.2, 12.8)
            ..lineTo(13.8, 16.0)
            ..lineTo(16.5, 13.4)
            ..lineTo(19.8, 17.2),
          s,
        );

      case NdIconData.downloadCircle:
        canvas.drawCircle(const Offset(12, 12), 9, s);
        canvas.drawLine(const Offset(12, 7.2), const Offset(12, 15.6), s);
        canvas.drawPath(
          Path()
            ..moveTo(8.5, 12.6)
            ..lineTo(12, 16.2)
            ..lineTo(15.5, 12.6),
          s,
        );

      case NdIconData.sun:
        canvas.drawCircle(const Offset(12, 12), 4.2, s);
        for (var i = 0; i < 8; i++) {
          final a = i * math.pi / 4;
          canvas.drawLine(
            Offset(12 + 7.2 * math.cos(a), 12 + 7.2 * math.sin(a)),
            Offset(12 + 9.4 * math.cos(a), 12 + 9.4 * math.sin(a)),
            s,
          );
        }

      case NdIconData.moon:
        final p = Path()
          ..moveTo(19.5, 14.6)
          ..arcToPoint(const Offset(9.4, 4.5), radius: const Radius.circular(8.2), largeArc: true, clockwise: true)
          ..arcToPoint(const Offset(19.5, 14.6), radius: const Radius.circular(6.5), clockwise: false)
          ..close();
        canvas.drawPath(p, s);

      case NdIconData.themeAuto:
        canvas.drawCircle(const Offset(12, 12), 8.6, s);
        final half = Path()
          ..moveTo(12, 3.4)
          ..arcToPoint(const Offset(12, 20.6), radius: const Radius.circular(8.6), clockwise: true)
          ..close();
        canvas.drawPath(half, f);

      case NdIconData.chevronRight:
        canvas.drawPath(
          Path()
            ..moveTo(9.2, 6.2)
            ..lineTo(15.2, 12)
            ..lineTo(9.2, 17.8),
          s,
        );

      case NdIconData.arrowLeft:
        canvas.drawLine(const Offset(19, 12), const Offset(5, 12), s);
        canvas.drawPath(
          Path()
            ..moveTo(11, 6)
            ..lineTo(5, 12)
            ..lineTo(11, 18),
          s,
        );

      case NdIconData.arrowUp:
        canvas.drawLine(const Offset(12, 19), const Offset(12, 5), s);
        canvas.drawPath(
          Path()
            ..moveTo(6, 11)
            ..lineTo(12, 5)
            ..lineTo(18, 11),
          s,
        );

      case NdIconData.home:
        final p = Path()
          ..moveTo(3.5, 11.2)
          ..lineTo(12, 4)
          ..lineTo(20.5, 11.2)
          ..moveTo(5.8, 9.6)
          ..lineTo(5.8, 19.5)
          ..lineTo(18.2, 19.5)
          ..lineTo(18.2, 9.6);
        canvas.drawPath(p, s);
        canvas.drawRRect(
          RRect.fromRectAndRadius(const Rect.fromLTWH(10, 14, 4, 5.5), const Radius.circular(0.8)),
          s,
        );

      case NdIconData.scale:
        canvas.drawLine(const Offset(12, 4), const Offset(12, 20), s);
        canvas.drawLine(const Offset(7.5, 20), const Offset(16.5, 20), s);
        canvas.drawLine(const Offset(4.5, 7.5), const Offset(19.5, 7.5), s);
        canvas.drawPath(
          Path()
            ..moveTo(5.5, 7.5)
            ..lineTo(3.5, 13.5)
            ..lineTo(8.5, 13.5)
            ..close(),
          s,
        );
        canvas.drawPath(
          Path()
            ..moveTo(18.5, 7.5)
            ..lineTo(15.5, 13.5)
            ..lineTo(20.5, 13.5)
            ..close(),
          s,
        );

      case NdIconData.heartCode:
        final h = Path()
          ..moveTo(12, 20)
          ..cubicTo(6.5, 16.4, 3.2, 12.8, 3.2, 8.8)
          ..cubicTo(3.2, 5.8, 5.4, 4, 8.0, 4)
          ..cubicTo(9.8, 4, 11.2, 4.9, 12, 6.2)
          ..cubicTo(12.8, 4.9, 14.2, 4, 16.0, 4)
          ..cubicTo(18.6, 4, 20.8, 5.8, 20.8, 8.8)
          ..cubicTo(20.8, 12.8, 17.5, 16.4, 12, 20)
          ..close();
        canvas.drawPath(h, s);
        canvas.drawPath(
          Path()
            ..moveTo(10.2, 9.6)
            ..lineTo(8.4, 11.4)
            ..lineTo(10.2, 13.2),
          s,
        );
        canvas.drawPath(
          Path()
            ..moveTo(13.8, 9.6)
            ..lineTo(15.6, 11.4)
            ..lineTo(13.8, 13.2),
          s,
        );

      case NdIconData.check:
        canvas.drawPath(
          Path()
            ..moveTo(4.8, 12.5)
            ..lineTo(9.6, 17.2)
            ..lineTo(19.2, 7.2),
          s,
        );

      case NdIconData.close:
        canvas.drawLine(const Offset(6, 6), const Offset(18, 18), s);
        canvas.drawLine(const Offset(18, 6), const Offset(6, 18), s);

      case NdIconData.moreHorizontal:
        canvas.drawCircle(const Offset(5.5, 12), 1.5, f);
        canvas.drawCircle(const Offset(12, 12), 1.5, f);
        canvas.drawCircle(const Offset(18.5, 12), 1.5, f);

      case NdIconData.info:
        canvas.drawCircle(const Offset(12, 12), 9, s);
        canvas.drawLine(const Offset(12, 11), const Offset(12, 16.2), s);
        canvas.drawCircle(const Offset(12, 7.8), 1.1, f);

      case NdIconData.warning:
        final tri = Path()
          ..moveTo(12, 3.4)
          ..lineTo(21, 19.6)
          ..lineTo(3, 19.6)
          ..close();
        canvas.drawPath(tri, s);
        canvas.drawLine(const Offset(12, 9.2), const Offset(12, 14.2), s);
        canvas.drawCircle(const Offset(12, 16.9), 1.0, f);

      case NdIconData.logOut:
        final door = Path()
          ..moveTo(10, 4)
          ..lineTo(5.5, 4)
          ..quadraticBezierTo(4, 4, 4, 5.5)
          ..lineTo(4, 18.5)
          ..quadraticBezierTo(4, 20, 5.5, 20)
          ..lineTo(10, 20);
        canvas.drawPath(door, s);
        canvas.drawLine(const Offset(10, 12), const Offset(20, 12), s);
        canvas.drawPath(
          Path()
            ..moveTo(15.8, 7.8)
            ..lineTo(20, 12)
            ..lineTo(15.8, 16.2),
          s,
        );

      case NdIconData.externalLink:
        final box = Path()
          ..moveTo(13, 5)
          ..lineTo(5.8, 5)
          ..quadraticBezierTo(4.5, 5, 4.5, 6.3)
          ..lineTo(4.5, 18.2)
          ..quadraticBezierTo(4.5, 19.5, 5.8, 19.5)
          ..lineTo(17.7, 19.5)
          ..quadraticBezierTo(19, 19.5, 19, 18.2)
          ..lineTo(19, 11);
        canvas.drawPath(box, s);
        canvas.drawLine(const Offset(11.5, 12.5), const Offset(19.5, 4.5), s);
        canvas.drawPath(
          Path()
            ..moveTo(14.5, 4.5)
            ..lineTo(19.5, 4.5)
            ..lineTo(19.5, 9.5),
          s,
        );
    }
  }

  @override
  bool shouldRepaint(covariant _NdIconPainter oldDelegate) {
    return oldDelegate.icon != icon ||
        oldDelegate.color != color ||
        oldDelegate.strokeWidth != strokeWidth;
  }
}
