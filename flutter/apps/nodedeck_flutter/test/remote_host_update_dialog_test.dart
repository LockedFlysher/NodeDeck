import 'dart:async';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nodedeck_client/nodedeck_client.dart';
import 'package:nodedeck_flutter/features/host_detail/host_detail_view.dart';
import 'package:nodedeck_flutter/features/modals/remote_host_update_dialog.dart';
import 'package:nodedeck_flutter/features/sidebar/sidebar_view.dart';
import 'package:nodedeck_ui/nodedeck_ui.dart';

class _RemoteUpdateMockTransport implements EngineTransport {
  _RemoteUpdateMockTransport({
    this.unsupported = false,
    this.agentVersion = '4.0.16',
  });

  final bool unsupported;
  String agentVersion;
  final String targetVersion = '4.0.17';
  final StreamController<EngineEvent> _events =
      StreamController<EngineEvent>.broadcast();

  int _pollCount = 0;
  int _restartPollCount = 0;
  final List<String> callLog = <String>[];

  Map<String, dynamic> _stateJson() => <String, dynamic>{
        'host_platform': 'macos',
        'settings': <String, dynamic>{
          'language': 'zh',
          'theme': 'dark',
          'accepted_terms_version': NdAppStore.currentTermsVersion,
        },
        'account': const <String, dynamic>{
          'logged_in': true,
          'username': 'sunnypea',
          'virtual_ip': '10.99.0.10',
          'daemon_running': true,
        },
        'hosts': const <Map<String, dynamic>>[
          <String, dynamic>{
            'id': 'h-x830',
            'alias': 'x830',
            'hostname': '10.99.0.2',
            'virtual_ip': '10.99.0.2',
            'platform': 'linux',
            'source': 'account',
            'device_id': 'linux-x830',
          },
        ],
        'probes': <String, dynamic>{
          'h-x830': <String, dynamic>{
            'host_id': 'h-x830',
            'online': true,
            'file_agent_reachable': true,
            'mesh_reachable': true,
            'is_p2p': true,
            'route_badge': 'P2P',
            'latency_ms': 4.0,
            'agent_version': agentVersion,
            'remote_update_supported': !unsupported,
          },
        },
      };

