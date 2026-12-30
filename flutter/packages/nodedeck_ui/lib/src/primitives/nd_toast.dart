import 'dart:async';
import 'dart:collection';
import 'dart:io' show Platform;
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show kIsWeb;
// ignore: deprecated_member_use
import 'package:flutter/material.dart';

import '../icons/nd_icons.dart';
import '../theme/nd_colors.dart';
import '../theme/nd_theme.dart';

/// Semantic severity for floating toasts.
enum NdToastKind { ok, info, err }

@immutable
class NdToastItem {
  const NdToastItem({
    required this.id,
    required this.message,
    required this.kind,
  });

  final int id;
  final String message;
  final NdToastKind kind;
}

/// Manages stacked top-right floating toasts (max 4 visible; ok/info 4.2s, err 6.5s).
class NdToastController extends ChangeNotifier {
  NdToastController({
    this.maxVisible = 4,
    this.defaultDuration = const Duration(milliseconds: 4200),
    this.errorDuration = const Duration(milliseconds: 6500),
  });

  final int maxVisible;
  final Duration defaultDuration;
  final Duration errorDuration;

  final List<NdToastItem> _items = <NdToastItem>[];
  final Map<int, Timer> _timers = <int, Timer>{};
  int _nextId = 1;

  UnmodifiableListView<NdToastItem> get items => UnmodifiableListView<NdToastItem>(_items);

  static String _sanitizeToastMessage(String raw, NdToastKind kind) {
    var msg = raw.trim();
    if (msg.isEmpty) return '';

    // Unwrap Flutter PlatformException(code, message, details, stacktrace).
    if (msg.startsWith('PlatformException(') && msg.endsWith(')')) {
      final inner = msg.substring('PlatformException('.length, msg.length - 1);
      final parts = inner.split(',');
      if (parts.length >= 2) {
        final candidate = parts[1].trim();
        if (candidate.isNotEmpty && candidate != 'null') {
          msg = candidate;
        } else if (parts[0].trim().isNotEmpty) {
          msg = parts[0].trim();
        }
      }
    }

    // Strip internal Dart / Engine exception wrappers.
    msg = msg.replaceFirst(RegExp(r'^EngineApiException\([^)]*\):\s*'), '').trim();
    for (final prefix in const <String>[
      'EngineApiException: ',
      'FormatException: ',
      'StateError: ',
      'Exception: ',
    ]) {
      if (msg.startsWith(prefix)) {
        msg = msg.substring(prefix.length).trim();
      }
    }

    // Guard against raw Dart Map / List / Instance dumps leaking into user toasts.
    if ((msg.startsWith('{') && msg.endsWith('}')) ||
        (msg.startsWith('[') && msg.endsWith(']')) ||
        msg.startsWith('Instance of ')) {
      return kind == NdToastKind.err ? '操作失败，请稍后重试' : '操作已完成';
    }

    if (msg.length > 260) {
      msg = '${msg.substring(0, 257)}...';
    }
    return msg;
  }

  int show(String message, {NdToastKind kind = NdToastKind.ok, Duration? duration}) {
    final trimmed = _sanitizeToastMessage(message, kind);
    if (trimmed.isEmpty) return -1;

    final ttl = duration ?? (kind == NdToastKind.err ? errorDuration : defaultDuration);

    // Deduplicate identical active toasts: refresh timer instead of stacking duplicates.
    for (final existing in _items) {
      if (existing.kind == kind && existing.message == trimmed) {
        _timers.remove(existing.id)?.cancel();
        _timers[existing.id] = Timer(ttl, () => dismiss(existing.id));
        notifyListeners();
        return existing.id;
      }
    }

    final id = _nextId++;
    final item = NdToastItem(id: id, message: trimmed, kind: kind);
    _items.add(item);

    while (_items.length > maxVisible) {
      final oldest = _items.removeAt(0);
      _timers.remove(oldest.id)?.cancel();
    }

    _timers[id] = Timer(ttl, () => dismiss(id));
    notifyListeners();
    return id;
  }

  int ok(String message) => show(message, kind: NdToastKind.ok);
  int info(String message) => show(message, kind: NdToastKind.info);
  int err(String message) => show(message, kind: NdToastKind.err);

