import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:nodedeck_client/nodedeck_client.dart';

/// Session parameters returned by the native `StreamTexturePlugin.createSession`.
@immutable
class StreamTextureSessionInfo {
  const StreamTextureSessionInfo({
    required this.textureId,
    required this.port,
    required this.token,
    this.mode = 'loopback',
    this.supported = true,
  });

  final int textureId;
  final int port;
  final String token;
  final String mode;
  final bool supported;

  bool get isNativeDirect => mode == 'native';

  factory StreamTextureSessionInfo.fromMap(Map<dynamic, dynamic> map) {
    int parseInt(Object? raw, [int fallback = 0]) {
      if (raw is int) return raw;
      if (raw is num) return raw.toInt();
      if (raw is String) return int.tryParse(raw.trim()) ?? fallback;
      return fallback;
    }

    return StreamTextureSessionInfo(
      textureId: parseInt(map['textureId'], -1),
      port: parseInt(map['port'], 0),
      token: (map['token'] ?? '').toString(),
      mode: (map['mode'] ?? 'loopback').toString(),
      supported: map['supported'] != false,
    );
  }
}

/// Abstract platform channel boundary for [StreamTextureController].
///
/// Enables deterministic unit and widget testing without requiring native
/// desktop platform plugins to be registered in `flutter test`.
abstract class StreamTextureChannelAdapter {
  Future<Map<String, dynamic>?> createSession();
  Future<bool> startNativeMoonlight(Map<String, dynamic> params) async => false;
  Future<bool> setPointerLock(bool locked) async => false;
  Future<bool> sendInput(Map<String, dynamic> event);
  Future<void> destroySession({int? textureId});
  Stream<dynamic> events();
}

/// Default production adapter backed by Flutter's `MethodChannel` and
/// `EventChannel` wired to `StreamTexturePlugin` (macOS / Windows / Linux).
class MethodChannelStreamTextureAdapter implements StreamTextureChannelAdapter {
  MethodChannelStreamTextureAdapter({
    MethodChannel? methodChannel,
    EventChannel? eventChannel,
  })  : _methodChannel = methodChannel ?? const MethodChannel(methodChannelName),
        _eventChannel = eventChannel ?? const EventChannel(eventChannelName);

  static const String methodChannelName = 'com.nodedeck.app/stream_texture';
  static const String eventChannelName = 'com.nodedeck.app/stream_texture/events';

  final MethodChannel _methodChannel;
  final EventChannel _eventChannel;

  @override
  Future<Map<String, dynamic>?> createSession() async {
    final raw = await _methodChannel.invokeMethod<dynamic>('createSession');
    if (raw is Map) {
      return raw.map((key, value) => MapEntry(key.toString(), value));
    }
    return null;
  }

  @override
  Future<bool> startNativeMoonlight(Map<String, dynamic> params) async {
    final res = await _methodChannel.invokeMethod<dynamic>('startNativeMoonlight', params);
    return res == true;
  }

  @override
  Future<bool> setPointerLock(bool locked) async {
    try {
      final res = await _methodChannel.invokeMethod<dynamic>(
        'setPointerLock',
        <String, dynamic>{'locked': locked},
      );
      return res == true;
    } on MissingPluginException {
      return false;
    }
  }

  @override
  Future<bool> sendInput(Map<String, dynamic> event) async {
    final res = await _methodChannel.invokeMethod<dynamic>('sendInput', event);
    return res == true;
  }

  @override
  Future<void> destroySession({int? textureId}) async {
    await _methodChannel.invokeMethod<dynamic>(
      'destroySession',
      textureId != null ? <String, dynamic>{'textureId': textureId} : null,
    );
  }

  @override
  Stream<dynamic> events() => _eventChannel.receiveBroadcastStream();
}

