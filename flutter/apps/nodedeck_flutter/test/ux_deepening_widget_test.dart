import 'dart:async';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nodedeck_client/nodedeck_client.dart';
import 'package:nodedeck_flutter/features/coop_rooms/coop_rooms_view.dart';
import 'package:nodedeck_flutter/features/modals/lan_pairing_dialog.dart';
import 'package:nodedeck_flutter/features/remote_assist/remote_assist_view.dart';
import 'package:nodedeck_flutter/main.dart';
import 'package:nodedeck_ui/nodedeck_ui.dart';

class _UxMockTransport implements EngineTransport {
  final StreamController<EngineEvent> eventController =
      StreamController<EngineEvent>.broadcast();

  final List<(String method, String path, Map<String, dynamic>? body)> calls =
      <(String, String, Map<String, dynamic>?)>[];

  final List<String> pendingDeepLinksQueue = <String>[];

  bool autoLockOnDisconnect = false;

  Map<String, dynamic> _buildState() {
    return <String, dynamic>{
      'host_platform': 'macos',
      'settings': <String, dynamic>{
        'language': 'en',
        'mesh_routing_mode': 'latency',
        'theme': 'dark',
        'auto_lock_on_disconnect': autoLockOnDisconnect,
        'accepted_terms_version': NdAppStore.currentTermsVersion,
      },
      'account': <String, dynamic>{
        'logged_in': true,
        'username': 'alex',
        'display_name': 'Alex',
        'device_name': 'Studio-Mac',
        'virtual_ip': '10.144.0.10',
        'daemon_running': true,
        'peers': const <Map<String, dynamic>>[],
      },
      'local_host': <String, dynamic>{
        'available': true,
        'running': true,
        'encoder': 'videotoolbox',
        'port': 47989,
        'full_ready': true,
      },
      'hosts': <Map<String, dynamic>>[
        <String, dynamic>{
          'id': 'h-gpu',
          'alias': 'gpu-lab-01',
          'hostname': '10.144.0.21',
          'virtual_ip': '10.144.0.21',
          'ssh_user': 'ubuntu',
          'ssh_port': 22,
          'http_port': 47989,
          'source': 'account',
          'device_id': 'dev-gpu-01',
          'platform': 'linux',
          'pinned': true,
        },
      ],
      'probes': <String, dynamic>{
        'h-gpu': <String, dynamic>{
          'host_id': 'h-gpu',
          'online': true,
          'ssh_reachable': true,
          'mesh_reachable': true,
          'file_agent_reachable': true,
          'sunshine_reachable': true,
          'sunshine_paired': true,
          'route_badge': 'P2P',
          'is_p2p': true,
          'latency_ms': 9.0,
          'metrics': <String, dynamic>{
            'os_name': 'Ubuntu 24.04',
            'cpu_cores': 16,
            'cpu_pct': 22.0,
            'mem_used_mb': 8192,
            'mem_total_mb': 65536,
            'disk_used_gb': 120,
            'disk_total_gb': 1000,
            'disk_pct': 12.0,
            'top_processes': <Map<String, dynamic>>[
              <String, dynamic>{
                'pid': 4242,
                'user': 'ubuntu',
                'cpu_pct': 64.2,
                'mem_pct': 18.5,
                'command': 'python train.py --epochs 100',
              },
            ],
          },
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
  }

  @override
  Future<Map<String, dynamic>> call(
    String method,
    String path, [
    Map<String, dynamic>? body,
  ]) async {
    calls.add((method.toUpperCase(), path, body));
    switch (path) {
      case '/api/state':
        return _buildState();
      case '/api/settings':
        if (body != null && body['auto_lock_on_disconnect'] is bool) {
          autoLockOnDisconnect = body['auto_lock_on_disconnect'] as bool;
        }
        return <String, dynamic>{'ok': true, 'state': _buildState()};
      case '/api/lan/peers':
        return const <String, dynamic>{
          'ok': true,
          'local_ip': '192.168.1.88',
          'local_name': 'Studio-Mac',
          'local_peer_fs_port': 48025,
          'peers': <Map<String, dynamic>>[],
          'pending_incoming': <Map<String, dynamic>>[],
        };
      case '/api/lan/pair/request':
        return <String, dynamic>{
          'ok': true,
          'request_id': 'req-qr-01',
          'code': '654321',
          'host_name': 'LabBox',
          'host_os': 'linux',
          'lan_ip': (body?['lan_ip'] ?? '').toString(),
          'peer_fs_port': body?['peer_fs_port'] ?? 48025,
          'expires_in_sec': 90,
        };
      case '/api/lan/pair/poll':
        return const <String, dynamic>{'ok': true, 'status': 'pending'};
      case '/api/local-host/lock-screen':
        return const <String, dynamic>{'ok': true, 'message': 'Local screen locked'};
      case '/api/hosts/lock-screen':
        return const <String, dynamic>{'ok': true, 'message': 'Remote screen locked'};
      case '/api/stream/reconnect':
        return const <String, dynamic>{'ok': true, 'message': 'Stream reconnected'};
      case '/api/diagnostics/export':
        return const <String, dynamic>{
          'ok': true,
          'path': '/tmp/nodedeck-diagnostics.json',
          'bytes': 8192,
        };
      case '/api/local-host/display-privacy':
        return const <String, dynamic>{
          'ok': true,
          'os': 'macos',
          'privacy_active': false,
          'virtual_display_active': false,
          'virtual_display_supported': true,
        };
      case '/api/local-host/permissions':
        return const <String, dynamic>{
          'ok': true,
          'platform': 'macos',
          'screen_recording': true,
          'accessibility': true,
          'all_granted': true,
        };
      case '/api/local-host/access-password':
        return const <String, dynamic>{
          'ok': true,
          'password': 'nd-secret',
          'require_same_account_password': false,
          'authorized_count': 1,
        };
      case '/api/deeplink/pending':
        if (pendingDeepLinksQueue.isEmpty) {
          return const <String, dynamic>{'ok': true, 'invite': null, 'links': <String>[]};
        }
        final batch = List<String>.from(pendingDeepLinksQueue);
        pendingDeepLinksQueue.clear();
        return <String, dynamic>{'ok': true, 'links': batch};
      case '/api/rooms':
        return const <String, dynamic>{
          'ok': true,
          'rooms': <Map<String, dynamic>>[],
          'room_peers': <Map<String, dynamic>>[],
        };
      default:
        return <String, dynamic>{'ok': true, 'state': _buildState()};
    }
  }

  @override
  Stream<EngineEvent> events() => eventController.stream;

  @override
  Future<void> dispose() async {
    await eventController.close();
  }
}

void main() {
  testWidgets(
    'LanPairingDialog renders QR code tab and parses pasted nodedeck://lan-pair deep links',
    (WidgetTester tester) async {
      tester.view.physicalSize = const Size(1440, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final transport = _UxMockTransport();
      final store = NdAppStore(transport);
      final toasts = NdToastController();
      addTearDown(() async {
        store.dispose();
        toasts.dispose();
        await transport.dispose();
      });
      await store.initialize();

      await tester.pumpWidget(
        MaterialApp(
          theme: NdTheme.dark(),
          home: Scaffold(
            body: NdToastHost(
              controller: toasts,
              child: LanPairingDialog(
                store: store,
                toasts: toasts,
                peerRefreshInterval: const Duration(seconds: 30),
                pollInterval: const Duration(seconds: 30),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Switch to This Device QR tab and confirm NdQrCode + pairing link render.
      await tester.tap(find.text('This Device QR'));
      await tester.pumpAndSettle();
      expect(find.byType(NdQrCode), findsOneWidget);
      expect(find.text('Copy Pairing Link'), findsOneWidget);
      expect(
        find.textContaining('nodedeck://lan-pair?ip=192.168.1.88'),
        findsOneWidget,
      );

      // Paste a nodedeck://lan-pair?... deep link and initiate pairing.
      await tester.enterText(
        find.byType(TextField),
        'nodedeck://lan-pair?ip=10.211.55.9&port=48025&name=LabBox',
      );
      await tester.tap(find.text('Pair IP'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      final pairCall = transport.calls.lastWhere((c) => c.$2 == '/api/lan/pair/request');
      expect(pairCall.$3?['lan_ip'], '10.211.55.9');
      expect(pairCall.$3?['peer_fs_port'], 48025);
      expect(find.text('6 5 4   3 2 1'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'DesktopShell renders Stream Stall banner, Host Detail overflow Lock Remote Screen, and Settings security & diagnostics cards',
    (WidgetTester tester) async {
      tester.view.physicalSize = const Size(1680, 960);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final transport = _UxMockTransport();
      addTearDown(transport.dispose);

      await tester.pumpWidget(NodeDeckApp(transport: transport));
      await tester.pumpAndSettle();

      // 1. Host Detail shows Lock Remote Screen ONLY inside overflow menu (zero extra header buttons).
      expect(find.text('Lock Remote Screen'), findsNothing);
      await tester.tap(find.byTooltip('More Actions'));
      await tester.pumpAndSettle();
      expect(find.text('Lock Remote Screen'), findsOneWidget);

      await tester.tap(find.text('Lock Remote Screen'));
      await tester.pumpAndSettle();
      expect(
        transport.calls.any(
          (c) => c.$2 == '/api/hosts/lock-screen' && c.$3?['host_id'] == 'h-gpu',
        ),
        isTrue,
      );

      // 2. Emit SSE stream_stall -> banner renders -> Reconnect Now calls /api/stream/reconnect.
      transport.eventController.add(
        const EngineEvent(
          type: 'stream_stall',
          data: <String, dynamic>{
            'host_id': 'h-gpu',
            'host_alias': 'gpu-lab-01',
            'stall_ms': 3500,
          },
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Remote stream stall or interruption detected'), findsOneWidget);
      expect(find.text('Reconnect Now'), findsOneWidget);

      await tester.tap(find.text('Reconnect Now'));
      await tester.pumpAndSettle();
      expect(
        transport.calls.any(
          (c) => c.$2 == '/api/stream/reconnect' && c.$3?['host_id'] == 'h-gpu',
        ),
        isTrue,
      );
      expect(find.text('Remote stream stall or interruption detected'), findsNothing);

      // 3. Emit SSE stream_stall again -> Close dismisses banner.
      transport.eventController.add(
        const EngineEvent(
          type: 'stream_stall',
          data: <String, dynamic>{'host_id': 'h-gpu', 'host_alias': 'gpu-lab-01'},
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Remote stream stall or interruption detected'), findsOneWidget);
      await tester.tap(find.text('Close'));
      await tester.pumpAndSettle();
      expect(find.text('Remote stream stall or interruption detected'), findsNothing);

      // 4. Settings -> Local Host: Auto-lock toggle & Lock Screen Now button.
      await tester.tap(find.text('Local Host'));
      await tester.pumpAndSettle();
      expect(find.text('Auto-lock screen on disconnect'), findsOneWidget);
      expect(find.text('Lock Screen Now'), findsOneWidget);

      await tester.ensureVisible(find.text('Lock Screen Now'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Lock Screen Now'));
      await tester.pumpAndSettle();
      expect(
        transport.calls.any((c) => c.$2 == '/api/local-host/lock-screen'),
        isTrue,
      );
      expect(find.text('Local screen locked'), findsOneWidget);
      // Wait for floating top-right toasts to auto-dismiss before tapping top-right tab bar.
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();

      // 5. Settings -> General & Updates: Diagnostics & Performance + Export button.
      await tester.tap(find.text('General & Updates'));
      await tester.pumpAndSettle();
      expect(find.text('Diagnostics & Performance'), findsOneWidget);
      expect(find.text('UI Frame Health'), findsOneWidget);
      expect(find.text('Export Redacted Diagnostics'), findsOneWidget);

      await tester.tap(find.text('Export Redacted Diagnostics'));
      await tester.pumpAndSettle();
      expect(
        transport.calls.any((c) => c.$2 == '/api/diagnostics/export'),
        isTrue,
      );
      expect(
        find.textContaining('/tmp/nodedeck-diagnostics.json'),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'DesktopShell auto-routes nodedeck://lan-pair, nodedeck://join, and nodedeck://collab deep-links',
    (WidgetTester tester) async {
      tester.view.physicalSize = const Size(1680, 960);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      Future<void> emitNativeDeepLink(String uri) async {
        final completer = Completer<void>();
        final encoded = const StandardMethodCodec().encodeMethodCall(
          MethodCall('onDeepLink', uri),
        );
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .handlePlatformMessage(
          'com.nodedeck.app/deeplink',
          encoded,
          (ByteData? _) {
            if (!completer.isCompleted) completer.complete();
          },
        );
        await completer.future;
      }

      final transport = _UxMockTransport();
      addTearDown(transport.dispose);

      await tester.pumpWidget(NodeDeckApp(transport: transport));
      await tester.pumpAndSettle();

      // 1. nodedeck://lan-pair?... via native MethodChannel opens LanPairingDialog pre-filled & parsed.
      const lanUri = 'nodedeck://lan-pair?ip=10.211.55.9&port=48025&name=LabBox';
      await emitNativeDeepLink(lanUri);
      await tester.pumpAndSettle();

      expect(find.byType(LanPairingDialog), findsOneWidget);
      expect(find.text('Parsed Link'), findsOneWidget);
      expect(find.text('LabBox · 10.211.55.9:48025'), findsOneWidget);
      final lanField = tester.widget<TextField>(
        find.descendant(
          of: find.byType(LanPairingDialog),
          matching: find.byType(TextField),
        ),
      );
      expect(lanField.controller?.text, lanUri);

      await tester.tap(find.text('Pair IP'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      final pairCall = transport.calls.lastWhere((c) => c.$2 == '/api/lan/pair/request');
      expect(pairCall.$3?['lan_ip'], '10.211.55.9');
      expect(pairCall.$3?['peer_fs_port'], 48025);

      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(find.byType(LanPairingDialog), findsNothing);

      // 2. nodedeck://join/TESTCODE via native MethodChannel switches to CoopRoomsView Join tab and fills code.
      await emitNativeDeepLink('nodedeck://join/TESTCODE');
      await tester.pumpAndSettle();

      expect(find.byType(CoopRoomsView), findsOneWidget);
      final roomFields = tester.widgetList<TextField>(
        find.descendant(
          of: find.byType(CoopRoomsView),
          matching: find.byType(TextField),
        ),
      );
      expect(
        roomFields.any((tf) => tf.controller?.text == 'TESTCODE'),
        isTrue,
      );

      // 3. nodedeck://collab/C-TEST1234 via GET /api/deeplink/pending polling switches to RemoteAssistView and fills code.
      transport.pendingDeepLinksQueue.add('nodedeck://collab/C-TEST1234');
      await tester.pump(const Duration(seconds: 3));
      await tester.pumpAndSettle();

      expect(find.byType(RemoteAssistView), findsOneWidget);
      final assistFields = tester.widgetList<TextField>(
        find.descendant(
          of: find.byType(RemoteAssistView),
          matching: find.byType(TextField),
        ),
      );
      expect(
        assistFields.any((tf) => tf.controller?.text == 'C-TEST1234'),
        isTrue,
      );
      expect(
        transport.calls.any((c) => c.$1 == 'GET' && c.$2 == '/api/deeplink/pending'),
        isTrue,
      );
      expect(tester.takeException(), isNull);
    },
  );
}
