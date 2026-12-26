import 'dart:async';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nodedeck_client/nodedeck_client.dart';
import 'package:nodedeck_flutter/features/modals/lan_pairing_dialog.dart';
import 'package:nodedeck_flutter/features/modals/mount_editor_dialog.dart';
import 'package:nodedeck_flutter/shell/desktop_shell.dart';
import 'package:nodedeck_ui/nodedeck_ui.dart';

class _RecordingMockTransport implements EngineTransport {
  final StreamController<EngineEvent> _events =
      StreamController<EngineEvent>.broadcast();
  final List<(String method, String path, Map<String, dynamic>? body)> calls =
      <(String, String, Map<String, dynamic>?)>[];
  bool failLanRespond = false;

  @override
  Stream<EngineEvent> events() => _events.stream;

  Map<String, dynamic> _statePayload() => <String, dynamic>{
        'host_platform': 'macos',
        'settings': <String, dynamic>{
          'language': 'zh',
          'mesh_routing_mode': 'latency',
          'theme': 'dark',
          'launch_at_login': false,
          'silent_start': false,
          'auto_start_host': true,
          'accepted_terms_version': NdAppStore.currentTermsVersion,
        },
        'mesh': <String, dynamic>{
          'logged_in': true,
          'username': 'sunnypea',
          'device_name': 'MacBook-Pro',
          'virtual_ip': '10.99.0.10',
          'virtual_cidr': '10.99.0.10/24',
          'daemon_running': true,
          'peers': const <dynamic>[],
        },
        'local_host': <String, dynamic>{
          'available': true,
          'running': true,
          'port': 47989,
          'mesh_running': true,
          'ssh_installed': true,
          'ssh_running': true,
        },
        'hosts': <Map<String, dynamic>>[
          <String, dynamic>{
            'id': 'windows-da48',
            'alias': 'DA48-Long-Windows-Workstation',
            'platform': 'windows',
            'source': 'cloud',
            'virtual_ip': '10.99.0.7',
            'hostname': '10.99.0.7',
            'pinned': true,
          },
          <String, dynamic>{
            'id': 'linux-x830',
            'alias': 'x830',
            'platform': 'linux',
            'source': 'cloud',
            'virtual_ip': '10.99.0.2',
            'hostname': '10.99.0.2',
          },
        ],
        'probes': <String, dynamic>{
          'windows-da48': <String, dynamic>{
            'host_id': 'windows-da48',
            'online': true,
            'is_p2p': true,
            'route_badge': 'P2P · UDP',
            'latency_ms': 1.2,
            'sunshine_reachable': true,
            'sunshine_busy': true,
            'ssh_reachable': false,
            'file_agent_reachable': true,
          },
          'linux-x830': <String, dynamic>{
            'host_id': 'linux-x830',
            'online': true,
            'is_p2p': true,
            'route_badge': 'TCP Relay',
            'latency_ms': 5.0,
            'sunshine_reachable': true,
            'ssh_reachable': true,
          },
        },
        'port_forwards': const <dynamic>[],
        'active_forward_ids': const <dynamic>[],
      };

  @override
  Future<Map<String, dynamic>> call(
    String method,
    String path, [
    Map<String, dynamic>? body,
  ]) async {
    calls.add((method, path, body));
    if (path == '/api/lan/pair/respond' && failLanRespond) {
      throw const EngineApiException(
        statusCode: 400,
        message: 'Pairing request expired before completion',
        code: 'EXPIRED',
      );
    }
    if (path == '/api/state') return _statePayload();
    if (path == '/api/mounts') {
      return <String, dynamic>{'ok': true, 'mounts': const <dynamic>[]};
    }
    if (path == '/api/lan/peers') {
      return <String, dynamic>{
        'ok': true,
        'local_ip': '192.168.31.10',
        'local_name': 'MacBook-Pro',
        'peer_fs_port': 48025,
        'peers': const <dynamic>[],
        'pending_incoming': const <dynamic>[],
      };
    }
    if (path == '/api/rooms') {
      return <String, dynamic>{
        'ok': true,
        'logged_in': true,
        'rooms': const <dynamic>[],
        'room_peers': const <dynamic>[],
        'guest_room': null,
      };
    }
    if (path == '/api/deeplink/pending') {
      return <String, dynamic>{'ok': true, 'invite': null};
    }
    return <String, dynamic>{'ok': true, 'state': _statePayload()};
  }

  @override
  Future<void> dispose() async {
    await _events.close();
  }
}