/// Reactive controller managing a native `FlutterTexture` session, loopback
/// telemetry updates, and low-latency pointer / keyboard / virtual-key input
/// forwarding to `nodedeck-stream`.
class StreamTextureController extends ChangeNotifier {
  StreamTextureController({
    StreamTextureChannelAdapter? adapter,
    MethodChannel? methodChannel,
    EventChannel? eventChannel,
  }) : _adapter = adapter ??
            MethodChannelStreamTextureAdapter(
              methodChannel: methodChannel,
              eventChannel: eventChannel,
            );

  final StreamTextureChannelAdapter _adapter;

  StreamSubscription<dynamic>? _eventSub;
  int? _textureId;
  int? _port;
  String? _token;
  bool _supported = true;
  bool _connected = false;
  bool _sessionCreated = false;
  bool _pointerLocked = false;
  bool _disposed = false;
  StreamTelemetry _telemetry = const StreamTelemetry();
  String? _error;
  String? _disconnectReason;

  int? get textureId => _textureId;
  int? get port => _port;
  String? get token => _token;
  bool get supported => _supported;
  bool get connected => _connected;
  bool get sessionCreated => _sessionCreated;
  bool get pointerLocked => _pointerLocked;
  bool get isDisposed => _disposed;
  StreamTelemetry get telemetry => _telemetry;
  String? get error => _error;
  String? get disconnectReason => _disconnectReason;

  /// Creates a native `FlutterTexture` + loopback TCP server session.
  ///
  /// Rethrows [MissingPluginException] so callers can cleanly fall back to
  /// external window streaming on platforms without the native texture bridge.
  Future<StreamTextureSessionInfo?> createSession() async {
    if (_disposed) return null;

    _error = null;
    _disconnectReason = null;
    _connected = false;

    final map = await _adapter.createSession();
    if (map == null) {
      _supported = false;
      _notify();
      return null;
    }

    final info = StreamTextureSessionInfo.fromMap(map);
    final validTransport = info.isNativeDirect || (info.port > 0 && info.token.isNotEmpty);
    if (!info.supported || info.textureId < 0 || !validTransport) {
      _supported = false;
      _notify();
      return null;
    }

    _textureId = info.textureId;
    _port = info.port;
    _token = info.token;
    _supported = true;
    _sessionCreated = true;

    final oldSub = _eventSub;
    _eventSub = null;
    if (oldSub != null) {
      unawaited(oldSub.cancel());
    }
    _eventSub = _adapter.events().listen(
      _handleNativeEvent,
      onError: (Object err) {
        if (_disposed) return;
        _error = err.toString();
        _notify();
      },
    );

    _notify();
    return info;
  }

  /// Starts an in-process native Moonlight + hardware MediaCodec session (Android/iOS)
  /// rendering zero-copy onto this controller's `SurfaceTexture`.
  Future<bool> startNativeMoonlight(Map<String, dynamic> params) async {
    if (_disposed || !_sessionCreated) return false;
    return _adapter.startNativeMoonlight(params);
  }

  /// Locks/unlocks the local OS mouse cursor to stream raw relative deltas (`mouse_rel`)
  /// for FPS / Minecraft camera look on Desktop (macOS / Windows / Linux).
  Future<bool> setPointerLock(bool locked) async {
    if (_disposed) return false;
    if (!locked && !_pointerLocked) return false;
    final ok = await _adapter.setPointerLock(locked);
    final next = locked ? ok : false;
    if (_pointerLocked != next) {
      _pointerLocked = next;
      _notify();
    }
    return next;
  }

  /// Applies initial stream resolution/codec metadata from `StreamPrepareResult`
  /// before live telemetry packets arrive.
  void seedMetadata({int width = 1920, int height = 1080, String codec = ''}) {
    if (_disposed) return;
    if (!_telemetry.hasMetrics) {
      _telemetry = _telemetry.copyWith(
        width: width > 0 ? width : 1920,
        height: height > 0 ? height : 1080,
        codec: codec,
      );
      _notify();
    }
  }

