import 'dart:async';
import 'dart:convert';

import 'package:flutter/gestures.dart';
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nodedeck_client/nodedeck_client.dart';
import 'package:nodedeck_flutter/core/direct_soft_keyboard.dart';
import 'package:nodedeck_flutter/features/mobile_controls/key_layout_editor_view.dart';
import 'package:nodedeck_flutter/features/mobile_controls/virtual_key_models.dart';
import 'package:nodedeck_flutter/features/session/stream_session_view.dart';
import 'package:nodedeck_flutter/features/session/stream_texture_controller.dart';
import 'package:nodedeck_flutter/shell/desktop_shell.dart';
import 'package:nodedeck_ui/nodedeck_ui.dart';

class _FakeTextureAdapter implements StreamTextureChannelAdapter {
  _FakeTextureAdapter({
    this.textureId = 42,
    this.port = 51234,
    this.throwMissingPlugin = false,
  });

  final int textureId;
  final int port;
  final String token = '0123456789abcdef0123456789abcdef';
  final bool supported = true;
  final bool throwMissingPlugin;

  final StreamController<dynamic> eventController =
      StreamController<dynamic>.broadcast();
  final List<Map<String, dynamic>> sentInputs = <Map<String, dynamic>>[];
  final List<bool> pointerLockCalls = <bool>[];
  int createCalls = 0;
  int destroyCalls = 0;

  @override
  Future<Map<String, dynamic>?> createSession() async {
    createCalls++;
    if (throwMissingPlugin) {
      throw MissingPluginException('No implementation found for createSession');
    }
    return <String, dynamic>{
      'textureId': textureId,
      'port': port,
      'token': token,
      'supported': supported,
    };
  }

  @override
  Future<bool> startNativeMoonlight(Map<String, dynamic> params) async => true;

  @override
  Future<bool> setPointerLock(bool locked) async {
    pointerLockCalls.add(locked);
    return locked;
  }

  @override
  Future<bool> sendInput(Map<String, dynamic> event) async {
    sentInputs.add(Map<String, dynamic>.from(event));
    return true;
  }

  @override
  Future<void> destroySession({int? textureId}) async {
    destroyCalls++;
  }

  @override
  Stream<dynamic> events() => eventController.stream;

  void emitEvent(Map<String, dynamic> event) {
    if (!eventController.isClosed) {
      eventController.add(event);
    }
  }

  Future<void> close() => eventController.close();
}

class _RecordedCall {
  const _RecordedCall(this.method, this.path, this.body);
  final String method;
  final String path;
  final Map<String, dynamic>? body;
}

class _MockStreamTransport implements EngineTransport {
  _MockStreamTransport({
    this.prepareMode = 'embedded_texture',
  });

  String prepareMode;
  final List<_RecordedCall> calls = <_RecordedCall>[];
  final StreamController<EngineEvent> _events =
      StreamController<EngineEvent>.broadcast();

  bool _privacyActive = false;
  bool _micActive = false;

  void emitEvent(String type, Map<String, dynamic> data) {
    _events.add(
      EngineEvent(
        type: type,
        data: data,
        receivedAt: DateTime.now(),
      ),
    );
  }

  Map<String, dynamic> _stateJson() => <String, dynamic>{
        'host_platform': 'macos',
        'settings': <String, dynamic>{
          'language': 'zh',
          'mesh_routing_mode': 'latency',
          'theme': 'dark',
          'accepted_terms_version': NdAppStore.currentTermsVersion,
        },
        'account': <String, dynamic>{
          'logged_in': true,
          'username': 'dev',
          'display_name': 'Dev',
          'virtual_ip': '10.144.0.10',
          'daemon_running': true,
        },
        'local_host': <String, dynamic>{
          'available': true,
          'running': true,
          'encoder': 'auto',
          'port': 47989,
          'full_ready': true,
        },
        'hosts': <Map<String, dynamic>>[
          <String, dynamic>{
            'id': 'h-win-workstation',
            'alias': 'Win-RTX4090',
            'hostname': '10.144.0.42',
            'virtual_ip': '10.144.0.42',
            'ssh_user': 'admin',
            'ssh_port': 22,
            'http_port': 47989,
            'source': 'account',
            'device_id': 'dev-win-4090',
            'platform': 'windows',
            'resolution': '1080p',
            'fps': 60,
            'privacy_screen': _privacyActive,
          },
        ],
        'probes': <String, dynamic>{
          'h-win-workstation': <String, dynamic>{
            'host_id': 'h-win-workstation',
            'online': true,
            'ssh_reachable': true,
            'mesh_reachable': true,
            'sunshine_reachable': true,
            'sunshine_paired': true,
            'is_p2p': true,
            'route_badge': 'P2P',
            'latency_ms': 8.2,
          },
        },
        'port_forwards': const <Map<String, dynamic>>[],
        'active_forward_ids': const <String>[],
        'update': const <String, dynamic>{
          'current_version': '4.0.0',
          'latest_version': '4.0.0',
          'has_update': false,
          'state': 'up_to_date',
        },
      };

