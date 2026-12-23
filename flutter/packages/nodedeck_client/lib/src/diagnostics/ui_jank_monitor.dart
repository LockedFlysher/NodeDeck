import 'dart:collection';
import 'dart:math' as math;
import 'dart:ui' show FramePhase, FrameTiming;

import 'package:flutter/foundation.dart';
import 'package:flutter/scheduler.dart';

/// Immutable point-in-time snapshot of Flutter UI frame performance.
@immutable
class NdUiJankSnapshot {
  const NdUiJankSnapshot({
    this.totalFrames = 0,
    this.slowFrames = 0,
    this.p95Ms = 0.0,
    this.avgMs = 0.0,
    this.estimatedFps = 60.0,
  });

  final int totalFrames;
  final int slowFrames;
  final double p95Ms;
  final double avgMs;
  final double estimatedFps;

  double get slowRatio => totalFrames > 0 ? slowFrames / totalFrames : 0.0;
  bool get isHealthy => totalFrames == 0 || (p95Ms <= 32.0 && slowRatio < 0.10);
}

/// Lightweight UI frame jank monitor backed by [SchedulerBinding.addTimingsCallback].
///
/// Tracks total rendered frames, slow frames (> 32 ms combined build + raster),
/// rolling P95 frame duration, and estimated FPS with throttled notifications so
/// observing widgets never induce feedback jank.
class NdUiJankMonitor extends ChangeNotifier {
  NdUiJankMonitor({
    this.slowFrameThresholdMs = 32.0,
    this.windowSize = 240,
    this.notifyThrottle = const Duration(milliseconds: 500),
  });

  final double slowFrameThresholdMs;
  final int windowSize;
  final Duration notifyThrottle;

  final ListQueue<double> _recentTotalMs = ListQueue<double>();
  final ListQueue<double> _recentIntervalMs = ListQueue<double>();

  int _totalFrames = 0;
  int _slowFrames = 0;
  int? _lastFrameStartUs;
  bool _started = false;
  bool _disposed = false;
  DateTime _lastNotify = DateTime.fromMillisecondsSinceEpoch(0);

  bool get isStarted => _started;
  int get totalFrames => _totalFrames;
  int get slowFrames => _slowFrames;

  NdUiJankSnapshot get snapshot {
    if (_recentTotalMs.isEmpty) {
      return NdUiJankSnapshot(
        totalFrames: _totalFrames,
        slowFrames: _slowFrames,
      );
    }

    final sorted = _recentTotalMs.toList(growable: false)..sort();
    final p95Index = math.min(
      sorted.length - 1,
      math.max(0, (sorted.length * 0.95).ceil() - 1),
    );
    final p95Ms = sorted[p95Index];

    var sumMs = 0.0;
    for (final v in sorted) {
      sumMs += v;
    }
    final avgMs = sumMs / sorted.length;

    double fps;
    if (_recentIntervalMs.isNotEmpty) {
      var sumInterval = 0.0;
      for (final dt in _recentIntervalMs) {
        sumInterval += dt;
      }
      final avgInterval = sumInterval / _recentIntervalMs.length;
      fps = avgInterval > 0 ? (1000.0 / avgInterval).clamp(1.0, 240.0) : 60.0;
    } else {
      final effectiveFrameMs = math.max(16.67, avgMs);
      fps = (1000.0 / effectiveFrameMs).clamp(1.0, 120.0);
    }

    return NdUiJankSnapshot(
      totalFrames: _totalFrames,
      slowFrames: _slowFrames,
      p95Ms: p95Ms,
      avgMs: avgMs,
      estimatedFps: fps,
    );
  }

  /// Registers the [SchedulerBinding] frame timings callback if a binding is active.
  void start() {
    if (_started || _disposed) return;
    try {
      SchedulerBinding.instance.addTimingsCallback(_handleTimings);
      _started = true;
    } catch (_) {
      // Safe no-op in pure Dart unit tests without a Flutter WidgetsBinding.
    }
  }

  /// Unregisters the [SchedulerBinding] callback without discarding collected metrics.
  void stop() {
    if (!_started) return;
    _started = false;
    try {
      SchedulerBinding.instance.removeTimingsCallback(_handleTimings);
    } catch (_) {}
  }

  /// Resets all accumulated frame counters and rolling percentile windows.
  void reset() {
    _totalFrames = 0;
    _slowFrames = 0;
    _lastFrameStartUs = null;
    _recentTotalMs.clear();
    _recentIntervalMs.clear();
    _notifyNow();
  }

  void _handleTimings(List<FrameTiming> timings) {
    if (_disposed || timings.isEmpty) return;
    for (final t in timings) {
      final buildMs = t.buildDuration.inMicroseconds / 1000.0;
      final rasterMs = t.rasterDuration.inMicroseconds / 1000.0;
      final startUs = t.timestampInMicroseconds(FramePhase.vsyncStart);
      double? intervalMs;
      if (_lastFrameStartUs != null && startUs > _lastFrameStartUs!) {
        final deltaMs = (startUs - _lastFrameStartUs!) / 1000.0;
        // Ignore idle gaps > 250ms when app had no scheduled animations.
        if (deltaMs >= 4.0 && deltaMs <= 250.0) {
          intervalMs = deltaMs;
        }
      }
      _lastFrameStartUs = startUs;
      recordSample(
        buildMs: buildMs,
        rasterMs: rasterMs,
        frameIntervalMs: intervalMs,
        notify: false,
      );
    }
    _notifyThrottled();
  }

  /// Records a single frame measurement (also used directly in unit tests).
  void recordSample({
    required double buildMs,
    required double rasterMs,
    double? frameIntervalMs,
    bool notify = true,
  }) {
    if (_disposed) return;
    final totalMs = math.max(0.0, buildMs) + math.max(0.0, rasterMs);
    _totalFrames++;
    if (totalMs > slowFrameThresholdMs) {
      _slowFrames++;
    }
    _recentTotalMs.addLast(totalMs);
    while (_recentTotalMs.length > windowSize) {
      _recentTotalMs.removeFirst();
    }
    if (frameIntervalMs != null && frameIntervalMs > 0) {
      _recentIntervalMs.addLast(frameIntervalMs);
      while (_recentIntervalMs.length > windowSize) {
        _recentIntervalMs.removeFirst();
      }
    }
    if (notify) {
      _notifyThrottled();
    }
  }

  void _notifyThrottled() {
    if (_disposed) return;
    final now = DateTime.now();
    if (now.difference(_lastNotify) >= notifyThrottle) {
      _lastNotify = now;
      notifyListeners();
    }
  }

  void _notifyNow() {
    if (_disposed) return;
    _lastNotify = DateTime.now();
    notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    stop();
    super.dispose();
  }
}