  void _handleNativeEvent(dynamic raw) {
    if (_disposed || raw is! Map) return;
    final map = raw.map((key, value) => MapEntry(key.toString(), value));
    final type = (map['type'] ?? '').toString();

    switch (type) {
      case 'connected':
        _connected = true;
        _error = null;
        _disconnectReason = null;
        _notify();
      case 'telemetry':
        Map<String, dynamic>? payload;
        final dataRaw = map['data'];
        if (dataRaw is Map) {
          payload = dataRaw.map((k, v) => MapEntry(k.toString(), v));
        } else if (map['json'] is String) {
          try {
            final decoded = jsonDecode(map['json'] as String);
            if (decoded is Map) {
              payload = decoded.map((k, v) => MapEntry(k.toString(), v));
            }
          } catch (_) {}
        } else {
          payload = map;
        }
        if (payload != null) {
          _telemetry = StreamTelemetry.fromJson(payload);
          _connected = true;
          _error = null;
          _notify();
        }
      case 'disconnected':
        _connected = false;
        _pointerLocked = false;
        _disconnectReason = (map['reason'] ?? 'disconnected').toString();
        _notify();
      case 'pointer_lock':
        bool locked = false;
        if (map['locked'] is bool) {
          locked = map['locked'] as bool;
        } else if (map['json'] is String) {
          try {
            final parsed = jsonDecode(map['json'] as String);
            if (parsed is Map && parsed['locked'] is bool) {
              locked = parsed['locked'] as bool;
            }
          } catch (_) {}
        }
        if (_pointerLocked != locked) {
          _pointerLocked = locked;
          _notify();
        }
      case 'error':
        _error = (map['message'] ?? map['error'] ?? 'Unknown texture error').toString();
        _notify();
      default:
        break;
    }
  }

  /// Sends a raw control/input event (`kind = 3`) to the connected stream client.
  Future<bool> sendInput(Map<String, dynamic> event) async {
    if (_disposed || !_sessionCreated) return false;
    try {
      return await _adapter.sendInput(event);
    } catch (_) {
      return false;
    }
  }

  Future<void> sendMouseAbs({
    required double xNorm,
    required double yNorm,
    int? width,
    int? height,
  }) async {
    final w = (width != null && width > 0)
        ? width
        : (_telemetry.width > 0 ? _telemetry.width : 1920);
    final h = (height != null && height > 0)
        ? height
        : (_telemetry.height > 0 ? _telemetry.height : 1080);
    await sendInput(<String, dynamic>{
      'op': 'mouse_abs',
      'x': xNorm.clamp(0.0, 1.0),
      'y': yNorm.clamp(0.0, 1.0),
      'w': w,
      'h': h,
    });
  }

  Future<void> sendMouseRel({
    required int dx,
    required int dy,
  }) async {
    if (dx == 0 && dy == 0) return;
    await sendInput(<String, dynamic>{
      'op': 'mouse_rel',
      'dx': dx,
      'dy': dy,
    });
  }

  Future<void> sendMouseButton({
    required int button,
    required bool down,
  }) async {
    await sendInput(<String, dynamic>{
      'op': 'mouse_btn',
      'button': button,
      'down': down,
    });
  }

  Future<void> sendScroll({
    required int dx,
    required int dy,
  }) async {
    await sendInput(<String, dynamic>{
      'op': 'scroll',
      'dx': dx,
      'dy': dy,
    });
  }

  Future<void> sendKey({
    required int vk,
    required bool down,
    int mods = 0,
  }) async {
    await sendInput(<String, dynamic>{
      'op': 'key',
      'vk': vk,
      'down': down,
      'mods': mods,
      'extended': isExtendedVk(vk),
    });
  }

  Future<void> sendText(String text) async {
    if (text.isEmpty) return;
    await sendInput(<String, dynamic>{
      'op': 'text',
      'text': text,
    });
  }

  Future<void> releaseAllModifiers() async {
    await sendInput(<String, dynamic>{'op': 'release_all'});
  }