  @override
  Future<Map<String, dynamic>> call(
    String method,
    String path, [
    Map<String, dynamic>? body,
  ]) async {
    calls.add(_RecordedCall(method, path, body == null ? null : Map<String, dynamic>.from(body)));
    if (path.startsWith('/api/hosts/displays')) {
      return const <String, dynamic>{
        'ok': true,
        'os': 'macos',
        'privacy_active': false,
        'virtual_display_active': false,
        'virtual_display_supported': true,
        'active_display_id': '1',
        'displays': <Map<String, dynamic>>[
          <String, dynamic>{
            'id': '1',
            'name': 'Built-in Retina Display',
            'width': 1728,
            'height': 1117,
            'is_virtual': false,
            'is_primary': true,
            'is_builtin': true,
            'supports_backlight': true,
          },
          <String, dynamic>{
            'id': '2',
            'name': 'P275MV',
            'width': 1920,
            'height': 1080,
            'is_virtual': false,
            'is_primary': false,
            'is_builtin': false,
            'supports_backlight': false,
          },
        ],
      };
    }
    switch (path) {
      case '/api/state':
        return _stateJson();
      case '/api/lan/peers':
        return const <String, dynamic>{
          'ok': true,
          'peers': <Map<String, dynamic>>[],
          'pending_requests': <Map<String, dynamic>>[],
        };
      case '/api/stream/prepare':
        return <String, dynamic>{
          'ok': true,
          'mode': prepareMode,
          'session_id': 'sess-001',
          'host_id': body?['host_id'] ?? 'h-win-workstation',
          'host_alias': 'Win-RTX4090',
          'texture_port': body?['texture_port'] ?? 51234,
          'width': 1920,
          'height': 1080,
          'fps': 60,
          'codec': 'HEVC',
          'display_mode': body?['secondary_display'] == true ? 'extend' : 'primary',
          'message': prepareMode == 'external_window'
              ? 'External stream window launched'
              : 'Embedded texture stream ready',
        };
      case '/api/stream/start':
        return const <String, dynamic>{
          'ok': true,
          'message': 'External stream started',
        };
      case '/api/stream/teardown':
        _micActive = false;
        return const <String, dynamic>{'ok': true};
      case '/api/stream/stop':
        _micActive = false;
        return const <String, dynamic>{'ok': true};
      case '/api/stream/reconnect':
        return const <String, dynamic>{
          'ok': true,
          'message': 'Reconnecting stream',
        };
      case '/api/stream/switch-display':
        return <String, dynamic>{
          'ok': true,
          'virtual_display_active': body?['mode'] != 'primary' && body?['mode'] != 'physical',
          'virtual_display_mode': body?['mode'] ?? 'primary',
          'active_display_id': body?['display_id'] ?? '1',
          'displays': const <Map<String, dynamic>>[
            <String, dynamic>{
              'id': '1',
              'name': 'Built-in Retina Display',
              'width': 1728,
              'height': 1117,
              'is_virtual': false,
              'is_primary': true,
              'is_builtin': true,
              'supports_backlight': true,
            },
            <String, dynamic>{
              'id': '2',
              'name': 'P275MV',
              'width': 1920,
              'height': 1080,
              'is_virtual': false,
              'is_primary': false,
              'is_builtin': false,
              'supports_backlight': false,
            },
          ],
          'message': 'Display switched to ${body?['mode']}',
        };
      case '/api/hosts/privacy':
        _privacyActive = body?['enabled'] == true;
        return <String, dynamic>{
          'ok': true,
          'privacy_active': _privacyActive,
          'state': _stateJson(),
        };
      case '/api/stream/mic/start':
        _micActive = true;
        return <String, dynamic>{
          'ok': true,
          'active': true,
          'host_id': body?['host_id'] ?? 'h-win-workstation',
          'codec': 'opus',
          'sample_rate': 48000,
        };
      case '/api/stream/mic/stop':
        _micActive = false;
        return const <String, dynamic>{
          'ok': true,
          'active': false,
        };
      case '/api/stream/mic/status':
        return <String, dynamic>{
          'ok': true,
          'active': _micActive,
        };
      case '/api/hosts/lock-screen':
        return const <String, dynamic>{
          'ok': true,
          'message': 'Remote screen locked',
        };
      default:
        return const <String, dynamic>{'ok': true};
    }
  }

  @override
  Stream<EngineEvent> events() => _events.stream;

  @override
  Future<void> dispose() async {
    await _events.close();
  }
}