  void dismiss(int id) {
    _timers.remove(id)?.cancel();
    final before = _items.length;
    _items.removeWhere((it) => it.id == id);
    if (_items.length != before) {
      notifyListeners();
    }
  }

  void clear() {
    for (final t in _timers.values) {
      t.cancel();
    }
    _timers.clear();
    if (_items.isNotEmpty) {
      _items.clear();
      notifyListeners();
    }
  }

  @override
  void dispose() {
    for (final t in _timers.values) {
      t.cancel();
    }
    _timers.clear();
    super.dispose();
  }
}

/// Overlay host that renders top-right stacked floating toasts above [child].
class NdToastHost extends StatelessWidget {
  const NdToastHost({
    super.key,
    required this.controller,
    required this.child,
    this.topOffset = 14.0,
    this.rightOffset = 14.0,
    this.maxToastWidth = 360.0,
  });

  final NdToastController controller;
  final Widget child;
  final double topOffset;
  final double rightOffset;
  final double maxToastWidth;

  @override
  Widget build(BuildContext context) {
    final topInset = MediaQuery.paddingOf(context).top;
    final effectiveTop = (!kIsWeb && Platform.isIOS)
        ? math.max(topInset, 24.0) + topOffset + 14.0
        : topInset + topOffset;
    final screenWidth = MediaQuery.sizeOf(context).width;
    final effectiveMaxWidth = (screenWidth - rightOffset * 2).clamp(160.0, maxToastWidth);
    return Stack(
      children: [
        child,
        Positioned(
          top: effectiveTop,
          right: rightOffset,
          child: ListenableBuilder(
            listenable: controller,
            builder: (context, _) {
              final items = controller.items;
              if (items.isEmpty) return const SizedBox.shrink();
              return ConstrainedBox(
                constraints: BoxConstraints(maxWidth: effectiveMaxWidth),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.end,
                  children: items
                      .map(
                        (item) => Padding(
                          padding: const EdgeInsets.only(bottom: 8),
                          child: _NdToastTile(
                            key: ValueKey<int>(item.id),
                            item: item,
                            onDismiss: () => controller.dismiss(item.id),
                          ),
                        ),
                      )
                      .toList(growable: false),
                ),
              );
            },
          ),
        ),
      ],
    );
  }
}

class _NdToastTile extends StatelessWidget {
  const _NdToastTile({
    super.key,
    required this.item,
    required this.onDismiss,
  });

  final NdToastItem item;
  final VoidCallback onDismiss;

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    final (Color accent, NdIconData icon) = switch (item.kind) {
      NdToastKind.ok => (p.online, NdIconData.check),
      NdToastKind.info => (p.cloud, NdIconData.info),
      NdToastKind.err => (p.critical, NdIconData.warning),
    };

    return Dismissible(
      key: ValueKey<String>('nd_toast_${item.id}'),
      direction: DismissDirection.horizontal,
      onDismissed: (_) => onDismiss(),
      child: Material(
        color: Colors.transparent,
        child: GestureDetector(
          onTap: onDismiss,
          child: MouseRegion(
            cursor: SystemMouseCursors.click,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
              decoration: BoxDecoration(
                color: p.modalBg,
                borderRadius: NdRadii.cardBorder,
                border: Border.all(color: accent.withValues(alpha: 0.45), width: 1),
                boxShadow: <BoxShadow>[
                  BoxShadow(
                    color: Colors.black.withValues(alpha: p.isDark ? 0.36 : 0.12),
                    blurRadius: 16,
                    offset: const Offset(0, 6),
                  ),
                ],
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Padding(
                    padding: const EdgeInsets.only(top: 1.5),
                    child: NdIcon(icon, size: 14, color: accent),
                  ),
                  const SizedBox(width: 8),
                  Flexible(
                    child: Text(
                      item.message,
                      maxLines: 5,
                      overflow: TextOverflow.ellipsis,
                      style: NdTextStyles.ui(
                        fontSize: 12.5,
                        color: p.textPrimary,
                        height: 1.4,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Padding(
                    padding: const EdgeInsets.only(top: 1.5),
                    child: NdIcon(NdIconData.close, size: 12, color: p.textTertiary),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