  Future<void> sendCtrlAltDel() async {
    const int vkCtrl = 0x11;
    const int vkAlt = 0x12;
    const int vkDel = 0x2E;
    const int modsCtrlAlt = 0x02 | 0x04;
    await sendKey(vk: vkCtrl, down: true, mods: 0x02);
    await sendKey(vk: vkAlt, down: true, mods: modsCtrlAlt);
    await sendKey(vk: vkDel, down: true, mods: modsCtrlAlt);
    await sendKey(vk: vkDel, down: false, mods: modsCtrlAlt);
    await sendKey(vk: vkAlt, down: false, mods: 0x02);
    await sendKey(vk: vkCtrl, down: false, mods: 0);
  }

  /// Forwards a `VirtualKeyOverlay` key code (e.g. `KeyW`, `Space`, `Ctrl+KeyC`).
  Future<void> sendVirtualKey(String keyCode, {required bool down}) async {
    if (keyCode.isEmpty) return;
    if (keyCode.startsWith('Ctrl+')) {
      final sub = keyCode.substring(5);
      final subVk = virtualKeyCodeToWindowsVk(sub);
      if (subVk == null) return;
      if (down) {
        await sendKey(vk: 0x11, down: true, mods: 0x02);
        await sendKey(vk: subVk, down: true, mods: 0x02);
      } else {
        await sendKey(vk: subVk, down: false, mods: 0x02);
        await sendKey(vk: 0x11, down: false, mods: 0);
      }
      return;
    }

    final vk = virtualKeyCodeToWindowsVk(keyCode);
    if (vk != null) {
      await sendKey(vk: vk, down: down, mods: 0);
    }
  }

  Future<void> sendVirtualMouseButton(String keyCode, {required bool down}) async {
    switch (keyCode) {
      case 'MouseLeft':
        await sendMouseButton(button: 1, down: down);
      case 'MouseMiddle':
        await sendMouseButton(button: 2, down: down);
      case 'MouseRight':
        await sendMouseButton(button: 3, down: down);
      case 'MouseWheel':
        if (down) {
          await sendScroll(dx: 0, dy: -120);
        }
      default:
        break;
    }
  }

  Future<void> sendVirtualMouseClick(String keyCode) async {
    switch (keyCode) {
      case 'MouseLeft':
        await sendMouseButton(button: 1, down: true);
        await sendMouseButton(button: 1, down: false);
      case 'MouseMiddle':
        await sendMouseButton(button: 2, down: true);
        await sendMouseButton(button: 2, down: false);
      case 'MouseRight':
        await sendMouseButton(button: 3, down: true);
        await sendMouseButton(button: 3, down: false);
      case 'MouseWheel':
        await sendScroll(dx: 0, dy: -120);
      default:
        break;
    }
  }

  /// Sends stop packet, closes loopback server, and unregisters native texture.
  Future<void> destroySession() async {
    final hadSession = _sessionCreated;
    final tid = _textureId;
    _sessionCreated = false;
    _connected = false;
    _textureId = null;
    _port = null;
    _token = null;

    final sub = _eventSub;
    _eventSub = null;
    if (sub != null) {
      unawaited(sub.cancel());
    }

    if (hadSession) {
      try {
        await _adapter.destroySession(textureId: tid);
      } catch (_) {}
    }
    _notify();
  }

  void _notify() {
    if (!_disposed) {
      notifyListeners();
    }
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    unawaited(_eventSub?.cancel());
    _eventSub = null;
    if (_sessionCreated) {
      final tid = _textureId;
      _sessionCreated = false;
      _textureId = null;
      unawaited(_adapter.destroySession(textureId: tid).catchError((Object _) {}));
    }
    super.dispose();
  }

  // ---------------------------------------------------------------------------
  // Windows Virtual-Key Mapping Helpers
  // ---------------------------------------------------------------------------

