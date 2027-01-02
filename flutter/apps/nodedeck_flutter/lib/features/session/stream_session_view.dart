import 'dart:async';
import 'dart:io' show Platform;
import 'dart:math' as math;
import 'dart:ui' show ImageFilter;

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/gestures.dart';
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:nodedeck_client/nodedeck_client.dart';
import 'package:nodedeck_ui/nodedeck_ui.dart';

import '../../core/direct_soft_keyboard.dart';
import '../mobile_controls/key_layout_editor_view.dart';
import '../mobile_controls/virtual_key_models.dart';
import 'stream_texture_controller.dart';

enum _HudDockEdge { right, left, bottom, top }

/// Unified 5-platform in-Flutter Remote Desktop session viewport.
///
/// Renders the native `FlutterTexture` inside a full-bleed stage with
/// low-latency mouse/keyboard/scroll forwarding, a draggable edge-docked
/// auto-hiding control HUD strictly aligned with [NdPalette] (Light & Dark),
/// virtual game keys + layout editor, and an integrated Stream Stall Recovery
/// overlay.
class StreamSessionView extends StatefulWidget {
  const StreamSessionView({
    super.key,
    required this.store,
    required this.toasts,
    required this.host,
    required this.controller,
    required this.onDisconnect,
    this.onReconnect,
    this.onReconnectAfterDisplaySwitch,
    this.initialDisplayMode = 'primary',
    this.initialShowGameKeys = false,
    this.autoHideDuration = const Duration(milliseconds: 2600),
    this.enableMobileControlsOverride,
  });

  final NdAppStore store;
  final NdToastController toasts;
  final HostConfig host;
  final StreamTextureController controller;
  final VoidCallback onDisconnect;
  final Future<void> Function()? onReconnect;
  final Future<void> Function(String displayMode)? onReconnectAfterDisplaySwitch;
  final String initialDisplayMode;
  final bool initialShowGameKeys;
  final Duration autoHideDuration;
  final bool? enableMobileControlsOverride;

  static bool defaultSwapCmdCtrl({
    required bool clientIsApple,
    required String hostPlatform,
  }) {
    final p = hostPlatform.toLowerCase();
    final hostIsMac = p.contains('mac') || p.contains('darwin');
    return clientIsApple != hostIsMac;
  }

  @override
  State<StreamSessionView> createState() => _StreamSessionViewState();
}