  @override
  Future<Map<String, dynamic>> call(
    String method,
    String path, [
    Map<String, dynamic>? body,
  ]) async {
    callLog.add('$method $path');
    if (path == '/api/state' || path.startsWith('/api/hosts/probe')) {
      if (path.startsWith('/api/hosts/probe')) {
        _restartPollCount++;
        if (_restartPollCount >= 2) {
          agentVersion = targetVersion;
        }
      }
      return <String, dynamic>{'ok': true, ..._stateJson(), 'state': _stateJson()};
    }
    if (path == '/api/hosts/update/check') {
      if (unsupported) {
        throw const EngineApiException(
          statusCode: 501,
          code: 'REMOTE_UPDATE_UNSUPPORTED',
          message: 'Legacy host without remote update',
        );
      }
      return <String, dynamic>{
        'ok': true,
        'update': <String, dynamic>{
          'current_version': agentVersion,
          'latest_version': targetVersion,
          'has_update': isVersionOlderThan(agentVersion, targetVersion),
          'state': 'available',
          'release_title': 'NodeDeck v$targetVersion',
          'release_notes': 'One-click remote host update',
          'platform': 'linux',
          'privileged_updater': true,
        },
      };
    }
    if (path == '/api/hosts/update/install') {
      return <String, dynamic>{
        'ok': true,
        'started': true,
        'update': <String, dynamic>{
          'current_version': agentVersion,
          'latest_version': targetVersion,
          'has_update': true,
          'state': 'downloading',
          'bytes_received': 1024 * 1024 * 5,
          'total_bytes': 1024 * 1024 * 20,
          'platform': 'linux',
        },
      };
    }
    if (path.startsWith('/api/hosts/update/status')) {
      _pollCount++;
      if (_pollCount == 1) {
        return <String, dynamic>{
          'ok': true,
          'update': <String, dynamic>{
            'current_version': agentVersion,
            'latest_version': targetVersion,
            'has_update': true,
            'state': 'downloading',
            'bytes_received': 1024 * 1024 * 15,
            'total_bytes': 1024 * 1024 * 20,
            'platform': 'linux',
          },
        };
      }
      if (_pollCount == 2) {
        return <String, dynamic>{
          'ok': true,
          'update': <String, dynamic>{
            'current_version': agentVersion,
            'latest_version': targetVersion,
            'has_update': true,
            'state': 'installing',
            'platform': 'linux',
          },
        };
      }
      if (_pollCount == 3) {
        // Simulate transient drop while dpkg restarts nodedeck-mesh.service
        throw const EngineApiException(
          statusCode: 502,
          code: 'PEER_UNREACHABLE',
          message: 'Connection reset during restart',
        );
      }
      agentVersion = targetVersion;
      return <String, dynamic>{
        'ok': true,
        'update': <String, dynamic>{
          'current_version': targetVersion,
          'latest_version': targetVersion,
          'has_update': false,
          'state': 'up_to_date',
          'platform': 'linux',
        },
      };
    }
    if (path == '/api/hosts/update/cancel') {
      return <String, dynamic>{
        'ok': true,
        'update': <String, dynamic>{
          'current_version': agentVersion,
          'latest_version': targetVersion,
          'has_update': true,
          'state': 'available',
        },
      };
    }
    return const <String, dynamic>{'ok': true};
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
    'RemoteHostUpdateDialog flows check -> download -> restart disconnect -> upgraded completion',
    (tester) async {
      final transport = _RemoteUpdateMockTransport();
      final store = NdAppStore(transport);
      await store.initialize();
      addTearDown(() async {
        store.dispose();
        await transport.dispose();
      });
      final toasts = NdToastController();
      addTearDown(toasts.dispose);
      final host = store.engineState.hosts.first;

      await tester.pumpWidget(
        MaterialApp(
          theme: NdTheme.dark(),
          home: Scaffold(
            body: Builder(
              builder: (context) => ElevatedButton(
                onPressed: () => showRemoteHostUpdateDialog(
                  context,
                  store: store,
                  toasts: toasts,
                  host: host,
                  pollInterval: const Duration(milliseconds: 50),
                  restartPollInterval: const Duration(milliseconds: 50),
                  restartTimeout: const Duration(seconds: 5),
                ),
                child: const Text('Open'),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('Open'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      expect(find.text('v4.0.16 → v4.0.17'), findsOneWidget);
      final installBtn = find.byKey(const ValueKey<String>('remote_update_install_btn'));
      expect(installBtn, findsOneWidget);

      await tester.tap(installBtn);
      await tester.pump();
      // Poll 1 (downloading), Poll 2 (installing -> enter restart wait)
      await tester.pump(const Duration(milliseconds: 60));
      await tester.pump(const Duration(milliseconds: 60));
      expect(find.text(store.l10n.remoteUpdateRestarting), findsOneWidget);

      // Restart Poll 3 (transient drop ignored), Poll 4 (reconnected with 4.0.17)
      await tester.pump(const Duration(milliseconds: 60));
      await tester.pump(const Duration(milliseconds: 60));

      expect(
        find.byKey(const ValueKey<String>('remote_update_completed_banner')),
        findsOneWidget,
      );
      expect(find.text('远程更新完成！已升级至 v4.0.17'), findsOneWidget);
    },
  );

  testWidgets(
    'RemoteHostUpdateDialog shows legacy upgrade hint on REMOTE_UPDATE_UNSUPPORTED',
    (tester) async {
      final transport = _RemoteUpdateMockTransport(
        unsupported: true,
        agentVersion: '4.0.12',
      );
      final store = NdAppStore(transport);
      await store.initialize();
      addTearDown(() async {
        store.dispose();
        await transport.dispose();
      });
      final toasts = NdToastController();
      addTearDown(toasts.dispose);
      final host = store.engineState.hosts.first;

      await tester.pumpWidget(
        MaterialApp(
          theme: NdTheme.dark(),
          home: Scaffold(
            body: Builder(
              builder: (context) => ElevatedButton(
                onPressed: () => showRemoteHostUpdateDialog(
                  context,
                  store: store,
                  toasts: toasts,
                  host: host,
                ),
                child: const Text('Open'),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('Open'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      expect(find.text(store.l10n.remoteUpdateUnsupportedHint), findsOneWidget);
      expect(
        find.byKey(const ValueKey<String>('remote_update_install_btn')),
        findsNothing,
      );
    },
  );

  testWidgets(
    'HostDetailView shows agent version badge, update pill, and overflow menu item',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final transport = _RemoteUpdateMockTransport(agentVersion: '4.0.12');
      final store = NdAppStore(transport);
      await store.initialize();
      store.selectHost('h-x830');
      addTearDown(() async {
        store.dispose();
        await transport.dispose();
      });
      final toasts = NdToastController();
      addTearDown(toasts.dispose);

      await tester.pumpWidget(
        MaterialApp(
          theme: NdTheme.dark(),
          home: Scaffold(
            body: HostDetailView(
              store: store,
              toasts: toasts,
              onAddHost: () {},
              onEditHost: (_) {},
              onOpenFileTransfer: (_) {},
              onOpenPtyTerminal: (_) {},
              onPairPin: (_) {},
              onAddForward: () {},
              onOpenEncoderSettings: (_) {},
              onAddMount: () {},
            ),
          ),
        ),
      );
      await tester.pump();

      expect(find.text('v4.0.12'), findsWidgets);
      expect(
        find.byKey(const ValueKey<String>('host_remote_update_badge')),
        findsOneWidget,
      );

      await tester.tap(find.byTooltip(store.l10n.moreActions));
      await tester.pumpAndSettle();
      expect(find.text(store.l10n.remoteUpdateHost), findsOneWidget);
    },
  );

  test('HostProbe.isBehindVersion treats legacy <4.0.17 hosts as outdated', () {
    const legacy = HostProbe(
      hostId: 'h-legacy',
      online: true,
      agentVersion: '<4.0.17',
    );
    expect(legacy.isLegacyAgent, isTrue);
    expect(legacy.displayAgentVersion, '<v4.0.17');
    expect(legacy.isBehindVersion('4.0.19'), isTrue);

    const current = HostProbe(
      hostId: 'h-cur',
      online: true,
      agentVersion: '4.0.19',
    );
    expect(current.isLegacyAgent, isFalse);
    expect(current.displayAgentVersion, 'v4.0.19');
    expect(current.isBehindVersion('4.0.19'), isFalse);

    const offline = HostProbe(
      hostId: 'h-off',
      online: false,
      agentVersion: '4.0.17',
    );
    expect(offline.isBehindVersion('4.0.19'), isFalse);
  });

  testWidgets(
    'Sidebar displays outdated version pill, prompts confirmation once per session, and OverviewTab shows banner',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final transport = _RemoteUpdateMockTransport(agentVersion: '4.0.17');
      final store = NdAppStore(transport);
      await store.initialize();
      addTearDown(() async {
        store.dispose();
        await transport.dispose();
      });
      final toasts = NdToastController();
      addTearDown(toasts.dispose);

      await tester.pumpWidget(
        MaterialApp(
          theme: NdTheme.dark(),
          home: Scaffold(
            body: Row(
              children: [
                SizedBox(
                  width: 280,
                  child: SidebarView(
                    store: store,
                    toasts: toasts,
                    onAddHost: () {},
                    onEditHost: (_) {},
                    onOpenFileTransfer: (_) {},
                    onOpenPtyTerminal: (_) {},
                    onOpenLanPairing: () {},
                    onPairPin: (_) {},
                    onOpenEncoderSettings: (_) {},
                  ),
                ),
                Expanded(
                  child: HostDetailView(
                    store: store,
                    toasts: toasts,
                    onAddHost: () {},
                    onEditHost: (_) {},
                    onOpenFileTransfer: (_) {},
                    onOpenPtyTerminal: (_) {},
                    onPairPin: (_) {},
                    onAddForward: () {},
                    onOpenEncoderSettings: (_) {},
                    onAddMount: () {},
                  ),
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pump();

      // Sidebar shows v4.0.17 ↑ warning badge
      expect(find.text('v4.0.17 ↑'), findsOneWidget);
      // OverviewTab shows prominent outdated banner
      expect(
        find.byKey(const ValueKey<String>('overview_remote_update_banner')),
        findsOneWidget,
      );

      // Tapping outdated host in sidebar pops confirmation dialog
      await tester.tap(find.byKey(const ValueKey<String>('h-x830')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 150));
      expect(find.text(store.l10n.remoteUpdateConfirmTitle), findsOneWidget);
      expect(
        find.byKey(const ValueKey<String>('remote_update_confirm_btn')),
        findsOneWidget,
      );

      // Dismiss with "稍后再说"
      await tester.tap(find.text(store.l10n.remoteUpdateConfirmLater));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 150));
      expect(find.text(store.l10n.remoteUpdateConfirmTitle), findsNothing);

      // Tapping the host again in the same session must NOT nag again
      await tester.tap(find.byKey(const ValueKey<String>('h-x830')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 150));
      expect(find.text(store.l10n.remoteUpdateConfirmTitle), findsNothing);
    },
  );
}