  /// Computes a modifier bitmask (`1=Shift, 2=Ctrl, 4=Alt, 8=Meta`) with
  /// optional macOS Cmd <-> Ctrl swap.
  static int modifierMaskFromKeyboard(
    HardwareKeyboard keyboard, {
    bool swapCmdCtrl = false,
  }) {
    final shift = keyboard.isShiftPressed;
    final alt = keyboard.isAltPressed;
    final ctrl = swapCmdCtrl ? keyboard.isMetaPressed : keyboard.isControlPressed;
    final meta = swapCmdCtrl ? keyboard.isControlPressed : keyboard.isMetaPressed;
    var mask = 0;
    if (shift) mask |= 0x01;
    if (ctrl) mask |= 0x02;
    if (alt) mask |= 0x04;
    if (meta) mask |= 0x08;
    return mask;
  }

  /// Returns `true` when Win32 `vk` requires the Moonlight `MODIFIER_EXTENDED` flag.
  static bool isExtendedVk(int vk) {
    return (vk >= 0x21 && vk <= 0x28) ||
        vk == 0x2C ||
        vk == 0x2D ||
        vk == 0x2E ||
        vk == 0x5B ||
        vk == 0x5C ||
        vk == 0x5D ||
        vk == 0x6F ||
        vk == 0xA1 ||
        vk == 0xA3 ||
        vk == 0xA5;
  }

  /// Maps a single printable ASCII character to a Win32 Virtual-Key (`VK_*`)
  /// code (used when combining direct soft-keyboard characters with a latched
  /// modifier such as `Ctrl`, `Alt`, or `Cmd/Win`).
  static int? asciiCharToWindowsVk(String ch) {
    if (ch.length != 1) return null;
    final code = ch.codeUnitAt(0);
    if (code >= 0x61 && code <= 0x7A) {
      // a-z -> VK_A..VK_Z (0x41..0x5A)
      return code - 0x20;
    }
    if (code >= 0x41 && code <= 0x5A) {
      return code;
    }
    if (code >= 0x30 && code <= 0x39) {
      return code;
    }
    return switch (ch) {
      ' ' => 0x20,
      ';' || ':' => 0xBA,
      '=' || '+' => 0xBB,
      ',' || '<' => 0xBC,
      '-' || '_' => 0xBD,
      '.' || '>' => 0xBE,
      '/' || '?' => 0xBF,
      '`' || '~' => 0xC0,
      '[' || '{' => 0xDB,
      '\\' || '|' => 0xDC,
      ']' || '}' => 0xDD,
      "'" || '"' => 0xDE,
      _ => null,
    };
  }

  /// Resolves a [KeyEvent] to a Win32 Virtual-Key (`VK_*`) code, checking
  /// [KeyEvent.logicalKey] first and falling back to [KeyEvent.physicalKey]
  /// (critical on iPadOS/iOS hardware keyboards and IME states).
  static int? keyEventToWindowsVk(
    KeyEvent event, {
    bool swapCmdCtrl = false,
  }) {
    return logicalKeyToWindowsVk(event.logicalKey, swapCmdCtrl: swapCmdCtrl) ??
        physicalKeyToWindowsVk(event.physicalKey, swapCmdCtrl: swapCmdCtrl);
  }