void main() {
  test('HostCapabilities does not infer SSH from Windows PeerFS metrics', () {
    const winHost = HostConfig(
      id: 'windows-da48',
      alias: 'DA48',
      platform: 'windows',
      source: 'cloud',
      virtualIp: '10.99.0.7',
    );
    const probe = HostProbe(
      hostId: 'windows-da48',
      online: true,
      sshReachable: false,
      fileAgentReachable: true,
      sunshineReachable: true,
      metrics: HostMetrics(osName: 'Windows 11 Pro', cpuPct: 12.0),
    );
    final caps = HostCapabilities.resolve(host: winHost, probe: probe);
    expect(caps.sshReachable, isFalse);
    expect(caps.supportsSsh, isFalse);
    expect(caps.supportsPty, isTrue);
    expect(caps.supportsFileTransfer, isTrue);
  });

  test('StreamTelemetry parses mobile bitrate_kbps into bitrateMbps', () {
    final tel = StreamTelemetry.fromJson(const <String, dynamic>{
      'fps': 60,
      'rtt_ms': 3.2,
      'codec': 'hevc',
      'bitrate_kbps': 25000,
    });
    expect(tel.bitrateMbps, closeTo(25.0, 0.001));
    expect(tel.formatCompactBadge(), contains('25.0 Mbps'));
  });

  testWidgets('MountEditorDialog submits single label key (no serde duplicate field)',
      (WidgetTester tester) async {
    final transport = _RecordingMockTransport();
    final store = NdAppStore(transport);
    await store.initialize();
    final toasts = NdToastController();
    const host = HostConfig(
      id: 'linux-x830',
      alias: 'x830',
      platform: 'linux',
      virtualIp: '10.99.0.2',
    );

    await tester.pumpWidget(
      MaterialApp(
        theme: NdTheme.dark(),
        home: Scaffold(
          body: Builder(
            builder: (ctx) => ElevatedButton(
              onPressed: () {
                showMountEditorDialog(ctx, store: store, toasts: toasts, host: host);
              },
              child: const Text('OPEN_MOUNT'),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('OPEN_MOUNT'));
    await tester.pumpAndSettle();

    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();

    final upsert = transport.calls.where((c) => c.$2 == '/api/mounts/upsert').toList();
    expect(upsert, hasLength(1));
    final mountMap = upsert.first.$3!['mount'] as Map<String, dynamic>;
    expect(mountMap.containsKey('label'), isTrue);
    expect(mountMap.containsKey('name'), isFalse);

    store.dispose();
    toasts.dispose();
    await transport.dispose();
  });

  testWidgets('IncomingLanPairDialog dismisses cleanly when Decline fails with 400 expired',
      (WidgetTester tester) async {
    final transport = _RecordingMockTransport()..failLanRespond = true;
    final store = NdAppStore(transport);
    await store.initialize();
    final toasts = NdToastController();
    const req = IncomingLanPairRequest(
      requestId: 'req-expired-1',
      requesterName: 'MacBook',
      requesterOs: 'macos',
      requesterIp: '192.168.31.10',
      code: '123456',
      expiresInSec: 30,
    );

    await tester.pumpWidget(
      MaterialApp(
        theme: NdTheme.dark(),
        home: Scaffold(
          body: Builder(
            builder: (ctx) => ElevatedButton(
              onPressed: () {
                showIncomingLanPairDialog(
                  ctx,
                  store: store,
                  toasts: toasts,
                  request: req,
                );
              },
              child: const Text('OPEN_LAN'),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('OPEN_LAN'));
    await tester.pumpAndSettle();
    expect(find.text(store.l10n.lanIncomingTitle), findsOneWidget);

    await tester.tap(find.text(store.l10n.lanRejectPair));
    await tester.pumpAndSettle();

    // Dialog MUST have dismissed instead of deadlocking
    expect(find.text(store.l10n.lanIncomingTitle), findsNothing);

    store.dispose();
    toasts.dispose();
    await transport.dispose();
  });

  testWidgets('DesktopShell sidebar renders with zero RenderFlex overflow at 296px and 320px mobile',
      (WidgetTester tester) async {
    final transport = _RecordingMockTransport();
    final store = NdAppStore(transport);
    await store.initialize();
    final toasts = NdToastController();

    // Desktop 1200x800 (sidebar default 296px with P2P · UDP + TCP Relay + sunshineBusy)
    tester.view.physicalSize = const Size(1200, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);

    await tester.pumpWidget(
      MaterialApp(
        theme: NdTheme.dark(),
        home: DesktopShell(store: store, toasts: toasts),
      ),
    );
    await tester.pump(const Duration(milliseconds: 300));
    expect(tester.takeException(), isNull);

    // Narrow mobile 320x700 with P2P · UDP
    tester.view.physicalSize = const Size(320, 700);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(tester.takeException(), isNull);

    store.dispose();
    toasts.dispose();
    await transport.dispose();
  });
}