void main() {
  testWidgets(
    'StreamSessionView renders Texture, live telemetry HUD, collapsible toolbar, privacy/mic/display/game-keys, input forwarding, stall overlay, and teardown',
    (WidgetTester tester) async {
      tester.view.physicalSize = const Size(1440, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final transport = _MockStreamTransport();
      final store = NdAppStore(transport);
      await store.initialize();
      addTearDown(() async {
        store.dispose();
        await transport.dispose();
      });

      final adapter = _FakeTextureAdapter(textureId: 42);
      final controller = StreamTextureController(adapter: adapter);
      await controller.createSession();
      addTearDown(() async {
        controller.dispose();
        await adapter.close();
      });

      final toasts = NdToastController();
      addTearDown(toasts.dispose);

      var disconnectedCount = 0;
      final host = store.selectedHost!;

      await tester.pumpWidget(
        MaterialApp(
          theme: NdTheme.dark(),
          home: Scaffold(
            body: NdToastHost(
              controller: toasts,
              topOffset: 64.0,
              child: StreamSessionView(
                store: store,
                toasts: toasts,
                host: host,
                controller: controller,
                enableMobileControlsOverride: true,
                onDisconnect: () => disconnectedCount++,
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      // 1. Renders Texture(textureId: 42) inside full-bleed dark stage
      final textureFinder = find.byType(Texture);
      expect(textureFinder, findsOneWidget);
      final textureWidget = tester.widget<Texture>(textureFinder);
      expect(textureWidget.textureId, 42);
      expect(find.text('Win-RTX4090'), findsOneWidget);

      // 2. Live telemetry HUD updates from native EventChannel
      adapter.emitEvent(<String, dynamic>{
        'type': 'telemetry',
        'json': jsonEncode(<String, dynamic>{
          'fps': 60.0,
          'rtt_ms': 12.4,
          'decode_ms': 1.8,
          'bitrate_mbps': 18.5,
          'codec': 'HEVC',
          'width': 1920,
          'height': 1080,
          'dropped': 0,
        }),
      });
      await tester.pump();
      expect(find.byKey(const ValueKey<String>('stream_telemetry_badge')), findsOneWidget);
      expect(find.text('60 FPS · 12ms · HEVC · 18.5 Mbps'), findsOneWidget);

      // 3. Collapsible floating toolbar collapses to compact pill and expands back
      await tester.tap(find.byKey(const ValueKey<String>('stream_toolbar_collapse_btn')));
      await tester.pump();
      expect(find.byKey(const ValueKey<String>('stream_toolbar_collapsed_pill')), findsOneWidget);
      expect(find.byKey(const ValueKey<String>('stream_toolbar_expanded')), findsNothing);

      await tester.tap(find.byKey(const ValueKey<String>('stream_toolbar_collapsed_pill')));
      await tester.pump();
      expect(find.byKey(const ValueKey<String>('stream_toolbar_expanded')), findsOneWidget);

      // 4. Remote Privacy toggle invokes POST /api/hosts/privacy
      await tester.tap(find.byKey(const ValueKey<String>('stream_privacy_toggle')));
      await tester.pumpAndSettle();
      expect(
        transport.calls.any(
          (c) => c.path == '/api/hosts/privacy' && c.body?['enabled'] == true,
        ),
        isTrue,
      );

      // 5. Remote Mic toggle invokes start & stop endpoints
      await tester.tap(find.byKey(const ValueKey<String>('stream_mic_toggle')));
      await tester.pumpAndSettle();
      expect(store.remoteMicStatus.active, isTrue);
      expect(
        transport.calls.any((c) => c.path == '/api/stream/mic/start'),
        isTrue,
      );

      await tester.tap(find.byKey(const ValueKey<String>('stream_mic_toggle')));
      await tester.pumpAndSettle();
      expect(store.remoteMicStatus.active, isFalse);
      expect(
        transport.calls.any((c) => c.path == '/api/stream/mic/stop'),
        isTrue,
      );

      // 6. Display switcher calls POST /api/stream/switch-display
      await tester.tap(find.byKey(const ValueKey<String>('stream_display_switcher')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('扩展虚拟副屏'));
      await tester.pumpAndSettle();
      expect(
        transport.calls.any(
          (c) =>
              c.path == '/api/stream/switch-display' &&
              c.body?['mode'] == 'extend',
        ),
        isTrue,
      );

      // 7. Pointer & Keyboard input forwarding
      final surfaceFinder = find.byKey(const ValueKey<String>('stream_video_input_surface'));
      final surfaceCenter = tester.getCenter(surfaceFinder);
      final mouse = await tester.createGesture(
        kind: PointerDeviceKind.mouse,
        buttons: kPrimaryMouseButton,
      );
      await mouse.addPointer(location: surfaceCenter);
      await mouse.down(surfaceCenter);
      await tester.pump();
      await mouse.up();
      await tester.pump();
      await mouse.removePointer();

      expect(
        adapter.sentInputs.any((e) => e['op'] == 'mouse_abs' && e['w'] == 1920 && e['h'] == 1080),
        isTrue,
      );
      expect(
        adapter.sentInputs.any((e) => e['op'] == 'mouse_btn' && e['button'] == 1 && e['down'] == true),
        isTrue,
      );
      expect(
        adapter.sentInputs.any((e) => e['op'] == 'mouse_btn' && e['button'] == 1 && e['down'] == false),
        isTrue,
      );

      await tester.sendKeyDownEvent(LogicalKeyboardKey.keyA);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.keyA);
      await tester.pump();
      expect(
        adapter.sentInputs.any((e) => e['op'] == 'key' && e['vk'] == 0x41 && e['down'] == true),
        isTrue,
      );
      expect(
        adapter.sentInputs.any((e) => e['op'] == 'key' && e['vk'] == 0x41 && e['down'] == false),
        isTrue,
      );

      // 8. VirtualKeyOverlay toggle over video + virtual key forwarding + layout editor launch
      await tester.tap(find.byKey(const ValueKey<String>('stream_game_keys_toggle')));
      await tester.pump();
      expect(find.byType(VirtualKeyOverlay), findsOneWidget);
      expect(find.byKey(const ValueKey<String>('stream_edit_key_layout_btn')), findsOneWidget);

      final wKeyFinder = find.byKey(const ValueKey<String>('overlay_vkey_wasd_w'));
      expect(wKeyFinder, findsOneWidget);
      final wGesture = await tester.startGesture(tester.getCenter(wKeyFinder));
      await tester.pump();
      await wGesture.up();
      await tester.pump();
      expect(
        adapter.sentInputs.any((e) => e['op'] == 'key' && e['vk'] == 0x57 && e['down'] == true),
        isTrue,
      );
      expect(
        adapter.sentInputs.any((e) => e['op'] == 'key' && e['vk'] == 0x57 && e['down'] == false),
        isTrue,
      );

      // Open KeyLayoutEditorView from toolbar button and dismiss
      await tester.tap(find.byKey(const ValueKey<String>('stream_edit_key_layout_btn')));
      await tester.pumpAndSettle();
      expect(find.byType(KeyLayoutEditorView), findsOneWidget);
      await tester.tap(find.text('完成保存'));
      await tester.pumpAndSettle();
      expect(find.byType(KeyLayoutEditorView), findsNothing);

      // 9. Quick Actions: Ctrl+Alt+Del
      adapter.sentInputs.clear();
      await tester.tap(find.byKey(const ValueKey<String>('stream_quick_actions_menu')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Ctrl+Alt+Del'));
      await tester.pumpAndSettle();
      expect(
        adapter.sentInputs.any((e) => e['op'] == 'key' && e['vk'] == 0x2E && e['down'] == true),
        isTrue,
      );

      // 10. Integrated Stream Stall Recovery Overlay
      transport.emitEvent('stream_stall', <String, dynamic>{
        'host_id': 'h-win-workstation',
        'host_alias': 'Win-RTX4090',
        'stall_ms': 4200,
        'message': 'No video frames for 4.2s',
      });
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 20));
      expect(find.byKey(const ValueKey<String>('stream_stall_overlay')), findsOneWidget);
      expect(find.text('画面停滞/连接中断'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey<String>('stream_stall_reconnect_btn')));
      await tester.pumpAndSettle();
      expect(
        transport.calls.any((c) => c.path == '/api/stream/reconnect'),
        isTrue,
      );
      expect(find.byKey(const ValueKey<String>('stream_stall_overlay')), findsNothing);

      // 11. Disconnect tears down native texture + calls /api/stream/teardown
      await tester.tap(find.byKey(const ValueKey<String>('stream_disconnect_btn')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      await tester.pump();
      expect(adapter.destroyCalls, 1);
      expect(
        transport.calls.any((c) => c.path == '/api/stream/teardown'),
        isTrue,
      );
      expect(disconnectedCount, 1);
    },
  );

  testWidgets(
    'DesktopShell opens embedded StreamSessionView on [远程桌面] click and falls back cleanly when plugin is missing',
    (WidgetTester tester) async {
      tester.view.physicalSize = const Size(1360, 860);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      // Case A: Native plugin available + embedded_texture -> mounts StreamSessionView
      final transport = _MockStreamTransport(prepareMode: 'embedded_texture');
      final store = NdAppStore(transport);
      await store.initialize();
      addTearDown(() async {
        store.dispose();
        await transport.dispose();
      });

      final adapter = _FakeTextureAdapter(textureId: 99, port: 54321);
      addTearDown(adapter.close);
      final toasts = NdToastController();
      addTearDown(toasts.dispose);

      await tester.pumpWidget(
        MaterialApp(
          theme: NdTheme.dark(),
          home: DesktopShell(
            store: store,
            toasts: toasts,
            streamTextureControllerFactory: () =>
                StreamTextureController(adapter: adapter),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Zero duplicate buttons: exactly one [远程桌面] button on HostDetailView
      expect(find.text('远程桌面'), findsOneWidget);

      await tester.tap(find.text('远程桌面'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      expect(find.byType(StreamSessionView), findsOneWidget);
      expect(find.byType(Texture), findsOneWidget);
      expect(
        transport.calls.any(
          (c) =>
              c.path == '/api/stream/prepare' &&
              c.body?['texture_port'] == 54321 &&
              c.body?['texture_token'] == adapter.token,
        ),
        isTrue,
      );

      // Disconnect returns cleanly to DesktopShell HostDetailView
      await tester.tap(find.byKey(const ValueKey<String>('stream_disconnect_btn')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      await tester.pump();
      expect(find.byType(StreamSessionView), findsNothing);
      expect(find.text('远程桌面'), findsOneWidget);

      // Case B: MissingPluginException falls back cleanly to POST /api/stream/start
      final fallbackTransport = _MockStreamTransport();
      final fallbackStore = NdAppStore(fallbackTransport);
      await fallbackStore.initialize();
      addTearDown(() async {
        fallbackStore.dispose();
        await fallbackTransport.dispose();
      });
      final missingAdapter = _FakeTextureAdapter(throwMissingPlugin: true);
      addTearDown(missingAdapter.close);

      final fallbackToasts = NdToastController();
      addTearDown(fallbackToasts.dispose);

      await tester.pumpWidget(
        MaterialApp(
          theme: NdTheme.dark(),
          home: DesktopShell(
            store: fallbackStore,
            toasts: fallbackToasts,
            streamTextureControllerFactory: () =>
                StreamTextureController(adapter: missingAdapter),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('远程桌面'));
      await tester.pumpAndSettle();

      expect(find.byType(StreamSessionView), findsNothing);
      expect(
        fallbackTransport.calls.any((c) => c.path == '/api/stream/start'),
        isTrue,
      );

      // Case C: Engine returns mode: "external_window" -> cleans up texture & does not mount StreamSessionView
      final extTransport = _MockStreamTransport(prepareMode: 'external_window');
      final extStore = NdAppStore(extTransport);
      await extStore.initialize();
      addTearDown(() async {
        extStore.dispose();
        await extTransport.dispose();
      });
      final extAdapter = _FakeTextureAdapter(textureId: 101, port: 55555);
      addTearDown(extAdapter.close);
      final extToasts = NdToastController();
      addTearDown(extToasts.dispose);

      await tester.pumpWidget(
        MaterialApp(
          theme: NdTheme.dark(),
          home: DesktopShell(
            store: extStore,
            toasts: extToasts,
            streamTextureControllerFactory: () =>
                StreamTextureController(adapter: extAdapter),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('远程桌面'));
      await tester.pumpAndSettle();

      expect(find.byType(StreamSessionView), findsNothing);
      expect(extAdapter.destroyCalls, 1);
      expect(
        extTransport.calls.any((c) => c.path == '/api/stream/prepare'),
        isTrue,
      );
    },
  );

  testWidgets(
    'StreamSessionView HUD auto-hides to right edge (never blocks top forehead), supports pin & Light theme',
    (WidgetTester tester) async {
      tester.view.physicalSize = const Size(1440, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final transport = _MockStreamTransport();
      final store = NdAppStore(transport);
      await store.initialize();
      addTearDown(() async {
        store.dispose();
        await transport.dispose();
      });

      final adapter = _FakeTextureAdapter(textureId: 99);
      final controller = StreamTextureController(adapter: adapter);
      await controller.createSession();
      addTearDown(() async {
        controller.dispose();
        await adapter.close();
      });

      final toasts = NdToastController();
      addTearDown(toasts.dispose);

      await tester.pumpWidget(
        MaterialApp(
          theme: NdTheme.light(),
          home: Scaffold(
            body: StreamSessionView(
              store: store,
              toasts: toasts,
              host: store.selectedHost!,
              controller: controller,
              autoHideDuration: const Duration(milliseconds: 500),
              onDisconnect: () {},
            ),
          ),
        ),
      );
      await tester.pump();

      // Initially expanded, positioned near mid-right (NOT blocking top forehead y < 120)
      final expandedFinder = find.byKey(const ValueKey<String>('stream_toolbar_expanded'));
      expect(expandedFinder, findsOneWidget);
      final expandedRect = tester.getRect(expandedFinder);
      expect(expandedRect.top, greaterThan(120.0));

      // Auto-hides after autoHideDuration to compact right-edge handle
      await tester.pump(const Duration(milliseconds: 600));
      await tester.pump();
      final pillFinder = find.byKey(const ValueKey<String>('stream_toolbar_collapsed_pill'));
      expect(pillFinder, findsOneWidget);
      final pillRect = tester.getRect(pillFinder);
      expect(pillRect.right, closeTo(1426.0, 2.0));
      expect(pillRect.width, closeTo(44.0, 1.0));
      expect(pillRect.height, closeTo(44.0, 1.0));
      expect(pillRect.top, greaterThan(120.0));

      // Expanding and pinning prevents auto-hide
      await tester.tap(pillFinder);
      await tester.pump();
      expect(expandedFinder, findsOneWidget);
      await tester.tap(find.byKey(const ValueKey<String>('stream_toolbar_pin_btn')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 700));
      expect(expandedFinder, findsOneWidget);
    },
  );

  test('StreamTextureController resolves physicalKey fallback and extended VK flags', () {
    expect(StreamTextureController.isExtendedVk(0x25), isTrue); // ArrowLeft
    expect(StreamTextureController.isExtendedVk(0x26), isTrue); // ArrowUp
    expect(StreamTextureController.isExtendedVk(0x2E), isTrue); // Delete
    expect(StreamTextureController.isExtendedVk(0x5B), isTrue); // MetaLeft
    expect(StreamTextureController.isExtendedVk(0x41), isFalse); // KeyA

    final fallbackEvent = const KeyDownEvent(
      physicalKey: PhysicalKeyboardKey.keyW,
      logicalKey: LogicalKeyboardKey.unidentified,
      timeStamp: Duration.zero,
    );
    expect(StreamTextureController.keyEventToWindowsVk(fallbackEvent), 0x57);

    final arrowEvent = const KeyDownEvent(
      physicalKey: PhysicalKeyboardKey.arrowRight,
      logicalKey: LogicalKeyboardKey.unidentified,
      timeStamp: Duration.zero,
    );
    expect(StreamTextureController.keyEventToWindowsVk(arrowEvent), 0x27);
  });

  testWidgets(
    'StreamSessionView supports soft keyboard text send, quick arrow key, and in-stream game profile switcher',
    (WidgetTester tester) async {
      tester.view.physicalSize = const Size(1280, 720);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      VirtualKeyLayoutRegistry.resetForTesting();
      final customProfile = VirtualKeyLayoutRegistry.createProfile(
        name: 'Zomboid',
        gameTag: 'Survival',
      );
      addTearDown(VirtualKeyLayoutRegistry.resetForTesting);

      final transport = _MockStreamTransport();
      final store = NdAppStore(transport);
      await store.initialize();
      addTearDown(() async {
        store.dispose();
        await transport.dispose();
      });

      final adapter = _FakeTextureAdapter();
      addTearDown(adapter.close);
      final controller = StreamTextureController(adapter: adapter);
      addTearDown(controller.dispose);
      await controller.createSession();

      final toasts = NdToastController();
      addTearDown(toasts.dispose);

      await tester.pumpWidget(
        MaterialApp(
          theme: NdTheme.dark(),
          home: Scaffold(
            body: StreamSessionView(
              store: store,
              toasts: toasts,
              host: store.engineState.hosts.first,
              controller: controller,
              autoHideDuration: Duration.zero,
              enableMobileControlsOverride: true,
              onDisconnect: () {},
            ),
          ),
        ),
      );
      await tester.pump();

      // 1. Hardware key forwarding sends `extended` flag for arrows
      await tester.sendKeyDownEvent(LogicalKeyboardKey.arrowLeft);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.arrowLeft);
      await tester.pump();
      expect(
        adapter.sentInputs.any(
          (e) => e['op'] == 'key' && e['vk'] == 0x25 && e['extended'] == true && e['down'] == true,
        ),
        isTrue,
      );

      // 2. Direct soft keyboard toggle (NO TextField / Send button!), direct typing, Backspace, Enter, latched Ctrl+C
      adapter.sentInputs.clear();
      await tester.tap(find.byKey(const ValueKey<String>('stream_keyboard_toggle')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
      expect(find.byKey(const ValueKey<String>('stream_soft_keyboard_bar')), findsOneWidget);
      expect(find.byType(TextField), findsNothing);

      // Direct text streams immediately via TextInputClient
      tester.testTextInput.updateEditingValue(
        const TextEditingValue(
          text: '${DirectSoftKeyboardController.sentinel}hello mac',
          selection: TextSelection.collapsed(offset: 10),
        ),
      );
      await tester.pump();
      expect(
        adapter.sentInputs.any((e) => e['op'] == 'text' && e['text'] == 'hello mac'),
        isTrue,
      );

      // Backspace sentinel fires VK_BACK (0x08)
      adapter.sentInputs.clear();
      tester.testTextInput.updateEditingValue(
        const TextEditingValue(text: '', selection: TextSelection.collapsed(offset: 0)),
      );
      await tester.pump();
      expect(
        adapter.sentInputs.any((e) => e['op'] == 'key' && e['vk'] == 0x08 && e['down'] == true),
        isTrue,
      );

      // Return action fires VK_RETURN (0x0D)
      adapter.sentInputs.clear();
      await tester.testTextInput.receiveAction(TextInputAction.send);
      await tester.pump();
      expect(
        adapter.sentInputs.any((e) => e['op'] == 'key' && e['vk'] == 0x0D && e['down'] == true),
        isTrue,
      );

      // Latched Ctrl + 'c' sends VK_C (0x43) with CTRL modifier (0x02) and auto-releases
      adapter.sentInputs.clear();
      await tester.tap(find.text('Ctrl'));
      await tester.pump();
      tester.testTextInput.updateEditingValue(
        const TextEditingValue(
          text: '${DirectSoftKeyboardController.sentinel}c',
          selection: TextSelection.collapsed(offset: 2),
        ),
      );
      await tester.pump();
      expect(
        adapter.sentInputs.any(
          (e) => e['op'] == 'key' && e['vk'] == 0x43 && ((e['mods'] as int) & 0x02) != 0 && e['down'] == true,
        ),
        isTrue,
      );

      await tester.tap(find.text('Esc'));
      await tester.pump();
      expect(
        adapter.sentInputs.any((e) => e['op'] == 'key' && e['vk'] == 0x1B && e['down'] == true),
        isTrue,
      );

      await tester.tap(find.byKey(const ValueKey<String>('stream_soft_keyboard_close')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
      expect(find.byKey(const ValueKey<String>('stream_soft_keyboard_bar')), findsNothing);

      // 3. Game keys overlay + live in-stream profile switcher
      await tester.tap(find.byKey(const ValueKey<String>('stream_game_keys_toggle')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
      expect(find.byKey(const ValueKey<String>('stream_game_profile_picker')), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey<String>('stream_game_profile_picker')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.tap(find.text('Zomboid · Survival'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
      expect(
        VirtualKeyLayoutRegistry.activeProfileIdForHost(store.engineState.hosts.first.id),
        customProfile.id,
      );
    },
  );

  test('StreamSessionView.defaultSwapCmdCtrl keeps Apple-to-Apple unswapped', () {
    expect(StreamSessionView.defaultSwapCmdCtrl(clientIsApple: true, hostPlatform: 'macos'), isFalse);
    expect(StreamSessionView.defaultSwapCmdCtrl(clientIsApple: true, hostPlatform: 'windows'), isTrue);
    expect(StreamSessionView.defaultSwapCmdCtrl(clientIsApple: false, hostPlatform: 'macos'), isTrue);
    expect(StreamSessionView.defaultSwapCmdCtrl(clientIsApple: false, hostPlatform: 'windows'), isFalse);
    expect(StreamSessionView.defaultSwapCmdCtrl(clientIsApple: false, hostPlatform: 'linux'), isFalse);
  });

  test('StreamTextureController maps numpad, printScreen, and extended VKs consistently', () {
    expect(StreamTextureController.isExtendedVk(0x2C), isTrue); // PrintScreen
    expect(StreamTextureController.isExtendedVk(0x5D), isTrue); // Apps/Menu
    expect(StreamTextureController.isExtendedVk(0x6F), isTrue); // NumpadDivide
    expect(StreamTextureController.isExtendedVk(0x60), isFalse); // Numpad0

    expect(StreamTextureController.logicalKeyToWindowsVk(LogicalKeyboardKey.printScreen), 0x2C);
    expect(StreamTextureController.logicalKeyToWindowsVk(LogicalKeyboardKey.numpad0), 0x60);
    expect(StreamTextureController.logicalKeyToWindowsVk(LogicalKeyboardKey.numpad9), 0x69);
    expect(StreamTextureController.logicalKeyToWindowsVk(LogicalKeyboardKey.numpadMultiply), 0x6A);
    expect(StreamTextureController.logicalKeyToWindowsVk(LogicalKeyboardKey.numpadAdd), 0x6B);
    expect(StreamTextureController.logicalKeyToWindowsVk(LogicalKeyboardKey.numpadSubtract), 0x6D);
    expect(StreamTextureController.logicalKeyToWindowsVk(LogicalKeyboardKey.numpadDecimal), 0x6E);
    expect(StreamTextureController.logicalKeyToWindowsVk(LogicalKeyboardKey.numpadDivide), 0x6F);

    const numpadDiv = KeyDownEvent(
      physicalKey: PhysicalKeyboardKey.numpadDivide,
      logicalKey: LogicalKeyboardKey.unidentified,
      timeStamp: Duration.zero,
    );
    expect(StreamTextureController.keyEventToWindowsVk(numpadDiv), 0x6F);

    const prtSc = KeyDownEvent(
      physicalKey: PhysicalKeyboardKey.printScreen,
      logicalKey: LogicalKeyboardKey.unidentified,
      timeStamp: Duration.zero,
    );
    expect(StreamTextureController.keyEventToWindowsVk(prtSc), 0x2C);
  });

  testWidgets(
    'Expanded HUD renders as compact card (<= 340px wide) and switches between physical monitors',
    (WidgetTester tester) async {
      tester.view.physicalSize = const Size(1366, 1024);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final transport = _MockStreamTransport();
      final store = NdAppStore(transport);
      await store.initialize();
      addTearDown(() async {
        store.dispose();
        await transport.dispose();
      });

      final adapter = _FakeTextureAdapter();
      addTearDown(adapter.close);
      final controller = StreamTextureController(adapter: adapter);
      addTearDown(controller.dispose);
      await controller.createSession();

      final toasts = NdToastController();
      addTearDown(toasts.dispose);

      await tester.pumpWidget(
        MaterialApp(
          theme: NdTheme.dark(),
          home: Scaffold(
            body: StreamSessionView(
              store: store,
              toasts: toasts,
              host: store.engineState.hosts.first,
              controller: controller,
              autoHideDuration: Duration.zero,
              enableMobileControlsOverride: true,
              onDisconnect: () {},
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 120));

      final cardFinder = find.byKey(const ValueKey<String>('stream_toolbar_expanded'));
      expect(cardFinder, findsOneWidget);
      final cardRect = tester.getRect(cardFinder);
      expect(cardRect.width, lessThanOrEqualTo(340.0));

      expect(find.byKey(const ValueKey<String>('stream_physical_display_1')), findsOneWidget);
      expect(find.byKey(const ValueKey<String>('stream_physical_display_2')), findsOneWidget);
      expect(find.text('Built-in Retina Display'), findsOneWidget);
      expect(find.text('P275MV'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey<String>('stream_physical_display_2')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 120));
      expect(
        transport.calls.any(
          (c) =>
              c.path == '/api/stream/switch-display' &&
              c.body?['mode'] == 'physical' &&
              c.body?['display_id'] == '2',
        ),
        isTrue,
      );
    },
  );

  testWidgets(
    'Desktop StreamSessionView hides virtual soft keyboard and virtual game-keys overlay',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 720);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final transport = _MockStreamTransport();
      final store = NdAppStore(transport);
      await store.initialize();
      addTearDown(() async {
        store.dispose();
        await transport.dispose();
      });

      final adapter = _FakeTextureAdapter();
      addTearDown(adapter.close);
      final controller = StreamTextureController(adapter: adapter);
      addTearDown(controller.dispose);
      await controller.createSession();

      final toasts = NdToastController();
      addTearDown(toasts.dispose);

      await tester.pumpWidget(
        MaterialApp(
          theme: NdTheme.dark(),
          home: Scaffold(
            body: StreamSessionView(
              store: store,
              toasts: toasts,
              host: store.selectedHost!,
              controller: controller,
              initialShowGameKeys: true,
              enableMobileControlsOverride: false,
              autoHideDuration: Duration.zero,
              onDisconnect: () {},
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      expect(find.byKey(const ValueKey<String>('stream_keyboard_toggle')), findsNothing);
      expect(find.byKey(const ValueKey<String>('stream_game_keys_toggle')), findsNothing);
      expect(find.byKey(const ValueKey<String>('stream_virtual_key_overlay')), findsNothing);
      expect(find.byKey(const ValueKey<String>('stream_privacy_toggle')), findsOneWidget);
      expect(find.byKey(const ValueKey<String>('stream_mic_toggle')), findsOneWidget);
    },
  );

  testWidgets(
    'Desktop StreamSessionView supports FPS pointer lock toggle, suppresses mouse_abs while locked, and unlocks on native event',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 720);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final transport = _MockStreamTransport();
      final store = NdAppStore(transport);
      await store.initialize();
      addTearDown(() async {
        store.dispose();
        await transport.dispose();
      });

      final adapter = _FakeTextureAdapter();
      addTearDown(adapter.close);
      final controller = StreamTextureController(adapter: adapter);
      addTearDown(controller.dispose);
      await controller.createSession();

      final toasts = NdToastController();
      addTearDown(toasts.dispose);

      await tester.pumpWidget(
        MaterialApp(
          theme: NdTheme.dark(),
          home: Scaffold(
            body: StreamSessionView(
              store: store,
              toasts: toasts,
              host: store.selectedHost!,
              controller: controller,
              enableMobileControlsOverride: false,
              autoHideDuration: Duration.zero,
              onDisconnect: () {},
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      final lockToggle = find.byKey(const ValueKey<String>('stream_pointer_lock_toggle'));
      expect(lockToggle, findsOneWidget);

      final cursorRegionFinder = find.byKey(const ValueKey<String>('stream_video_cursor_region'));
      expect(
        tester.widget<MouseRegion>(cursorRegionFinder).cursor,
        SystemMouseCursors.basic,
      );

      await tester.tap(lockToggle);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 120));

      expect(adapter.pointerLockCalls, contains(true));
      expect(controller.pointerLocked, isTrue);
      // HUD should collapse immediately when entering FPS pointer lock
      expect(find.byKey(const ValueKey<String>('stream_toolbar_expanded')), findsNothing);
      expect(
        tester.widget<MouseRegion>(cursorRegionFinder).cursor,
        SystemMouseCursors.none,
      );

      // Hover move while pointer-locked must NOT emit mouse_abs
      adapter.sentInputs.clear();
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: const Offset(400, 300));
      await tester.pump();
      await mouse.moveTo(const Offset(520, 360));
      await tester.pump();
      await mouse.removePointer();
      expect(adapter.sentInputs.where((e) => e['op'] == 'mouse_abs'), isEmpty);

      // Native pointer_lock=false event (e.g. Linux JSON or macOS/Win map) resets controller state
      // and restores the 0ms local hardware cursor even while the HUD remains collapsed.
      adapter.emitEvent(<String, dynamic>{'type': 'pointer_lock', 'json': '{"locked":false}'});
      await tester.pump();
      expect(controller.pointerLocked, isFalse);
      expect(
        tester.widget<MouseRegion>(cursorRegionFinder).cursor,
        SystemMouseCursors.basic,
      );
      // Drain the 2.6s exit hint timer cleanly
      await tester.pump(const Duration(seconds: 3));
    },
  );
}