  /// Fallback mapping from [PhysicalKeyboardKey] to a Win32 Virtual-Key (`VK_*`)
  /// code when [LogicalKeyboardKey] does not map cleanly (e.g. non-Latin IME or iPadOS).
  static int? physicalKeyToWindowsVk(
    PhysicalKeyboardKey key, {
    bool swapCmdCtrl = false,
  }) {
    if (key == PhysicalKeyboardKey.controlLeft || key == PhysicalKeyboardKey.controlRight) {
      return swapCmdCtrl ? 0x5B : 0x11;
    }
    if (key == PhysicalKeyboardKey.metaLeft || key == PhysicalKeyboardKey.metaRight) {
      return swapCmdCtrl ? 0x11 : 0x5B;
    }
    if (key == PhysicalKeyboardKey.shiftLeft || key == PhysicalKeyboardKey.shiftRight) {
      return 0x10;
    }
    if (key == PhysicalKeyboardKey.altLeft || key == PhysicalKeyboardKey.altRight) {
      return 0x12;
    }

    final letters = <PhysicalKeyboardKey, int>{
      PhysicalKeyboardKey.keyA: 0x41,
      PhysicalKeyboardKey.keyB: 0x42,
      PhysicalKeyboardKey.keyC: 0x43,
      PhysicalKeyboardKey.keyD: 0x44,
      PhysicalKeyboardKey.keyE: 0x45,
      PhysicalKeyboardKey.keyF: 0x46,
      PhysicalKeyboardKey.keyG: 0x47,
      PhysicalKeyboardKey.keyH: 0x48,
      PhysicalKeyboardKey.keyI: 0x49,
      PhysicalKeyboardKey.keyJ: 0x4A,
      PhysicalKeyboardKey.keyK: 0x4B,
      PhysicalKeyboardKey.keyL: 0x4C,
      PhysicalKeyboardKey.keyM: 0x4D,
      PhysicalKeyboardKey.keyN: 0x4E,
      PhysicalKeyboardKey.keyO: 0x4F,
      PhysicalKeyboardKey.keyP: 0x50,
      PhysicalKeyboardKey.keyQ: 0x51,
      PhysicalKeyboardKey.keyR: 0x52,
      PhysicalKeyboardKey.keyS: 0x53,
      PhysicalKeyboardKey.keyT: 0x54,
      PhysicalKeyboardKey.keyU: 0x55,
      PhysicalKeyboardKey.keyV: 0x56,
      PhysicalKeyboardKey.keyW: 0x57,
      PhysicalKeyboardKey.keyX: 0x58,
      PhysicalKeyboardKey.keyY: 0x59,
      PhysicalKeyboardKey.keyZ: 0x5A,
      PhysicalKeyboardKey.digit0: 0x30,
      PhysicalKeyboardKey.digit1: 0x31,
      PhysicalKeyboardKey.digit2: 0x32,
      PhysicalKeyboardKey.digit3: 0x33,
      PhysicalKeyboardKey.digit4: 0x34,
      PhysicalKeyboardKey.digit5: 0x35,
      PhysicalKeyboardKey.digit6: 0x36,
      PhysicalKeyboardKey.digit7: 0x37,
      PhysicalKeyboardKey.digit8: 0x38,
      PhysicalKeyboardKey.digit9: 0x39,
      PhysicalKeyboardKey.f1: 0x70,
      PhysicalKeyboardKey.f2: 0x71,
      PhysicalKeyboardKey.f3: 0x72,
      PhysicalKeyboardKey.f4: 0x73,
      PhysicalKeyboardKey.f5: 0x74,
      PhysicalKeyboardKey.f6: 0x75,
      PhysicalKeyboardKey.f7: 0x76,
      PhysicalKeyboardKey.f8: 0x77,
      PhysicalKeyboardKey.f9: 0x78,
      PhysicalKeyboardKey.f10: 0x79,
      PhysicalKeyboardKey.f11: 0x7A,
      PhysicalKeyboardKey.f12: 0x7B,
      PhysicalKeyboardKey.backspace: 0x08,
      PhysicalKeyboardKey.tab: 0x09,
      PhysicalKeyboardKey.enter: 0x0D,
      PhysicalKeyboardKey.numpadEnter: 0x0D,
      PhysicalKeyboardKey.capsLock: 0x14,
      PhysicalKeyboardKey.escape: 0x1B,
      PhysicalKeyboardKey.space: 0x20,
      PhysicalKeyboardKey.pageUp: 0x21,
      PhysicalKeyboardKey.pageDown: 0x22,
      PhysicalKeyboardKey.end: 0x23,
      PhysicalKeyboardKey.home: 0x24,
      PhysicalKeyboardKey.arrowLeft: 0x25,
      PhysicalKeyboardKey.arrowUp: 0x26,
      PhysicalKeyboardKey.arrowRight: 0x27,
      PhysicalKeyboardKey.arrowDown: 0x28,
      PhysicalKeyboardKey.printScreen: 0x2C,
      PhysicalKeyboardKey.insert: 0x2D,
      PhysicalKeyboardKey.delete: 0x2E,
      PhysicalKeyboardKey.numpad0: 0x60,
      PhysicalKeyboardKey.numpad1: 0x61,
      PhysicalKeyboardKey.numpad2: 0x62,
      PhysicalKeyboardKey.numpad3: 0x63,
      PhysicalKeyboardKey.numpad4: 0x64,
      PhysicalKeyboardKey.numpad5: 0x65,
      PhysicalKeyboardKey.numpad6: 0x66,
      PhysicalKeyboardKey.numpad7: 0x67,
      PhysicalKeyboardKey.numpad8: 0x68,
      PhysicalKeyboardKey.numpad9: 0x69,
      PhysicalKeyboardKey.numpadMultiply: 0x6A,
      PhysicalKeyboardKey.numpadAdd: 0x6B,
      PhysicalKeyboardKey.numpadSubtract: 0x6D,
      PhysicalKeyboardKey.numpadDecimal: 0x6E,
      PhysicalKeyboardKey.numpadDivide: 0x6F,
      PhysicalKeyboardKey.semicolon: 0xBA,
      PhysicalKeyboardKey.equal: 0xBB,
      PhysicalKeyboardKey.comma: 0xBC,
      PhysicalKeyboardKey.minus: 0xBD,
      PhysicalKeyboardKey.period: 0xBE,
      PhysicalKeyboardKey.slash: 0xBF,
      PhysicalKeyboardKey.backquote: 0xC0,
      PhysicalKeyboardKey.bracketLeft: 0xDB,
      PhysicalKeyboardKey.backslash: 0xDC,
      PhysicalKeyboardKey.bracketRight: 0xDD,
      PhysicalKeyboardKey.quote: 0xDE,
    };
    return letters[key];
  }