class _StreamSessionViewState extends State<StreamSessionView>
    with WidgetsBindingObserver {
  static const Color _stageBg = Color(0xFF0A0A0C);

  final FocusNode _keyboardFocusNode = FocusNode(debugLabel: 'stream_session_kb');
  late final DirectSoftKeyboardController _directSoftKb;
  final TransformationController _transformController = TransformationController();
  double _currentScale = 1.0;

  bool get _isMobileControls =>
      widget.enableMobileControlsOverride ?? widget.store.isMobileClient;

  Timer? _autoHideTimer;
  bool _toolbarCollapsed = false;
  bool _toolbarPinned = false;
  bool _toolbarHovered = false;
  bool _pillHovered = false;
  bool _popupMenuOpen = false;
  bool _softKeyboardOpen = false;
  int _latchedSoftMods = 0;

  // Docked cleanly at mid-right with breathing room so the floating orb is
  // unmistakably visible on any wallpaper while staying clear of the top
  // forehead ("上额头"), top-right toast stack, and bottom dock/taskbar.
  _HudDockEdge _dockEdge = _HudDockEdge.right;
  double _edgeFraction = 0.42;
  Offset? _dragOffset;

  bool _showGameKeys = false;
  bool _privacyEnabled = false;
  bool _swapCmdCtrl = false;
  bool _disconnecting = false;
  bool _busyDisplay = false;
  bool _busyPrivacy = false;
  bool _busyMic = false;
  bool _showPointerLockHint = false;
  Timer? _pointerLockHintTimer;
  String _displayMode = 'primary';
  List<HostDisplayInfo> _remoteDisplays = const <HostDisplayInfo>[];
  String _activeDisplayId = '';
  bool _loadingDisplays = false;
  int _activeMouseButtons = 0;

  // Touch-to-trackpad state when `_keyLayout.inputMode == VirtualInputMode.trackpad`.
  int? _trackpadPointerId;
  Offset? _trackpadLastPos;
  bool _trackpadMoved = false;
  DateTime? _trackpadDownAt;

  // Decouples the live Texture + InteractiveViewer from 1Hz HUD telemetry ticks.
  late final ValueNotifier<(int?, double, bool)> _videoSurfaceNotifier;

  late VirtualKeyLayout _keyLayout;

  void _syncVideoSurface() {
    final next = (
      widget.controller.textureId,
      widget.controller.telemetry.aspectRatio,
      widget.controller.pointerLocked,
    );
    if (_videoSurfaceNotifier.value != next) {
      _videoSurfaceNotifier.value = next;
    }
  }

  @override
  void initState() {
    super.initState();
    _videoSurfaceNotifier = ValueNotifier<(int?, double, bool)>(
      (
        widget.controller.textureId,
        widget.controller.telemetry.aspectRatio,
        widget.controller.pointerLocked,
      ),
    );
    widget.controller.addListener(_syncVideoSurface);
    _displayMode = StreamPrepareResult.normalizeDisplayMode(widget.initialDisplayMode);
    _showGameKeys = _isMobileControls && widget.initialShowGameKeys;
    _privacyEnabled = widget.host.privacyScreen;
    WidgetsBinding.instance.addObserver(this);
    _transformController.addListener(_onTransformChanged);
    if (!kIsWeb && Platform.isAndroid) {
      _dockEdge = _HudDockEdge.top;
      _edgeFraction = 0.5;
    } else if (!kIsWeb && Platform.isIOS) {
      // Keep iOS 27 / iPadOS 27 top windowing & status zone clear by docking
      // the floating HUD on the right edge by default.
      _dockEdge = _HudDockEdge.right;
      _edgeFraction = 0.45;
    }
    final clientIsApple = !kIsWeb && (Platform.isMacOS || Platform.isIOS);
    _swapCmdCtrl = !kIsWeb &&
        StreamSessionView.defaultSwapCmdCtrl(
          clientIsApple: clientIsApple,
          hostPlatform: widget.host.platform,
        );
    _keyLayout = VirtualKeyLayoutRegistry.layoutForHost(widget.host.id);
    _directSoftKb = DirectSoftKeyboardController(
      onText: _handleDirectSoftText,
      onBackspace: () => _sendQuickSoftKey(0x08),
      onEnter: () => _sendQuickSoftKey(0x0D),
      onClosed: () {
        if (!mounted || !_softKeyboardOpen) return;
        _releaseLatchedSoftMods();
        setState(() => _softKeyboardOpen = false);
      },
    );
    HardwareKeyboard.instance.addHandler(_onHardwareKeyEvent);
    unawaited(_refreshRemoteDisplays());
    _scheduleAutoHide();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        _keyboardFocusNode.requestFocus();
      }
    });
  }

  @override
  void didUpdateWidget(covariant StreamSessionView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller.removeListener(_syncVideoSurface);
      widget.controller.addListener(_syncVideoSurface);
      _syncVideoSurface();
    }
    if (oldWidget.initialDisplayMode != widget.initialDisplayMode) {
      _displayMode = StreamPrepareResult.normalizeDisplayMode(widget.initialDisplayMode);
    }
  }

  void _onTransformChanged() {
    final s = _transformController.value.getMaxScaleOnAxis();
    final zoomed = s > 1.01;
    final wasZoomed = _currentScale > 1.01;
    _currentScale = s;
    if (zoomed != wasZoomed && mounted) {
      setState(() {});
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.inactive ||
        state == AppLifecycleState.hidden ||
        state == AppLifecycleState.paused) {
      if (widget.controller.pointerLocked) {
        unawaited(widget.controller.setPointerLock(false));
      }
      _releaseStuckInputs();
    }
  }

  void _releaseStuckInputs() {
    if (_activeMouseButtons != 0) {
      final mask = _activeMouseButtons;
      _activeMouseButtons = 0;
      for (final btn in const <int>[1, 2, 3, 4, 5]) {
        if ((mask & (1 << btn)) != 0) {
          unawaited(widget.controller.sendMouseButton(button: btn, down: false));
        }
      }
    }
    _releaseLatchedSoftMods();
    unawaited(widget.controller.releaseAllModifiers());
  }

  @override
  void dispose() {
    _pointerLockHintTimer?.cancel();
    if (widget.controller.pointerLocked) {
      unawaited(widget.controller.setPointerLock(false));
    }
    WidgetsBinding.instance.removeObserver(this);
    _transformController.removeListener(_onTransformChanged);
    HardwareKeyboard.instance.removeHandler(_onHardwareKeyEvent);
    _directSoftKb.dispose();
    _releaseLatchedSoftMods();
    widget.controller.removeListener(_syncVideoSurface);
    _videoSurfaceNotifier.dispose();
    _autoHideTimer?.cancel();
    _keyboardFocusNode.dispose();
    _transformController.dispose();
    super.dispose();
  }

  // ---------------------------------------------------------------------------
  // Auto-hide & Edge-Snap Dragging
  // ---------------------------------------------------------------------------

  void _cancelAutoHide() {
    _autoHideTimer?.cancel();
    _autoHideTimer = null;
  }

  void _scheduleAutoHide([Duration? custom]) {
    _cancelAutoHide();
    final delay = custom ?? widget.autoHideDuration;
    if (delay <= Duration.zero ||
        _toolbarCollapsed ||
        _toolbarPinned ||
        _toolbarHovered ||
        _popupMenuOpen ||
        _dragOffset != null) {
      return;
    }
    _autoHideTimer = Timer(delay, () {
      if (!mounted ||
          _toolbarPinned ||
          _toolbarHovered ||
          _popupMenuOpen ||
          _dragOffset != null) {
        return;
      }
      setState(() => _toolbarCollapsed = true);
    });
  }

  void _expandToolbar() {
    if (widget.controller.pointerLocked) {
      unawaited(widget.controller.setPointerLock(false));
    }
    setState(() => _toolbarCollapsed = false);
    unawaited(_refreshRemoteDisplays());
    _scheduleAutoHide();
  }

  Future<void> _togglePointerLock() async {
    if (_isMobileControls) return;
    final next = !widget.controller.pointerLocked;
    if (next) {
      _collapseToolbar();
    }
    final locked = await widget.controller.setPointerLock(next);
    if (!mounted) return;
    _pointerLockHintTimer?.cancel();
    if (locked) {
      setState(() => _showPointerLockHint = true);
      _pointerLockHintTimer = Timer(const Duration(milliseconds: 2600), () {
        if (mounted) setState(() => _showPointerLockHint = false);
      });
    } else {
      setState(() => _showPointerLockHint = false);
    }
  }

  void _collapseToolbar() {
    _cancelAutoHide();
    setState(() {
      _toolbarCollapsed = true;
      _toolbarPinned = false;
      _toolbarHovered = false;
    });
  }

  void _togglePin() {
    setState(() {
      _toolbarPinned = !_toolbarPinned;
    });
    if (_toolbarPinned) {
      _cancelAutoHide();
    } else {
      _scheduleAutoHide();
    }
  }

  double _hudMinTop(BuildContext context) {
    final padTop = MediaQuery.paddingOf(context).top;
    if (!kIsWeb && Platform.isIOS) {
      return math.max(padTop, 16.0) + 12.0;
    }
    if (!kIsWeb && Platform.isAndroid) {
      return math.max(padTop, 12.0) + 8.0;
    }
    if (!kIsWeb && Platform.isMacOS) {
      return math.max(padTop + 10.0, 44.0);
    }
    return math.max(padTop + 10.0, 12.0);
  }

  Offset _currentAnchorPx(Size stage) {
    final minTop = _hudMinTop(context);
    if (_dragOffset != null) {
      return Offset(
        _dragOffset!.dx.clamp(24.0, (stage.width - 24.0).clamp(24.0, double.infinity)),
        _dragOffset!.dy.clamp(minTop + 22.0, (stage.height - 24.0).clamp(minTop + 22.0, double.infinity)),
      );
    }
    switch (_dockEdge) {
      case _HudDockEdge.right:
        return Offset(stage.width - 18.0, stage.height * _edgeFraction);
      case _HudDockEdge.left:
        return Offset(18.0, stage.height * _edgeFraction);
      case _HudDockEdge.bottom:
        return Offset(stage.width * _edgeFraction, stage.height - 22.0);
      case _HudDockEdge.top:
        return Offset(stage.width * _edgeFraction, minTop + 22.0);
    }
  }

  void _onHudDragStart(DragStartDetails details, Size stage) {
    _cancelAutoHide();
    setState(() {
      _dragOffset = _currentAnchorPx(stage);
    });
  }

  void _onHudDragUpdate(DragUpdateDetails details, Size stage) {
    final cur = _dragOffset ?? _currentAnchorPx(stage);
    setState(() {
      _dragOffset = Offset(
        (cur.dx + details.delta.dx).clamp(16.0, (stage.width - 16.0).clamp(16.0, double.infinity)),
        (cur.dy + details.delta.dy).clamp(40.0, (stage.height - 16.0).clamp(40.0, double.infinity)),
      );
    });
  }

  void _onHudDragEnd(Size stage) {
    final pos = _dragOffset;
    if (pos == null || stage.width <= 0 || stage.height <= 0) return;

    final dLeft = pos.dx;
    final dRight = stage.width - pos.dx;
    final dTop = pos.dy;
    final dBottom = stage.height - pos.dy;

    _HudDockEdge nearest = _HudDockEdge.right;
    double best = dRight;
    if (dLeft < best) {
      best = dLeft;
      nearest = _HudDockEdge.left;
    }
    if (dBottom < best) {
      best = dBottom;
      nearest = _HudDockEdge.bottom;
    }
    // Slight preference away from top edge unless explicitly dragged near the top.
    if (dTop + 18.0 < best) {
      nearest = _HudDockEdge.top;
    }

    final double frac;
    if (nearest == _HudDockEdge.left || nearest == _HudDockEdge.right) {
      frac = (pos.dy / stage.height).clamp(0.14, 0.86);
    } else {
      frac = (pos.dx / stage.width).clamp(0.18, 0.82);
    }

    setState(() {
      _dockEdge = nearest;
      _edgeFraction = frac;
      _dragOffset = null;
    });
    _scheduleAutoHide();
  }

  // ---------------------------------------------------------------------------
  // Pointer & Keyboard Forwarding
  // ---------------------------------------------------------------------------

  void _forwardPointerPosition(Offset localPosition, Size videoSize) {
    if (widget.controller.pointerLocked) return;
    if (videoSize.width <= 0 || videoSize.height <= 0) return;
    final xNorm = (localPosition.dx / videoSize.width).clamp(0.0, 1.0);
    final yNorm = (localPosition.dy / videoSize.height).clamp(0.0, 1.0);
    final tel = widget.controller.telemetry;
    unawaited(
      widget.controller.sendMouseAbs(
        xNorm: xNorm,
        yNorm: yNorm,
        width: tel.width > 0 ? tel.width : 1920,
        height: tel.height > 0 ? tel.height : 1080,
      ),
    );
  }

  bool _isTrackpadTouch(PointerEvent event) =>
      event.kind == PointerDeviceKind.touch &&
      _keyLayout.inputMode == VirtualInputMode.trackpad;

  void _handlePointerDown(PointerDownEvent event, Size videoSize) {
    if (!_keyboardFocusNode.hasFocus) {
      _keyboardFocusNode.requestFocus();
    }
    if (_isTrackpadTouch(event)) {
      _trackpadPointerId = event.pointer;
      _trackpadLastPos = event.localPosition;
      _trackpadMoved = false;
      _trackpadDownAt = DateTime.now();
      return;
    }
    _forwardPointerPosition(event.localPosition, videoSize);

    final nextButtons = event.buttons;
    final newlyPressed = nextButtons & ~_activeMouseButtons;
    _activeMouseButtons = nextButtons;

    if ((newlyPressed & kPrimaryMouseButton) != 0) {
      unawaited(widget.controller.sendMouseButton(button: 1, down: true));
    } else if ((newlyPressed & kSecondaryMouseButton) != 0) {
      unawaited(widget.controller.sendMouseButton(button: 3, down: true));
    } else if ((newlyPressed & kMiddleMouseButton) != 0) {
      unawaited(widget.controller.sendMouseButton(button: 2, down: true));
    } else if (event.kind == PointerDeviceKind.touch) {
      unawaited(widget.controller.sendMouseButton(button: 1, down: true));
    }
  }

  void _handlePointerUp(PointerUpEvent event, Size videoSize) {
    if (_trackpadPointerId == event.pointer) {
      final wasMoved = _trackpadMoved;
      final downAt = _trackpadDownAt;
      _trackpadPointerId = null;
      _trackpadLastPos = null;
      _trackpadMoved = false;
      _trackpadDownAt = null;
      final isQuickTap = !wasMoved &&
          (downAt == null || DateTime.now().difference(downAt).inMilliseconds < 320);
      if (isQuickTap) {
        unawaited(() async {
          await widget.controller.sendMouseButton(button: 1, down: true);
          await widget.controller.sendMouseButton(button: 1, down: false);
        }());
      }
      return;
    }
    _forwardPointerPosition(event.localPosition, videoSize);

    final nextButtons = event.buttons;
    final released = _activeMouseButtons & ~nextButtons;
    _activeMouseButtons = nextButtons;

    if ((released & kPrimaryMouseButton) != 0) {
      unawaited(widget.controller.sendMouseButton(button: 1, down: false));
    }
    if ((released & kSecondaryMouseButton) != 0) {
      unawaited(widget.controller.sendMouseButton(button: 3, down: false));
    }
    if ((released & kMiddleMouseButton) != 0) {
      unawaited(widget.controller.sendMouseButton(button: 2, down: false));
    }
    if (released == 0 && event.kind == PointerDeviceKind.touch) {
      unawaited(widget.controller.sendMouseButton(button: 1, down: false));
    }
  }

  void _handlePointerMove(PointerMoveEvent event, Size videoSize) {
    if (_trackpadPointerId == event.pointer) {
      final prev = _trackpadLastPos;
      _trackpadLastPos = event.localPosition;
      if (prev != null) {
        final delta = event.localPosition - prev;
        if (delta.distance > 1.5) {
          _trackpadMoved = true;
        }
        final dx = (delta.dx * 1.8).round();
        final dy = (delta.dy * 1.8).round();
        if (dx != 0 || dy != 0) {
          unawaited(widget.controller.sendMouseRel(dx: dx, dy: dy));
        }
      }
      return;
    }
    _forwardPointerPosition(event.localPosition, videoSize);
    // Sync simultaneous mouse buttons on desktop (pressing a 2nd button while another is held
    // arrives as PointerMoveEvent with updated event.buttons).
    if (event.kind != PointerDeviceKind.touch && event.buttons != _activeMouseButtons) {
      final nextButtons = event.buttons;
      final pressed = nextButtons & ~_activeMouseButtons;
      final released = _activeMouseButtons & ~nextButtons;
      _activeMouseButtons = nextButtons;
      if ((pressed & kPrimaryMouseButton) != 0) {
        unawaited(widget.controller.sendMouseButton(button: 1, down: true));
      }
      if ((pressed & kSecondaryMouseButton) != 0) {
        unawaited(widget.controller.sendMouseButton(button: 3, down: true));
      }
      if ((pressed & kMiddleMouseButton) != 0) {
        unawaited(widget.controller.sendMouseButton(button: 2, down: true));
      }
      if ((released & kPrimaryMouseButton) != 0) {
        unawaited(widget.controller.sendMouseButton(button: 1, down: false));
      }
      if ((released & kSecondaryMouseButton) != 0) {
        unawaited(widget.controller.sendMouseButton(button: 3, down: false));
      }
      if ((released & kMiddleMouseButton) != 0) {
        unawaited(widget.controller.sendMouseButton(button: 2, down: false));
      }
    }
  }

  void _handlePointerCancel(PointerCancelEvent event) {
    if (_trackpadPointerId == event.pointer) {
      _trackpadPointerId = null;
      _trackpadLastPos = null;
      _trackpadMoved = false;
      _trackpadDownAt = null;
    }
    final active = _activeMouseButtons;
    _activeMouseButtons = 0;
    if ((active & kPrimaryMouseButton) != 0) {
      unawaited(widget.controller.sendMouseButton(button: 1, down: false));
    }
    if ((active & kSecondaryMouseButton) != 0) {
      unawaited(widget.controller.sendMouseButton(button: 3, down: false));
    }
    if ((active & kMiddleMouseButton) != 0) {
      unawaited(widget.controller.sendMouseButton(button: 2, down: false));
    }
  }

  void _handlePointerHover(PointerHoverEvent event, Size videoSize) {
    _forwardPointerPosition(event.localPosition, videoSize);
  }

  void _handlePointerSignal(PointerSignalEvent event) {
    if (event is PointerScrollEvent) {
      int scaleDelta(double raw) {
        if (raw == 0) return 0;
        final scaled = (-raw * 1.5).round();
        if (scaled != 0) return scaled;
        return raw > 0 ? -1 : 1;
      }

      final dx = scaleDelta(event.scrollDelta.dx);
      final dy = scaleDelta(event.scrollDelta.dy);
      if (dx != 0 || dy != 0) {
        unawaited(widget.controller.sendScroll(dx: dx, dy: dy));
      }
    }
  }

  bool _onHardwareKeyEvent(KeyEvent event) {
    if (!mounted || _disconnecting) return false;
    final route = ModalRoute.of(context);
    if (route != null && !route.isCurrent) return false;

    final down = event is KeyDownEvent || event is KeyRepeatEvent;
    final up = event is KeyUpEvent;
    if (!down && !up) return false;

    // Desktop FPS / Minecraft relative mouse lock toggle: Cmd+Option+M (macOS) or Ctrl+Alt+M (Win/Linux)
    if (!_isMobileControls &&
        event is KeyDownEvent &&
        event.logicalKey == LogicalKeyboardKey.keyM) {
      final kb = HardwareKeyboard.instance;
      final isMac = !kIsWeb && Platform.isMacOS;
      final match = isMac
          ? (kb.isMetaPressed && kb.isAltPressed && !kb.isControlPressed)
          : (kb.isControlPressed && kb.isAltPressed && !kb.isMetaPressed);
      if (match) {
        unawaited(_togglePointerLock());
        return true;
      }
    }

    final vk = StreamTextureController.keyEventToWindowsVk(
      event,
      swapCmdCtrl: _swapCmdCtrl,
    );
    if (vk == null) return false;

    final mods = StreamTextureController.modifierMaskFromKeyboard(
      HardwareKeyboard.instance,
      swapCmdCtrl: _swapCmdCtrl,
    ) | _latchedSoftMods;
    unawaited(widget.controller.sendKey(vk: vk, down: down, mods: mods));
    return true;
  }

  void _releaseLatchedSoftMods() {
    if (_latchedSoftMods == 0) return;
    final mods = _latchedSoftMods;
    _latchedSoftMods = 0;
    if ((mods & 0x01) != 0) {
      unawaited(widget.controller.sendKey(vk: 0x10, down: false, mods: 0));
    }
    if ((mods & 0x02) != 0) {
      unawaited(widget.controller.sendKey(vk: 0x11, down: false, mods: 0));
    }
    if ((mods & 0x04) != 0) {
      unawaited(widget.controller.sendKey(vk: 0x12, down: false, mods: 0));
    }
    if ((mods & 0x08) != 0) {
      unawaited(widget.controller.sendKey(vk: 0x5B, down: false, mods: 0));
    }
  }

  void _handleDirectSoftText(String text) {
    if (text.isEmpty) return;
    final mods = _latchedSoftMods;
    if (mods != 0 && text.length == 1) {
      final vk = StreamTextureController.asciiCharToWindowsVk(text);
      if (vk != null) {
        unawaited(() async {
          await widget.controller.sendKey(vk: vk, down: true, mods: mods);
          await widget.controller.sendKey(vk: vk, down: false, mods: mods);
        }());
        _releaseLatchedSoftMods();
        if (mounted) {
          setState(() {});
        }
        return;
      }
    }
    unawaited(widget.controller.sendText(text));
  }

  void _toggleSoftKeyboard() {
    if (!_isMobileControls) return;
    final next = !_softKeyboardOpen;
    setState(() {
      _softKeyboardOpen = next;
    });
    if (next) {
      _cancelAutoHide();
      _directSoftKb.open(
        keyboardAppearance: context.nd.isDark ? Brightness.dark : Brightness.light,
      );
    } else {
      _directSoftKb.close();
      _releaseLatchedSoftMods();
      _keyboardFocusNode.requestFocus();
      _scheduleAutoHide();
    }
  }

  void _toggleLatchedSoftMod(int bit, int vk) {
    final enabled = (_latchedSoftMods & bit) != 0;
    final next = enabled ? (_latchedSoftMods & ~bit) : (_latchedSoftMods | bit);
    setState(() {
      _latchedSoftMods = next;
    });
    unawaited(widget.controller.sendKey(vk: vk, down: !enabled, mods: next));
  }

  void _sendQuickSoftKey(int vk) {
    final mods = _latchedSoftMods;
    unawaited(() async {
      await widget.controller.sendKey(vk: vk, down: true, mods: mods);
      await widget.controller.sendKey(vk: vk, down: false, mods: mods);
    }());
  }

  // ---------------------------------------------------------------------------
  // Toolbar Actions
  // ---------------------------------------------------------------------------

  Future<void> _refreshRemoteDisplays() async {
    if (_loadingDisplays || !mounted) return;
    setState(() => _loadingDisplays = true);
    try {
      final st = await widget.store.fetchHostDisplays(widget.host.id);
      if (!mounted) return;
      setState(() {
        _remoteDisplays = st.displays;
        _activeDisplayId = st.activeDisplayId;
        if (st.virtualDisplayActive && st.virtualDisplayMode == 'extend') {
          _displayMode = 'extend';
        } else if (st.virtualDisplayActive && st.virtualDisplayMode == 'isolated') {
          _displayMode = 'virtual_only';
        }
      });
    } catch (_) {
      // Best-effort probe; keep prior display list on offline or mock hosts.
    } finally {
      if (mounted) {
        setState(() => _loadingDisplays = false);
      }
    }
  }

  Future<void> _switchPhysicalDisplay(HostDisplayInfo disp) async {
    if (_busyDisplay) return;
    final l10n = widget.store.l10n;
    setState(() => _busyDisplay = true);
    try {
      final tel = widget.controller.telemetry;
      final res = await widget.store.switchStreamDisplay(
        widget.host.id,
        mode: 'physical',
        displayId: disp.id,
        width: disp.width > 0 ? disp.width : (tel.width > 0 ? tel.width : null),
        height: disp.height > 0 ? disp.height : (tel.height > 0 ? tel.height : null),
        fps: widget.host.fps > 0 ? widget.host.fps : null,
      );
      if (!res.ok) {
        widget.toasts.err(
          res.message.isNotEmpty ? res.message : l10n.streamDisplaySwitched,
        );
        return;
      }
      if (mounted) {
        setState(() {
          _displayMode = 'primary';
          _activeDisplayId = res.activeDisplayId.isNotEmpty ? res.activeDisplayId : disp.id;
          if (res.displays.isNotEmpty) {
            _remoteDisplays = res.displays;
          }
        });
      }
      widget.toasts.ok(
        res.message.isNotEmpty
            ? res.message
            : l10n.t('已切换至 ${disp.name}', 'Switched to ${disp.name}'),
      );
      if (widget.onReconnectAfterDisplaySwitch != null) {
        await widget.onReconnectAfterDisplaySwitch!('primary');
      }
    } catch (e) {
      widget.toasts.err(e is EngineApiException ? e.message : e.toString());
    } finally {
      if (mounted) {
        setState(() => _busyDisplay = false);
        _scheduleAutoHide();
      }
    }
  }

  Future<void> _switchDisplay(String mode) async {
    _popupMenuOpen = false;
    if (_busyDisplay) return;
    final l10n = widget.store.l10n;
    final canonical = StreamPrepareResult.normalizeDisplayMode(mode);
    setState(() => _busyDisplay = true);
    try {
      final tel = widget.controller.telemetry;
      final res = await widget.store.switchStreamDisplay(
        widget.host.id,
        mode: canonical,
        width: tel.width > 0 ? tel.width : null,
        height: tel.height > 0 ? tel.height : null,
        fps: widget.host.fps > 0 ? widget.host.fps : null,
      );
      if (!res.ok) {
        widget.toasts.err(
          res.message.isNotEmpty ? res.message : l10n.streamDisplaySwitched,
        );
        return;
      }
      if (mounted) {
        setState(() {
          _displayMode = canonical;
          if (res.activeDisplayId.isNotEmpty) {
            _activeDisplayId = res.activeDisplayId;
          }
          if (res.displays.isNotEmpty) {
            _remoteDisplays = res.displays;
          }
        });
      }
      widget.toasts.ok(
        res.message.isNotEmpty ? res.message : l10n.streamDisplaySwitched,
      );
      if (widget.onReconnectAfterDisplaySwitch != null) {
        await widget.onReconnectAfterDisplaySwitch!(canonical);
      }
    } catch (e) {
      widget.toasts.err(e is EngineApiException ? e.message : e.toString());
    } finally {
      if (mounted) {
        setState(() => _busyDisplay = false);
        _scheduleAutoHide();
      }
    }
  }

  Future<void> _togglePrivacy() async {
    if (_busyPrivacy) return;
    final l10n = widget.store.l10n;
    final next = !_privacyEnabled;
    setState(() => _busyPrivacy = true);
    try {
      final st = await widget.store.setRemotePrivacy(widget.host.id, next);
      if (mounted) {
        setState(() => _privacyEnabled = st.privacyActive);
      }
      if (!st.ok) {
        widget.toasts.err(
          st.message.isNotEmpty
              ? st.message
              : l10n.t('隐私屏切换失败', 'Failed to toggle privacy screen'),
        );
      } else {
        widget.toasts.ok(
          st.message.isNotEmpty
              ? st.message
              : (st.privacyActive ? l10n.streamPrivacyEnabled : l10n.streamPrivacyDisabled),
        );
      }
    } catch (e) {
      widget.toasts.err(ndFriendlyError(e));
    } finally {
      if (mounted) {
        setState(() => _busyPrivacy = false);
        _scheduleAutoHide();
      }
    }
  }

  Future<void> _toggleRemoteMic() async {
    if (_busyMic) return;
    final l10n = widget.store.l10n;
    final active = widget.store.remoteMicStatus.active;
    setState(() => _busyMic = true);
    try {
      if (active) {
        final st = await widget.store.stopRemoteMic();
        widget.toasts.info(
          st.message.isNotEmpty ? st.message : l10n.streamRemoteMicDisabled,
        );
      } else {
        final st = await widget.store.startRemoteMic(widget.host.id);
        widget.toasts.ok(
          st.message.isNotEmpty ? st.message : l10n.streamRemoteMicEnabled,
        );
      }
    } catch (e) {
      widget.toasts.err(e is EngineApiException ? e.message : e.toString());
    } finally {
      if (mounted) {
        setState(() => _busyMic = false);
        _scheduleAutoHide();
      }
    }
  }

  Future<void> _openKeyEditor() async {
    _cancelAutoHide();
    final saved = await openKeyLayoutEditor(
      context,
      initialLayout: _keyLayout,
      l10n: widget.store.l10n,
      hostAlias: widget.host.alias,
      hostId: widget.host.id,
    );
    if (saved != null && mounted) {
      VirtualKeyLayoutRegistry.saveLayoutForHost(widget.host.id, saved);
      setState(() {
        _keyLayout = saved;
        _showGameKeys = true;
      });
      widget.toasts.ok(widget.store.l10n.keyLayoutSaved);
    }
    _scheduleAutoHide();
  }

  Future<void> _handleQuickAction(String action) async {
    _popupMenuOpen = false;
    final l10n = widget.store.l10n;
    switch (action) {
      case 'ctrl_alt_del':
        await widget.controller.sendCtrlAltDel();
        widget.toasts.info(l10n.streamCtrlAltDelSent);
      case 'swap_cmd_ctrl':
        setState(() => _swapCmdCtrl = !_swapCmdCtrl);
      case 'lock_remote':
        try {
          final msg = await widget.store.lockRemoteScreen(widget.host.id);
          widget.toasts.ok(
            msg.isNotEmpty ? msg : l10n.lockRemoteScreenTriggered,
          );
        } catch (e) {
          widget.toasts.err(e is EngineApiException ? e.message : e.toString());
        }
      case 'sync_clipboard':
        try {
          final clip = await Clipboard.getData(Clipboard.kTextPlain);
          final text = clip?.text ?? '';
          if (text.isEmpty) {
            widget.toasts.info(l10n.streamClipboardEmpty);
            return;
          }
          await widget.store.pushHostClipboard(widget.host.id, text);
          widget.toasts.ok(l10n.streamClipboardSynced);
        } catch (e) {
          widget.toasts.err(e is EngineApiException ? e.message : e.toString());
        }
    }
    _scheduleAutoHide();
  }

  Future<void> _disconnect() async {
    if (_disconnecting) return;
    _cancelAutoHide();
    setState(() => _disconnecting = true);
    try {
      if (widget.store.remoteMicStatus.active) {
        try {
          await widget.store.stopRemoteMic();
        } catch (_) {}
      }
      await widget.controller.destroySession();
      try {
        await widget.store.teardownStream(hostId: widget.host.id);
      } catch (_) {
        try {
          await widget.store.stopStream();
        } catch (_) {}
      }
    } finally {
      if (mounted) {
        widget.onDisconnect();
      }
    }
  }

  // ---------------------------------------------------------------------------
  // Build
  // ---------------------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        if (_toolbarCollapsed) {
          setState(() => _toolbarCollapsed = false);
          _scheduleAutoHide();
        } else {
          unawaited(_disconnect());
        }
      },
      child: AnnotatedRegion<SystemUiOverlayStyle>(
      value: SystemUiOverlayStyle.light,
      child: ColoredBox(
        key: const ValueKey<String>('stream_session_stage'),
        color: _stageBg,
        child: KeyboardListener(
          focusNode: _keyboardFocusNode,
          autofocus: true,
          child: LayoutBuilder(
            builder: (context, stageConstraints) {
              final stageSize = Size(
                stageConstraints.maxWidth,
                stageConstraints.maxHeight,
              );
              return Stack(
                fit: StackFit.expand,
                children: [
                  // 1. Video Texture Surface — isolated from 1Hz HUD telemetry ticks
                  // so InteractiveViewer + Texture only rebuild when textureId, aspectRatio, or pointerLocked changes.
                  ValueListenableBuilder<(int?, double, bool)>(
                    valueListenable: _videoSurfaceNotifier,
                    builder: (context, surface, _) {
                      final textureId = surface.$1;
                      final aspectRatio = surface.$2;
                      final pointerLocked = surface.$3;
                      return Center(
                        child: AspectRatio(
                          aspectRatio: aspectRatio,
                          child: LayoutBuilder(
                            builder: (context, constraints) {
                              final videoSize = Size(
                                constraints.maxWidth,
                                constraints.maxHeight,
                              );
                              return InteractiveViewer(
                                transformationController: _transformController,
                                minScale: 1.0,
                                maxScale: 3.0,
                                panEnabled: _isMobileControls && _currentScale > 1.01,
                                scaleEnabled: _isMobileControls,
                                child: MouseRegion(
                                  key: const ValueKey<String>('stream_video_cursor_region'),
                                  cursor: (!_isMobileControls && pointerLocked)
                                      ? SystemMouseCursors.none
                                      : SystemMouseCursors.basic,
                                  child: Listener(
                                    key: const ValueKey<String>('stream_video_input_surface'),
                                    behavior: HitTestBehavior.opaque,
                                    onPointerDown: (e) => _handlePointerDown(e, videoSize),
                                    onPointerUp: (e) => _handlePointerUp(e, videoSize),
                                    onPointerCancel: _handlePointerCancel,
                                    onPointerMove: (e) => _handlePointerMove(e, videoSize),
                                    onPointerHover: (e) => _handlePointerHover(e, videoSize),
                                    onPointerSignal: _handlePointerSignal,
                                    child: textureId != null
                                        ? Texture(
                                            key: ValueKey<String>('stream_video_texture_$textureId'),
                                            textureId: textureId,
                                            filterQuality: FilterQuality.medium,
                                          )
                                        : _WaitingPlaceholder(
                                            label: widget.store.l10n.streamSessionConnecting,
                                          ),
                                  ),
                                ),
                              );
                            },
                          ),
                        ),
                      );
                    },
                  ),

                  // 2. Virtual Game Keys Overlay (mobile / touch only — never on Desktop)
                  if (_isMobileControls && _showGameKeys)
                    Positioned.fill(
                      child: VirtualKeyOverlay(
                        key: const ValueKey<String>('stream_virtual_key_overlay'),
                        layout: _keyLayout,
                        onKeyDown: (code) =>
                            unawaited(widget.controller.sendVirtualKey(code, down: true)),
                        onKeyUp: (code) =>
                            unawaited(widget.controller.sendVirtualKey(code, down: false)),
                        onMouseClick: (code) =>
                            unawaited(widget.controller.sendVirtualMouseClick(code)),
                        onMouseButton: (code, down) => unawaited(
                          widget.controller.sendVirtualMouseButton(code, down: down),
                        ),
                      ),
                    ),

                  // 3. Reactive overlays (waiting pill, floating HUD, stall recovery)
                  Positioned.fill(
                    child: ListenableBuilder(
                      listenable: Listenable.merge(<Listenable>[widget.store, widget.controller]),
                      builder: (context, _) {
                        final l10n = widget.store.l10n;
                        final tel = widget.controller.telemetry;
                        final textureId = widget.controller.textureId;
                        final stall = widget.store.activeStreamStall;
                        final controllerErr = widget.controller.error;
                        final controllerDisc = widget.controller.disconnectReason;
                        final effectiveStall = stall ??
                            ((!widget.controller.connected &&
                                    ((controllerErr != null && controllerErr.isNotEmpty) ||
                                        (controllerDisc != null && controllerDisc.isNotEmpty)))
                                ? StreamStallAlert(
                                    hostId: widget.host.id,
                                    hostAlias: widget.host.alias,
                                    reason: (controllerErr != null && controllerErr.isNotEmpty)
                                        ? controllerErr
                                        : controllerDisc!,
                                  )
                                : null);
                        final micActive = widget.store.remoteMicStatus.active;
                        return Stack(
                          fit: StackFit.expand,
                          children: [
                            if (textureId != null &&
                                !widget.controller.connected &&
                                effectiveStall == null)
                              Positioned(
                                bottom: 18,
                                left: 0,
                                right: 0,
                                child: IgnorePointer(
                                  child: Center(
                                    child: _FrostedSurface(
                                      palette: p,
                                      borderRadius: BorderRadius.circular(999),
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 12,
                                        vertical: 6,
                                      ),
                                      child: Row(
                                        mainAxisSize: MainAxisSize.min,
                                        children: [
                                          SizedBox(
                                            width: 12,
                                            height: 12,
                                            child: CircularProgressIndicator(
                                              strokeWidth: 1.8,
                                              color: p.accent,
                                            ),
                                          ),
                                          const SizedBox(width: 8),
                                          Text(
                                            l10n.streamSessionWaitingFrame,
                                            style: NdTextStyles.ui(
                                              fontSize: 12,
                                              fontWeight: FontWeight.w500,
                                              color: p.textPrimary,
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                  ),
                                ),
                              ),

                            // Draggable Edge-Docked Floating HUD
                            _buildPositionedHud(p, l10n, tel, micActive, stageSize),

                            // Slim direct-input accessory strip (mobile / touch only)
                            if (_isMobileControls && _softKeyboardOpen)
                              Positioned(
                                left: 10,
                                right: 10,
                                bottom: MediaQuery.viewInsetsOf(context).bottom + 6,
                                child: _buildSoftKeyboardBar(p, l10n),
                              ),

                            // Brief FPS / Minecraft pointer-lock exit hint pill
                            if (!_isMobileControls &&
                                widget.controller.pointerLocked &&
                                _showPointerLockHint)
                              Positioned(
                                bottom: 20,
                                left: 0,
                                right: 0,
                                child: IgnorePointer(
                                  child: Center(
                                    child: _FrostedSurface(
                                      palette: p,
                                      borderRadius: BorderRadius.circular(999),
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 14,
                                        vertical: 7,
                                      ),
                                      child: Text(
                                        !kIsWeb && Platform.isMacOS
                                            ? l10n.t(
                                                '已锁定鼠标 (FPS / MC) · 按 ⌘⌥M 退出锁定',
                                                'Mouse Locked (FPS / MC) · Press Cmd+Option+M to unlock',
                                              )
                                            : l10n.t(
                                                '已锁定鼠标 (FPS / MC) · 按 Ctrl+Alt+M 退出锁定',
                                                'Mouse Locked (FPS / MC) · Press Ctrl+Alt+M to unlock',
                                              ),
                                        style: NdTextStyles.ui(
                                          fontSize: 12,
                                          fontWeight: FontWeight.w500,
                                          color: p.textPrimary,
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                              ),

                            // Integrated Stream Stall / Mobile Disconnect Recovery Overlay
                            if (effectiveStall != null)
                              Positioned.fill(
                                child: _StreamStallRecoveryOverlay(
                                  alert: effectiveStall,
                                  store: widget.store,
                                  toasts: widget.toasts,
                                  host: widget.host,
                                  onDisconnect: _disconnect,
                                  onReconnect: widget.onReconnect,
                                ),
                              ),
                          ],
                        );
                      },
                    ),
                  ),
                ],
              );
            },
          ),
        ),
      ),
      ),
    );
  }

  Widget _buildPositionedHud(
    NdPalette p,
    NdL10n l10n,
    StreamTelemetry tel,
    bool micActive,
    Size stage,
  ) {
    final anchor = _currentAnchorPx(stage);
    final mediaPad = MediaQuery.paddingOf(context);
    final edgeLeft = math.max(12.0, mediaPad.left + 8.0);
    final edgeRight = math.max(12.0, mediaPad.right + 8.0);

    if (_toolbarCollapsed) {
      final isDragging = _dragOffset != null;
      final isRight = !isDragging && _dockEdge == _HudDockEdge.right;
      final isLeft = !isDragging && _dockEdge == _HudDockEdge.left;
      final isBottom = !isDragging && _dockEdge == _HudDockEdge.bottom;

      final orb = _buildFloatingOrb(p, l10n, tel, micActive, stage);

      if (isDragging) {
        return Positioned(
          left: (anchor.dx - 22).clamp(edgeLeft, (stage.width - 54 - mediaPad.right).clamp(edgeLeft, double.infinity)),
          top: (anchor.dy - 22).clamp(38.0, (stage.height - 54 - mediaPad.bottom).clamp(38.0, double.infinity)),
          child: orb,
        );
      }
      if (isRight) {
        return Positioned(
          right: math.max(14.0, mediaPad.right + 8.0),
          top: (anchor.dy - 22).clamp(48.0, (stage.height - 64 - mediaPad.bottom).clamp(48.0, double.infinity)),
          child: orb,
        );
      }
      if (isLeft) {
        return Positioned(
          left: math.max(14.0, mediaPad.left + 8.0),
          top: (anchor.dy - 22).clamp(48.0, (stage.height - 64 - mediaPad.bottom).clamp(48.0, double.infinity)),
          child: orb,
        );
      }
      if (isBottom) {
        return Positioned(
          bottom: math.max(14.0, mediaPad.bottom + 8.0),
          left: edgeLeft,
          right: edgeRight,
          child: Align(
            alignment: Alignment((_edgeFraction * 2 - 1).clamp(-0.82, 0.82), 1.0),
            child: orb,
          ),
        );
      }
      final minTop = _hudMinTop(context);
      return Positioned(
        top: minTop,
        left: math.max(78.0, mediaPad.left + 14.0),
        right: math.max(78.0, mediaPad.right + 14.0),
        child: Align(
          alignment: Alignment((_edgeFraction * 2 - 1).clamp(-0.75, 0.75), -1.0),
          child: orb,
        ),
      );
    }

    // Expanded toolbar: opens gracefully adjacent to the docked edge (or bottom-center
    // when docked at bottom) without blocking the remote top forehead ("上额头").
    final minTop = _hudMinTop(context);
    final expanded = _buildExpandedToolbar(p, l10n, tel, micActive, stage);
    if (_dragOffset != null) {
      return Positioned(
        left: edgeLeft,
        right: edgeRight,
        top: (anchor.dy - 22).clamp(minTop, (stage.height - 62 - mediaPad.bottom).clamp(minTop, double.infinity)),
        child: Align(
          alignment: Alignment(
            ((anchor.dx / stage.width) * 2 - 1).clamp(-1.0, 1.0),
            0.0,
          ),
          child: expanded,
        ),
      );
    }

    switch (_dockEdge) {
      case _HudDockEdge.right:
        return Positioned(
          right: edgeRight,
          left: edgeLeft,
          top: (anchor.dy - 22).clamp(minTop, (stage.height - 64 - mediaPad.bottom).clamp(minTop, double.infinity)),
          child: Align(alignment: Alignment.centerRight, child: expanded),
        );
      case _HudDockEdge.left:
        return Positioned(
          left: edgeLeft,
          right: edgeRight,
          top: (anchor.dy - 22).clamp(minTop, (stage.height - 64 - mediaPad.bottom).clamp(minTop, double.infinity)),
          child: Align(alignment: Alignment.centerLeft, child: expanded),
        );
      case _HudDockEdge.bottom:
        return Positioned(
          bottom: math.max(14.0, mediaPad.bottom + 8.0),
          left: edgeLeft,
          right: edgeRight,
          child: Align(alignment: Alignment.bottomCenter, child: expanded),
        );
      case _HudDockEdge.top:
        return Positioned(
          top: minTop,
          left: edgeLeft,
          right: edgeRight,
          child: Align(alignment: Alignment.topCenter, child: expanded),
        );
    }
  }

  Widget _buildFloatingOrb(
    NdPalette p,
    NdL10n l10n,
    StreamTelemetry tel,
    bool micActive,
    Size stage,
  ) {
    final tooltipText = tel.fps > 0
        ? '${widget.host.alias} · ${tel.fps.round()} FPS · ${l10n.streamExpandToolbar}'
        : '${widget.host.alias} · ${l10n.streamExpandToolbar}';
    final isActive = _pillHovered || _dragOffset != null;

    return Tooltip(
      message: tooltipText,
      child: MouseRegion(
        cursor: _dragOffset != null
            ? SystemMouseCursors.grabbing
            : SystemMouseCursors.click,
        onEnter: (_) => setState(() => _pillHovered = true),
        onExit: (_) => setState(() => _pillHovered = false),
        child: GestureDetector(
          key: const ValueKey<String>('stream_toolbar_collapsed_pill'),
          onTap: _expandToolbar,
          onPanStart: (d) => _onHudDragStart(d, stage),
          onPanUpdate: (d) => _onHudDragUpdate(d, stage),
          onPanEnd: (_) => _onHudDragEnd(stage),
          child: AnimatedScale(
            duration: const Duration(milliseconds: 140),
            scale: isActive ? 1.06 : 1.0,
            child: Container(
              width: 44,
              height: 44,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: p.modalBg.withValues(alpha: p.isDark ? 0.94 : 0.96),
                border: Border.all(
                  color: isActive
                      ? p.accent
                      : p.accent.withValues(alpha: 0.78),
                  width: isActive ? 2.0 : 1.6,
                ),
                boxShadow: <BoxShadow>[
                  BoxShadow(
                    color: Colors.black.withValues(alpha: 0.42),
                    blurRadius: 16,
                    offset: const Offset(0, 4),
                  ),
                  BoxShadow(
                    color: p.accent.withValues(alpha: isActive ? 0.35 : 0.18),
                    blurRadius: 12,
                  ),
                ],
              ),
              child: Stack(
                alignment: Alignment.center,
                children: [
                  // Inner NodeDeck jade-teal brand core
                  Container(
                    width: 30,
                    height: 30,
                    alignment: Alignment.center,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: p.accent,
                    ),
                    child: NdIcon(
                      micActive ? NdIconData.mic : NdIconData.sliders,
                      size: 15,
                      color: Colors.white,
                    ),
                  ),
                  // Crisp connection status indicator dot at top-right rim
                  Positioned(
                    top: 3,
                    right: 3,
                    child: Container(
                      width: 10,
                      height: 10,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: widget.controller.connected ? p.online : p.warning,
                        border: Border.all(color: p.modalBg, width: 1.6),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildSoftKeyboardBar(NdPalette p, NdL10n l10n) {
    Widget keyCap(String label, VoidCallback onTap, {bool latched = false}) {
      return Padding(
        padding: const EdgeInsets.only(right: 6),
        child: _ToolbarChip(
          label: label,
          active: latched,
          onTap: onTap,
        ),
      );
    }

    return _FrostedSurface(
      key: const ValueKey<String>('stream_soft_keyboard_bar'),
      palette: p,
      borderRadius: BorderRadius.circular(10),
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
      child: Row(
        children: [
          Expanded(
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  keyCap('Esc', () => _sendQuickSoftKey(0x1B)),
                  keyCap('Tab', () => _sendQuickSoftKey(0x09)),
                  keyCap(
                    'Ctrl',
                    () => _toggleLatchedSoftMod(0x02, 0x11),
                    latched: (_latchedSoftMods & 0x02) != 0,
                  ),
                  keyCap(
                    'Alt',
                    () => _toggleLatchedSoftMod(0x04, 0x12),
                    latched: (_latchedSoftMods & 0x04) != 0,
                  ),
                  keyCap(
                    'Cmd/Win',
                    () => _toggleLatchedSoftMod(0x08, 0x5B),
                    latched: (_latchedSoftMods & 0x08) != 0,
                  ),
                  keyCap(
                    'Shift',
                    () => _toggleLatchedSoftMod(0x01, 0x10),
                    latched: (_latchedSoftMods & 0x01) != 0,
                  ),
                  keyCap('←', () => _sendQuickSoftKey(0x25)),
                  keyCap('↑', () => _sendQuickSoftKey(0x26)),
                  keyCap('↓', () => _sendQuickSoftKey(0x28)),
                  keyCap('→', () => _sendQuickSoftKey(0x27)),
                  keyCap('Del', () => _sendQuickSoftKey(0x2E)),
                  keyCap('⌫', () => _sendQuickSoftKey(0x08)),
                  keyCap('↵', () => _sendQuickSoftKey(0x0D)),
                ],
              ),
            ),
          ),
          const SizedBox(width: 6),
          _ToolbarChip(
            key: const ValueKey<String>('stream_soft_keyboard_close'),
            icon: NdIconData.close,
            onTap: _toggleSoftKeyboard,
          ),
        ],
      ),
    );
  }

  Widget _buildStatCell(NdPalette p, String label, String value) {
    return Expanded(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            label,
            style: NdTextStyles.ui(
              fontSize: 9.5,
              color: p.textTertiary,
            ),
          ),
          const SizedBox(height: 1),
          Text(
            value,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: NdTextStyles.mono(
              fontSize: 11,
              fontWeight: FontWeight.w600,
              color: p.textPrimary,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildExpandedToolbar(
    NdPalette p,
    NdL10n l10n,
    StreamTelemetry tel,
    bool micActive,
    Size stage,
  ) {
    final telemetryText = tel.formatCompactBadge();
    final cardWidth = math.min(316.0, math.max(240.0, stage.width - 24.0));
    final maxCardHeight = math.max(220.0, stage.height - 96.0);
    final physicalDisplays = _remoteDisplays.where((d) => !d.isVirtual).toList(growable: false);
    final resText = (tel.width > 0 && tel.height > 0) ? '${tel.width}×${tel.height}' : '—';
    final fpsText = tel.fps > 0 ? '${tel.fps.round()} FPS' : '—';
    final rttText = tel.rttMs > 0 ? '${tel.rttMs.round()} ms' : '—';
    final brText = tel.bitrateMbps > 0 ? '${tel.bitrateMbps.toStringAsFixed(1)} Mbps' : '—';
    final codecText = tel.codec.isNotEmpty ? tel.codec : '—';
    final dropText = '${tel.dropped}';

    Widget panelControlTile({
      Key? key,
      required NdIconData icon,
      required String label,
      bool active = false,
      bool busy = false,
      required VoidCallback onTap,
    }) {
      return Expanded(
        child: _ToolbarChip(
          key: key,
          icon: icon,
          label: label,
          active: active,
          busy: busy,
          onTap: onTap,
        ),
      );
    }

    return MouseRegion(
      onEnter: (_) {
        _toolbarHovered = true;
        _cancelAutoHide();
      },
      onExit: (_) {
        _toolbarHovered = false;
        _scheduleAutoHide(const Duration(milliseconds: 2000));
      },
      child: Listener(
        behavior: HitTestBehavior.translucent,
        onPointerDown: (_) => _scheduleAutoHide(),
        child: ConstrainedBox(
        constraints: BoxConstraints(
          maxWidth: cardWidth,
          minWidth: math.min(288.0, cardWidth),
          maxHeight: maxCardHeight,
        ),
        child: _FrostedSurface(
          key: const ValueKey<String>('stream_toolbar_expanded'),
          palette: p,
          borderRadius: BorderRadius.circular(14),
          padding: const EdgeInsets.all(12),
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                // 1. Header: drag handle + status dot + alias + Pin + Collapse
                Row(
                  children: [
                    Expanded(
                      child: GestureDetector(
                        key: const ValueKey<String>('stream_toolbar_drag_handle'),
                        behavior: HitTestBehavior.opaque,
                        onPanStart: (d) => _onHudDragStart(d, stage),
                        onPanUpdate: (d) => _onHudDragUpdate(d, stage),
                        onPanEnd: (_) => _onHudDragEnd(stage),
                        child: MouseRegion(
                          cursor: SystemMouseCursors.grab,
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              _DragGripDots(color: p.textTertiary),
                              const SizedBox(width: 6),
                              NdStatusDot(
                                status: widget.controller.connected
                                    ? NdStatusKind.online
                                    : NdStatusKind.warning,
                                size: 8,
                                glow: widget.controller.connected,
                              ),
                              const SizedBox(width: 7),
                              Expanded(
                                child: Text(
                                  widget.host.alias,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: NdTextStyles.ui(
                                    fontSize: 13,
                                    fontWeight: FontWeight.w600,
                                    color: p.textPrimary,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(width: 6),
                    Tooltip(
                      message: _toolbarPinned ? l10n.streamUnpinToolbar : l10n.streamPinToolbar,
                      child: _ToolbarChip(
                        key: const ValueKey<String>('stream_toolbar_pin_btn'),
                        icon: _toolbarPinned ? NdIconData.pinFilled : NdIconData.pin,
                        active: _toolbarPinned,
                        onTap: _togglePin,
                      ),
                    ),
                    const SizedBox(width: 4),
                    Tooltip(
                      message: l10n.streamCollapseToolbar,
                      child: _ToolbarChip(
                        key: const ValueKey<String>('stream_toolbar_collapse_btn'),
                        icon: _dockEdge == _HudDockEdge.right
                            ? NdIconData.chevronRight
                            : NdIconData.arrowUp,
                        onTap: _collapseToolbar,
                      ),
                    ),
                  ],
                ),

                const SizedBox(height: 10),

                // 2. Telemetry stats card (2-column grid + compact summary badge)
                Container(
                  padding: const EdgeInsets.all(9),
                  decoration: BoxDecoration(
                    color: p.segmentedBg.withValues(alpha: p.isDark ? 0.65 : 0.85),
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(color: p.divider, width: 0.8),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (telemetryText.isNotEmpty) ...[
                        Text(
                          telemetryText,
                          key: const ValueKey<String>('stream_telemetry_badge'),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: NdTextStyles.mono(
                            fontSize: 10.5,
                            fontWeight: FontWeight.w600,
                            color: p.accent,
                          ),
                        ),
                        const SizedBox(height: 6),
                      ],
                      Row(
                        children: [
                          _buildStatCell(p, 'FPS', fpsText),
                          _buildStatCell(p, l10n.t('延迟', 'RTT'), rttText),
                        ],
                      ),
                      const SizedBox(height: 5),
                      Row(
                        children: [
                          _buildStatCell(p, l10n.t('分辨率', 'Resolution'), resText),
                          _buildStatCell(p, l10n.t('码率', 'Bitrate'), brText),
                        ],
                      ),
                      const SizedBox(height: 5),
                      Row(
                        children: [
                          _buildStatCell(p, l10n.t('编码', 'Codec'), codecText),
                          _buildStatCell(p, l10n.t('丢帧', 'Dropped'), dropText),
                        ],
                      ),
                    ],
                  ),
                ),

                const SizedBox(height: 10),

                // 3. Displays section: virtual mode popup + refresh + physical monitor cards
                Container(
                  padding: const EdgeInsets.all(9),
                  decoration: BoxDecoration(
                    color: p.segmentedBg.withValues(alpha: p.isDark ? 0.55 : 0.72),
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(color: p.divider, width: 0.8),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Row(
                        children: [
                          NdIcon(NdIconData.display2, size: 13, color: p.textSecondary),
                          const SizedBox(width: 5),
                          Text(
                            l10n.t('显示器', 'Displays'),
                            style: NdTextStyles.ui(
                              fontSize: 11.5,
                              fontWeight: FontWeight.w600,
                              color: p.textSecondary,
                            ),
                          ),
                          const Spacer(),
                          PopupMenuButton<String>(
                            key: const ValueKey<String>('stream_display_switcher'),
                            tooltip: l10n.streamDisplaySwitcher,
                            color: p.modalBg,
                            surfaceTintColor: Colors.transparent,
                            elevation: 10,
                            offset: const Offset(0, 30),
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(10),
                              side: BorderSide(color: p.border),
                            ),
                            onOpened: () {
                              _popupMenuOpen = true;
                              _cancelAutoHide();
                            },
                            onCanceled: () {
                              _popupMenuOpen = false;
                              _scheduleAutoHide();
                            },
                            onSelected: _switchDisplay,
                            itemBuilder: (_) => <PopupMenuEntry<String>>[
                              _displayMenuItem(p, 'primary', l10n.streamDisplayPrimary),
                              _displayMenuItem(p, 'extend', l10n.streamDisplayExtendVirtual),
                              _displayMenuItem(p, 'virtual_only', l10n.streamDisplayOnlyVirtual),
                            ],
                            child: _ToolbarChip(
                              icon: NdIconData.display2,
                              label: _displayLabel(l10n, _displayMode),
                              active: _displayMode != 'primary',
                              busy: _busyDisplay,
                            ),
                          ),
                          const SizedBox(width: 4),
                          Tooltip(
                            message: l10n.t('刷新显示器列表', 'Refresh displays'),
                            child: _ToolbarChip(
                              key: const ValueKey<String>('stream_displays_refresh_btn'),
                              icon: NdIconData.refresh,
                              busy: _loadingDisplays,
                              onTap: () => unawaited(_refreshRemoteDisplays()),
                            ),
                          ),
                        ],
                      ),
                      if (physicalDisplays.isNotEmpty) ...[
                        const SizedBox(height: 7),
                        for (var i = 0; i < physicalDisplays.length; i++) ...[
                          if (i > 0) const SizedBox(height: 5),
                          Builder(
                            builder: (_) {
                              final d = physicalDisplays[i];
                              final isActive = _displayMode == 'primary' &&
                                  (_activeDisplayId.isNotEmpty
                                      ? d.id == _activeDisplayId
                                      : d.isPrimary);
                              final badge = d.isPrimary
                                  ? l10n.t('主屏', 'Primary')
                                  : l10n.t('外置', 'External');
                              return InkWell(
                                key: ValueKey<String>('stream_physical_display_${d.id}'),
                                borderRadius: BorderRadius.circular(8),
                                onTap: _busyDisplay
                                    ? null
                                    : () => unawaited(_switchPhysicalDisplay(d)),
                                child: Container(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 8,
                                    vertical: 6,
                                  ),
                                  decoration: BoxDecoration(
                                    color: isActive
                                        ? p.accent.withValues(alpha: p.isDark ? 0.18 : 0.12)
                                        : p.modalBg.withValues(alpha: p.isDark ? 0.55 : 0.8),
                                    borderRadius: BorderRadius.circular(8),
                                    border: Border.all(
                                      color: isActive ? p.accent : p.divider,
                                      width: isActive ? 1.2 : 0.8,
                                    ),
                                  ),
                                  child: Row(
                                    children: [
                                      NdIcon(
                                        isActive ? NdIconData.check : NdIconData.display2,
                                        size: 13,
                                        color: isActive ? p.accent : p.textSecondary,
                                      ),
                                      const SizedBox(width: 7),
                                      Expanded(
                                        child: Column(
                                          crossAxisAlignment: CrossAxisAlignment.start,
                                          mainAxisSize: MainAxisSize.min,
                                          children: [
                                            Text(
                                              d.name.isNotEmpty ? d.name : 'Display ${d.id}',
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                              style: NdTextStyles.ui(
                                                fontSize: 11.5,
                                                fontWeight: FontWeight.w600,
                                                color: isActive ? p.accent : p.textPrimary,
                                              ),
                                            ),
                                            Text(
                                              '${d.width}×${d.height}',
                                              style: NdTextStyles.mono(
                                                fontSize: 10,
                                                color: p.textTertiary,
                                              ),
                                            ),
                                          ],
                                        ),
                                      ),
                                      const SizedBox(width: 6),
                                      Container(
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: 5,
                                          vertical: 2,
                                        ),
                                        decoration: BoxDecoration(
                                          color: isActive
                                              ? p.accent.withValues(alpha: 0.22)
                                              : p.segmentedBg,
                                          borderRadius: BorderRadius.circular(4),
                                        ),
                                        child: Text(
                                          badge,
                                          style: NdTextStyles.ui(
                                            fontSize: 9.5,
                                            fontWeight: FontWeight.w600,
                                            color: isActive ? p.accent : p.textSecondary,
                                          ),
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              );
                            },
                          ),
                        ],
                      ],
                    ],
                  ),
                ),

                const SizedBox(height: 10),

                // 4. Controls Grid (Desktop omits virtual soft keyboard & virtual touch gamepad!)
                if (_isMobileControls) ...[
                  Row(
                    children: [
                      panelControlTile(
                        key: const ValueKey<String>('stream_keyboard_toggle'),
                        icon: NdIconData.key,
                        label: l10n.t('键盘', 'Keyboard'),
                        active: _softKeyboardOpen,
                        onTap: _toggleSoftKeyboard,
                      ),
                      const SizedBox(width: 6),
                      panelControlTile(
                        key: const ValueKey<String>('stream_privacy_toggle'),
                        icon: _privacyEnabled ? NdIconData.eyeOff : NdIconData.eye,
                        label: l10n.streamPrivacyShort,
                        active: _privacyEnabled,
                        busy: _busyPrivacy,
                        onTap: _togglePrivacy,
                      ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  Row(
                    children: [
                      panelControlTile(
                        key: const ValueKey<String>('stream_mic_toggle'),
                        icon: micActive ? NdIconData.mic : NdIconData.micOff,
                        label: l10n.streamRemoteMic,
                        active: micActive,
                        busy: _busyMic,
                        onTap: _toggleRemoteMic,
                      ),
                      const SizedBox(width: 6),
                      panelControlTile(
                        key: const ValueKey<String>('stream_game_keys_toggle'),
                        icon: NdIconData.gamepad,
                        label: l10n.streamGameKeys,
                        active: _showGameKeys,
                        onTap: () {
                          setState(() => _showGameKeys = !_showGameKeys);
                          _scheduleAutoHide();
                        },
                      ),
                    ],
                  ),
                  if (_showGameKeys) ...[
                    const SizedBox(height: 6),
                    Row(
                      children: [
                        Expanded(
                          child: PopupMenuButton<String>(
                            key: const ValueKey<String>('stream_game_profile_picker'),
                            tooltip: l10n.t('切换游戏按键配置', 'Switch game key profile'),
                            color: p.modalBg,
                            surfaceTintColor: Colors.transparent,
                            elevation: 10,
                            offset: const Offset(0, 32),
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(10),
                              side: BorderSide(color: p.border),
                            ),
                            onOpened: () {
                              _popupMenuOpen = true;
                              _cancelAutoHide();
                            },
                            onCanceled: () {
                              _popupMenuOpen = false;
                              _scheduleAutoHide();
                            },
                            onSelected: (profileId) {
                              _popupMenuOpen = false;
                              final next = VirtualKeyLayoutRegistry.selectProfileForHost(
                                widget.host.id,
                                profileId,
                              );
                              setState(() => _keyLayout = next);
                              _scheduleAutoHide();
                            },
                            itemBuilder: (_) => <PopupMenuEntry<String>>[
                              for (final prof in VirtualKeyLayoutRegistry.allProfiles())
                                PopupMenuItem<String>(
                                  value: prof.id,
                                  height: 34,
                                  child: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      NdIcon(
                                        prof.id == _keyLayout.id ? NdIconData.check : NdIconData.gamepad,
                                        size: 13.5,
                                        color: prof.id == _keyLayout.id ? p.accent : p.textSecondary,
                                      ),
                                      const SizedBox(width: 8),
                                      Text(
                                        prof.gameTag.isNotEmpty
                                            ? '${prof.name} · ${prof.gameTag}'
                                            : prof.name,
                                        style: NdTextStyles.ui(
                                          fontSize: 12.5,
                                          fontWeight: prof.id == _keyLayout.id
                                              ? FontWeight.w600
                                              : FontWeight.w400,
                                          color: prof.id == _keyLayout.id ? p.accent : p.textPrimary,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                            ],
                            child: _ToolbarChip(
                              icon: NdIconData.gamepad,
                              label: _keyLayout.name,
                              active: true,
                            ),
                          ),
                        ),
                        const SizedBox(width: 6),
                        Tooltip(
                          message: l10n.streamEditKeyLayout,
                          child: _ToolbarChip(
                            key: const ValueKey<String>('stream_edit_key_layout_btn'),
                            icon: NdIconData.edit,
                            onTap: _openKeyEditor,
                          ),
                        ),
                      ],
                    ),
                  ],
                ] else ...[
                  Row(
                    children: [
                      panelControlTile(
                        key: const ValueKey<String>('stream_privacy_toggle'),
                        icon: _privacyEnabled ? NdIconData.eyeOff : NdIconData.eye,
                        label: l10n.streamPrivacyShort,
                        active: _privacyEnabled,
                        busy: _busyPrivacy,
                        onTap: _togglePrivacy,
                      ),
                      const SizedBox(width: 6),
                      panelControlTile(
                        key: const ValueKey<String>('stream_mic_toggle'),
                        icon: micActive ? NdIconData.mic : NdIconData.micOff,
                        label: l10n.streamRemoteMic,
                        active: micActive,
                        busy: _busyMic,
                        onTap: _toggleRemoteMic,
                      ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  Row(
                    children: [
                      panelControlTile(
                        key: const ValueKey<String>('stream_pointer_lock_toggle'),
                        icon: NdIconData.lock,
                        label: widget.controller.pointerLocked
                            ? l10n.t('解除锁鼠', 'Unlock Mouse')
                            : l10n.t('锁鼠模式 (FPS)', 'Mouse Lock (FPS)'),
                        active: widget.controller.pointerLocked,
                        onTap: () => unawaited(_togglePointerLock()),
                      ),
                    ],
                  ),
                ],

                const SizedBox(height: 10),
                Divider(height: 1, thickness: 0.8, color: p.divider),
                const SizedBox(height: 8),

                // 5. Footer: Quick Actions menu + Disconnect
                Row(
                  children: [
                    PopupMenuButton<String>(
                      key: const ValueKey<String>('stream_quick_actions_menu'),
                      tooltip: l10n.streamQuickActions,
                      color: p.modalBg,
                      surfaceTintColor: Colors.transparent,
                      elevation: 10,
                      offset: const Offset(0, -140),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(10),
                        side: BorderSide(color: p.border),
                      ),
                      onOpened: () {
                        _popupMenuOpen = true;
                        _cancelAutoHide();
                      },
                      onCanceled: () {
                        _popupMenuOpen = false;
                        _scheduleAutoHide();
                      },
                      onSelected: _handleQuickAction,
                      itemBuilder: (_) {
                        final hostPlat = widget.host.platform.toLowerCase();
                        final hostIsMac = hostPlat.contains('mac') || hostPlat.contains('darwin');
                        final hostIsLinux = hostPlat.contains('linux');
                        final clientIsApple = !kIsWeb && (Platform.isMacOS || Platform.isIOS);
                        return <PopupMenuEntry<String>>[
                          if (!hostIsMac && !hostIsLinux)
                            _quickActionItem(p, 'ctrl_alt_del', NdIconData.bolt, l10n.streamCtrlAltDel),
                          if (clientIsApple || hostIsMac)
                            _quickActionItem(
                              p,
                              'swap_cmd_ctrl',
                              _swapCmdCtrl ? NdIconData.check : NdIconData.key,
                              l10n.streamSwapCmdCtrl,
                              highlighted: _swapCmdCtrl,
                            ),
                          _quickActionItem(p, 'lock_remote', NdIconData.lock, l10n.lockRemoteScreen),
                          _quickActionItem(p, 'sync_clipboard', NdIconData.copy, l10n.streamSyncClipboard),
                        ];
                      },
                      child: _ToolbarChip(
                        icon: NdIconData.moreHorizontal,
                        label: l10n.streamQuickActions,
                      ),
                    ),
                    const Spacer(),
                    _ToolbarChip(
                      key: const ValueKey<String>('stream_disconnect_btn'),
                      icon: NdIconData.close,
                      label: l10n.streamDisconnect,
                      danger: true,
                      busy: _disconnecting,
                      onTap: _disconnect,
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
      ),
    );
  }

  String _displayLabel(NdL10n l10n, String mode) {
    return switch (StreamPrepareResult.normalizeDisplayMode(mode)) {
      'extend' => l10n.streamDisplayExtendVirtual,
      'virtual_only' => l10n.streamDisplayOnlyVirtual,
      _ => l10n.streamDisplayPrimary,
    };
  }

  PopupMenuItem<String> _displayMenuItem(NdPalette p, String value, String label) {
    final selected = _displayMode == value;
    return PopupMenuItem<String>(
      value: value,
      height: 34,
      child: Row(
        children: [
          SizedBox(
            width: 16,
            child: selected
                ? NdIcon(NdIconData.check, size: 13, color: p.accent)
                : null,
          ),
          const SizedBox(width: 6),
          Text(
            label,
            style: NdTextStyles.ui(
              fontSize: 12.5,
              fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
              color: selected ? p.accent : p.textPrimary,
            ),
          ),
        ],
      ),
    );
  }

  PopupMenuItem<String> _quickActionItem(
    NdPalette p,
    String value,
    NdIconData icon,
    String label, {
    bool highlighted = false,
  }) {
    return PopupMenuItem<String>(
      value: value,
      height: 34,
      child: Row(
        children: [
          NdIcon(
            icon,
            size: 13.5,
            color: highlighted ? p.accent : p.textSecondary,
          ),
          const SizedBox(width: 8),
          Text(
            label,
            style: NdTextStyles.ui(
              fontSize: 12.5,
              fontWeight: highlighted ? FontWeight.w600 : FontWeight.w500,
              color: highlighted ? p.accent : p.textPrimary,
            ),
          ),
        ],
      ),
    );
  }
}

class _FrostedSurface extends StatelessWidget {
  const _FrostedSurface({
    super.key,
    required this.palette,
    required this.borderRadius,
    required this.padding,
    required this.child,
  });

  final NdPalette palette;
  final BorderRadius borderRadius;
  final EdgeInsetsGeometry padding;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return DecoratedBox(
      decoration: BoxDecoration(
        borderRadius: borderRadius,
        boxShadow: <BoxShadow>[
          BoxShadow(
            color: Colors.black.withValues(alpha: palette.isDark ? 0.42 : 0.14),
            blurRadius: 18,
            offset: const Offset(0, 6),
          ),
        ],
      ),
      child: ClipRRect(
        borderRadius: borderRadius,
        child: BackdropFilter(
          filter: ImageFilter.blur(sigmaX: 18, sigmaY: 18),
          child: Container(
            padding: padding,
            decoration: BoxDecoration(
              color: palette.modalBg.withValues(alpha: palette.isDark ? 0.88 : 0.92),
              borderRadius: borderRadius,
              border: Border.all(color: palette.border, width: 1),
            ),
            child: child,
          ),
        ),
      ),
    );
  }
}

class _DragGripDots extends StatelessWidget {
  const _DragGripDots({required this.color});

  final Color color;

  @override
  Widget build(BuildContext context) {
    Widget dot() => Container(
          width: 2.5,
          height: 2.5,
          decoration: BoxDecoration(color: color, shape: BoxShape.circle),
        );
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Row(mainAxisSize: MainAxisSize.min, children: [dot(), const SizedBox(width: 2), dot()]),
        const SizedBox(height: 2.5),
        Row(mainAxisSize: MainAxisSize.min, children: [dot(), const SizedBox(width: 2), dot()]),
        const SizedBox(height: 2.5),
        Row(mainAxisSize: MainAxisSize.min, children: [dot(), const SizedBox(width: 2), dot()]),
      ],
    );
  }
}

class _ToolbarChip extends StatefulWidget {
  const _ToolbarChip({
    super.key,
    this.icon,
    this.label,
    this.active = false,
    this.danger = false,
    this.busy = false,
    this.onTap,
  });

  final NdIconData? icon;
  final String? label;
  final bool active;
  final bool danger;
  final bool busy;
  final VoidCallback? onTap;

  @override
  State<_ToolbarChip> createState() => _ToolbarChipState();
}

class _ToolbarChipState extends State<_ToolbarChip> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    final Color fg;
    final Color iconColor;
    final Color bg;
    final Color border;

    if (widget.danger) {
      fg = _hovered ? Colors.white : p.critical;
      iconColor = fg;
      bg = _hovered
          ? p.critical
          : p.critical.withValues(alpha: p.isDark ? 0.16 : 0.09);
      border = p.critical.withValues(alpha: _hovered ? 0.9 : 0.32);
    } else if (widget.active) {
      fg = p.accent;
      iconColor = p.accent;
      bg = p.accent.withValues(alpha: p.isDark ? (_hovered ? 0.28 : 0.20) : (_hovered ? 0.16 : 0.11));
      border = p.accent.withValues(alpha: 0.42);
    } else {
      fg = p.textPrimary;
      iconColor = _hovered ? p.textPrimary : p.textSecondary;
      bg = _hovered ? p.cardHover : Colors.transparent;
      border = _hovered ? p.border : Colors.transparent;
    }

    final child = MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 110),
        height: 28,
        padding: EdgeInsets.symmetric(
          horizontal: widget.label != null ? 9 : 7,
        ),
        decoration: BoxDecoration(
          color: bg,
          borderRadius: BorderRadius.circular(7),
          border: Border.all(color: border, width: 1),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (widget.busy)
              SizedBox(
                width: 12,
                height: 12,
                child: CircularProgressIndicator(
                  strokeWidth: 1.7,
                  color: iconColor,
                ),
              )
            else if (widget.icon != null)
              NdIcon(
                widget.icon!,
                size: 13.5,
                color: iconColor,
              ),
            if (widget.label != null) ...[
              if (widget.busy || widget.icon != null) const SizedBox(width: 5),
              ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 112),
                child: Text(
                  widget.label!,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: NdTextStyles.ui(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: fg,
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );

    if (widget.onTap == null) return child;
    return GestureDetector(
      onTap: widget.busy ? null : widget.onTap,
      child: child,
    );
  }
}

class _WaitingPlaceholder extends StatelessWidget {
  const _WaitingPlaceholder({required this.label});

  final String label;

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    return Container(
      color: const Color(0xFF0A0A0C),
      alignment: Alignment.center,
      child: _FrostedSurface(
        palette: p,
        borderRadius: BorderRadius.circular(12),
        padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 14),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            SizedBox(
              width: 18,
              height: 18,
              child: CircularProgressIndicator(
                strokeWidth: 2.0,
                color: p.accent,
              ),
            ),
            const SizedBox(width: 12),
            Text(
              label,
              style: NdTextStyles.ui(
                fontSize: 13,
                fontWeight: FontWeight.w500,
                color: p.textPrimary,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _StreamStallRecoveryOverlay extends StatefulWidget {
  const _StreamStallRecoveryOverlay({
    required this.alert,
    required this.store,
    required this.toasts,
    required this.host,
    required this.onDisconnect,
    this.onReconnect,
  });

  final StreamStallAlert alert;
  final NdAppStore store;
  final NdToastController toasts;
  final HostConfig host;
  final Future<void> Function() onDisconnect;
  final Future<void> Function()? onReconnect;

  @override
  State<_StreamStallRecoveryOverlay> createState() =>
      _StreamStallRecoveryOverlayState();
}

class _StreamStallRecoveryOverlayState
    extends State<_StreamStallRecoveryOverlay> {
  bool _reconnecting = false;

  Future<void> _reconnect() async {
    if (_reconnecting) return;
    final l10n = widget.store.l10n;
    setState(() => _reconnecting = true);
    try {
      if (widget.onReconnect != null) {
        widget.store.dismissStreamStall();
        await widget.onReconnect!();
        widget.toasts.ok(l10n.streamReconnectStarted);
      } else {
        final res = await widget.store.reconnectStream(
          hostId: widget.alert.hostId.isNotEmpty ? widget.alert.hostId : widget.host.id,
        );
        widget.toasts.ok(
          res.message.isNotEmpty ? res.message : l10n.streamReconnectStarted,
        );
      }
    } catch (e) {
      widget.toasts.err(e is EngineApiException ? e.message : e.toString());
    } finally {
      if (mounted) setState(() => _reconnecting = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    final l10n = widget.store.l10n;
    final detailParts = <String>[
      if (widget.alert.hostAlias.isNotEmpty) widget.alert.hostAlias,
      if (widget.alert.stallMs != null && widget.alert.stallMs! > 0)
        '${(widget.alert.stallMs! / 1000.0).toStringAsFixed(1)}s',
      if (widget.alert.message.isNotEmpty) widget.alert.message,
    ];

    return Container(
      key: const ValueKey<String>('stream_stall_overlay'),
      color: Colors.black.withValues(alpha: 0.56),
      alignment: Alignment.center,
      padding: const EdgeInsets.all(24),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 420),
        child: _FrostedSurface(
          palette: p,
          borderRadius: NdRadii.modalBorder,
          padding: const EdgeInsets.all(20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 44,
                height: 44,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: p.warning.withValues(alpha: 0.16),
                  shape: BoxShape.circle,
                ),
                child: NdIcon(
                  NdIconData.warning,
                  size: 22,
                  color: p.warning,
                ),
              ),
              const SizedBox(height: 12),
              Text(
                l10n.streamStallOverlayTitle,
                textAlign: TextAlign.center,
                style: NdTextStyles.ui(
                  fontSize: 15.5,
                  fontWeight: FontWeight.w700,
                  color: p.textPrimary,
                ),
              ),
              const SizedBox(height: 6),
              Text(
                detailParts.isNotEmpty
                    ? detailParts.join(' · ')
                    : l10n.streamStallOverlayBody,
                textAlign: TextAlign.center,
                style: NdTextStyles.ui(
                  fontSize: 12.5,
                  color: p.textSecondary,
                ),
              ),
              const SizedBox(height: 16),
              Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  NdButton(
                    key: const ValueKey<String>('stream_stall_reconnect_btn'),
                    icon: NdIconData.refresh,
                    label: _reconnecting
                        ? l10n.reconnectingStream
                        : l10n.reconnectNow,
                    variant: NdButtonVariant.primary,
                    loading: _reconnecting,
                    onPressed: _reconnecting ? null : _reconnect,
                  ),
                  const SizedBox(width: 10),
                  NdButton(
                    key: const ValueKey<String>('stream_stall_disconnect_btn'),
                    icon: NdIconData.close,
                    label: l10n.streamDisconnect,
                    variant: NdButtonVariant.danger,
                    onPressed: () => unawaited(widget.onDisconnect()),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}