  /// Maps Flutter [LogicalKeyboardKey] to a Win32 Virtual-Key (`VK_*`) code.
  static int? logicalKeyToWindowsVk(
    LogicalKeyboardKey key, {
    bool swapCmdCtrl = false,
  }) {
    // Modifier keys (with optional Cmd <-> Ctrl swap)
    if (key == LogicalKeyboardKey.controlLeft || key == LogicalKeyboardKey.controlRight) {
      return swapCmdCtrl ? 0x5B : 0x11;
    }
    if (key == LogicalKeyboardKey.metaLeft || key == LogicalKeyboardKey.metaRight) {
      return swapCmdCtrl ? 0x11 : 0x5B;
    }
    if (key == LogicalKeyboardKey.shiftLeft || key == LogicalKeyboardKey.shiftRight) {
      return 0x10;
    }
    if (key == LogicalKeyboardKey.altLeft || key == LogicalKeyboardKey.altRight) {
      return 0x12;
    }

    // Letters A-Z (ASCII 0x41..0x5A)
    final keyId = key.keyId;
    if (keyId >= LogicalKeyboardKey.keyA.keyId && keyId <= LogicalKeyboardKey.keyZ.keyId) {
      return 0x41 + (keyId - LogicalKeyboardKey.keyA.keyId);
    }
    // Digits 0-9 (ASCII 0x30..0x39)
    if (keyId >= LogicalKeyboardKey.digit0.keyId && keyId <= LogicalKeyboardKey.digit9.keyId) {
      return 0x30 + (keyId - LogicalKeyboardKey.digit0.keyId);
    }
    // Function keys F1-F12 (0x70..0x7B)
    if (keyId >= LogicalKeyboardKey.f1.keyId && keyId <= LogicalKeyboardKey.f12.keyId) {
      return 0x70 + (keyId - LogicalKeyboardKey.f1.keyId);
    }

    final special = <LogicalKeyboardKey, int>{
      LogicalKeyboardKey.backspace: 0x08,
      LogicalKeyboardKey.tab: 0x09,
      LogicalKeyboardKey.enter: 0x0D,
      LogicalKeyboardKey.numpadEnter: 0x0D,
      LogicalKeyboardKey.capsLock: 0x14,
      LogicalKeyboardKey.escape: 0x1B,
      LogicalKeyboardKey.space: 0x20,
      LogicalKeyboardKey.pageUp: 0x21,
      LogicalKeyboardKey.pageDown: 0x22,
      LogicalKeyboardKey.end: 0x23,
      LogicalKeyboardKey.home: 0x24,
      LogicalKeyboardKey.arrowLeft: 0x25,
      LogicalKeyboardKey.arrowUp: 0x26,
      LogicalKeyboardKey.arrowRight: 0x27,
      LogicalKeyboardKey.arrowDown: 0x28,
      LogicalKeyboardKey.printScreen: 0x2C,
      LogicalKeyboardKey.insert: 0x2D,
      LogicalKeyboardKey.delete: 0x2E,
      LogicalKeyboardKey.numpad0: 0x60,
      LogicalKeyboardKey.numpad1: 0x61,
      LogicalKeyboardKey.numpad2: 0x62,
      LogicalKeyboardKey.numpad3: 0x63,
      LogicalKeyboardKey.numpad4: 0x64,
      LogicalKeyboardKey.numpad5: 0x65,
      LogicalKeyboardKey.numpad6: 0x66,
      LogicalKeyboardKey.numpad7: 0x67,
      LogicalKeyboardKey.numpad8: 0x68,
      LogicalKeyboardKey.numpad9: 0x69,
      LogicalKeyboardKey.numpadMultiply: 0x6A,
      LogicalKeyboardKey.numpadAdd: 0x6B,
      LogicalKeyboardKey.numpadSubtract: 0x6D,
      LogicalKeyboardKey.numpadDecimal: 0x6E,
      LogicalKeyboardKey.numpadDivide: 0x6F,
      LogicalKeyboardKey.semicolon: 0xBA,
      LogicalKeyboardKey.equal: 0xBB,
      LogicalKeyboardKey.comma: 0xBC,
      LogicalKeyboardKey.minus: 0xBD,
      LogicalKeyboardKey.period: 0xBE,
      LogicalKeyboardKey.slash: 0xBF,
      LogicalKeyboardKey.backquote: 0xC0,
      LogicalKeyboardKey.bracketLeft: 0xDB,
      LogicalKeyboardKey.backslash: 0xDC,
      LogicalKeyboardKey.bracketRight: 0xDD,
      LogicalKeyboardKey.quoteSingle: 0xDE,
    };
    return special[key];
  }

  /// Maps a virtual overlay key string (e.g. `KeyW`, `Space`, `ShiftLeft`) to VK.
  static int? virtualKeyCodeToWindowsVk(String code) {
    if (code.length == 4 && code.startsWith('Key')) {
      final ch = code.codeUnitAt(3);
      if (ch >= 0x41 && ch <= 0x5A) return ch;
    }
    if (code.startsWith('KeyF') && code.length >= 5) {
      final fNum = int.tryParse(code.substring(4));
      if (fNum != null && fNum >= 1 && fNum <= 12) return 0x6F + fNum;
    }
    if (code.startsWith('Digit') && code.length == 6) {
      final d = code.codeUnitAt(5);
      if (d >= 0x30 && d <= 0x39) return d;
    }
    const table = <String, int>{
      'ShiftLeft': 0x10,
      'ShiftRight': 0x10,
      'ControlLeft': 0x11,
      'ControlRight': 0x11,
      'AltLeft': 0x12,
      'AltRight': 0x12,
      'MetaLeft': 0x5B,
      'MetaRight': 0x5C,
      'Space': 0x20,
      'Escape': 0x1B,
      'Tab': 0x09,
      'Enter': 0x0D,
      'Backspace': 0x08,
      'Delete': 0x2E,
      'ArrowLeft': 0x25,
      'ArrowUp': 0x26,
      'ArrowRight': 0x27,
      'ArrowDown': 0x28,
    };
    return table[code];
  }
}
