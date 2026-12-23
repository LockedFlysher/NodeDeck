import 'dart:async';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nodedeck_client/nodedeck_client.dart';
import 'package:nodedeck_flutter/main.dart';

class _MockEngineTransport implements EngineTransport {
  _MockEngineTransport({String language = 'en'}) : _language = language;

  final StreamController<EngineEvent> _events = StreamController<EngineEvent>.broadcast();
  String _language;
  String _theme = 'system';
  String _meshRoutingMode = 'latency';
  bool _requireSameAccountPwd = false;
  String _accessPassword = 'nd-local-4090';

  Map<String, dynamic> _buildState() {
    return <String, dynamic>{
      'host_platform': 'macos',
      'settings': <String, dynamic>{
        'language': _language,
        'mesh_routing_mode': _meshRoutingMode,
        'theme': _theme,
        'launch_at_login': false,
        'silent_start': false,
        'auto_start_host': true,
        'accepted_terms_version': NdAppStore.currentTermsVersion,
      },
      'account': <String, dynamic>{
        'logged_in': true,
        'username': 'alex',
        'display_name': 'Alex',
        'device_name': 'MacBook-Pro',
        'virtual_ip': '10.144.0.10',
        'virtual_cidr': '10.144.0.10/24',
        'routing_mode': _meshRoutingMode,
        'daemon_running': true,
        'peers': <Map<String, dynamic>>[
          <String, dynamic>{
            'hostname': 'gpu-lab-01',
            'ipv4': '10.144.0.21',
            'is_p2p': true,
            'tunnel_proto': 'udp',
            'latency_ms': 11.2,
          },
          <String, dynamic>{
            'hostname': 'studio-mac',
            'ipv4': '10.144.0.22',
            'is_p2p': true,
            'tunnel_proto': 'udp',
            'latency_ms': 6.8,
          },
        ],
      },
      'local_host': <String, dynamic>{
        'available': true,
        'running': true,
        'encoder': 'videotoolbox',
        'port': 47989,
        'paired_clients_count': 2,
        'ssh_installed': true,
        'ssh_running': true,
        'mesh_running': true,
        'full_ready': true,
      },
      'hosts': <Map<String, dynamic>>[
        // Deliberately place offline Cloud Windows first in raw order to verify sorting sinks it!
        <String, dynamic>{
          'id': 'h-win-off',
          'alias': 'win-gaming',
          'hostname': '10.144.0.30',
          'virtual_ip': '10.144.0.30',
          'http_port': 47989,
          'source': 'account',
          'device_id': 'dev-win-30',
          'platform': 'windows',
          'pinned': true,
        },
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
          'resolution': '1440p',
          'fps': 60,
        },
        <String, dynamic>{
          'id': 'h-mac',
          'alias': 'studio-mac',
          'hostname': '10.144.0.22',
          'virtual_ip': '10.144.0.22',
          'ssh_user': 'alex',
          'ssh_port': 22,
          'http_port': 47989,
          'source': 'account',
          'device_id': 'dev-mac-22',
          'platform': 'macos',
          'pinned': false,
        },
        <String, dynamic>{
          'id': 'h-ssh',
          'alias': 'prod-ssh-01',
          'hostname': '192.168.10.44',
          'ssh_user': 'ops',
          'ssh_port': 22,
          'http_port': 47989,
          'source': 'ssh_config',
          'platform': 'linux',
          'pinned': false,
        },
      ],
      'probes': <String, dynamic>{
        'h-win-off': <String, dynamic>{
          'host_id': 'h-win-off',
          'online': false,
          'ssh_reachable': false,
          'mesh_reachable': false,
          'sunshine_reachable': false,
          'sunshine_paired': true,
        },
        'h-gpu': <String, dynamic>{
          'host_id': 'h-gpu',
          'online': true,
          'ssh_reachable': true,
          'mesh_reachable': true,
          'file_agent_reachable': true,
          'sunshine_reachable': true,
          'sunshine_paired': true,
          'is_p2p': true,
          'route_badge': 'P2P',
          'latency_ms': 11.2,
          'metrics': <String, dynamic>{
            'os_name': 'Ubuntu 24.04 LTS',
            'kernel': '6.8.0',
            'arch': 'x86_64',
            'cpu_model': 'AMD Ryzen 9 7950X',
            'cpu_cores': 16,
            'cpu_pct': 24.0,
            'load_1m': 1.8,
            'mem_used_mb': 16384.0,
            'mem_total_mb': 65536.0,
            'disk_used_gb': 410.0,
            'disk_total_gb': 2000.0,
            'disk_pct': 20.5,
            'sunshine_running': true,
            'gpus': <Map<String, dynamic>>[
              <String, dynamic>{
                'index': 0,
                'vendor': 'NVIDIA',
                'name': 'RTX 4090',
                'utilization_pct': 38.0,
                'memory_used_mb': 6144.0,
                'memory_total_mb': 24576.0,
                'temperature_c': 54.0,
                'power_watts': 145.0,
              },
            ],
          },
        },
        'h-mac': <String, dynamic>{
          'host_id': 'h-mac',
          'online': true,
          'ssh_reachable': true,
          'mesh_reachable': true,
          'file_agent_reachable': true,
          'sunshine_reachable': true,
          'sunshine_paired': true,
          'is_p2p': true,
          'route_badge': 'P2P',
          'latency_ms': 6.8,
          'metrics': <String, dynamic>{
            'os_name': 'macOS 15.2',
            'arch': 'arm64',
            'cpu_model': 'Apple M3 Max',
            'cpu_cores': 14,
            'cpu_pct': 12.5,
            'mem_used_mb': 18432.0,
            'mem_total_mb': 65536.0,
            'disk_used_gb': 320.0,
            'disk_total_gb': 1000.0,
            'disk_pct': 32.0,
            'sunshine_running': true,
          },
        },
        'h-ssh': <String, dynamic>{
          'host_id': 'h-ssh',
          'online': true,
          'ssh_reachable': true,
          'mesh_reachable': false,
          'sunshine_reachable': false,
          'sunshine_paired': false,
          'latency_ms': 2.1,
          'metrics': <String, dynamic>{
            'os_name': 'Debian 12',
            'arch': 'x86_64',
            'cpu_cores': 8,
            'cpu_pct': 8.0,
            'mem_used_mb': 4096.0,
            'mem_total_mb': 32768.0,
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
    switch (path) {
      case '/api/state':
        return _buildState();
      case '/api/settings':
        if (body != null) {
          if (body['language'] is String) _language = body['language'] as String;
          if (body['theme'] is String) _theme = body['theme'] as String;
          if (body['mesh_routing_mode'] is String) {
            _meshRoutingMode = body['mesh_routing_mode'] as String;
          }
        }
        return <String, dynamic>{'ok': true, 'state': _buildState()};
      case '/api/rooms':
        return const <String, dynamic>{
          'ok': true,
          'logged_in': true,
          'rooms': <Map<String, dynamic>>[],
          'room_peers': <Map<String, dynamic>>[],
        };
      case '/api/local-host/display-privacy':
        return const <String, dynamic>{
          'ok': true,
          'os': 'macos',
          'privacy_active': false,
          'virtual_display_active': false,
          'virtual_display_supported': true,
          'virtual_display_backend': 'CGVirtualDisplay',
          'displays': <Map<String, dynamic>>[
            <String, dynamic>{
              'id': '1',
              'name': 'Built-in Retina Display',
              'width': 3024,
              'height': 1964,
              'is_primary': true,
              'is_builtin': true,
            },
          ],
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
        if (method == 'POST' && body != null) {
          final act = (body['action'] ?? '').toString();
          if (act == 'set_policy' && body['require_same_account_password'] is bool) {
            _requireSameAccountPwd = body['require_same_account_password'] as bool;
          } else if (act == 'set' && body['password'] is String) {
            _accessPassword = body['password'] as String;
          } else if (act == 'regenerate') {
            _accessPassword = 'nd-regen-9999';
          }
        }
        return <String, dynamic>{
          'ok': true,
          'password': _accessPassword,
          'require_same_account_password': _requireSameAccountPwd,
          'authorized_count': 2,
        };
      case '/api/mounts':
        return const <String, dynamic>{'ok': true, 'mounts': <Map<String, dynamic>>[]};
      case '/api/ops/vscode/workspaces':
        return const <String, dynamic>{'ok': true, 'workspaces': <Map<String, dynamic>>[]};
      default:
        return <String, dynamic>{'ok': true, 'state': _buildState()};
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
    'NodeDeckApp renders sorted multi-host sidebar, zero-duplicate Hero Launchpad, and all destinations cleanly',
    (WidgetTester tester) async {
      // Wide desktop viewport (accounts for wider monospace-like Ahem test font metrics).
      tester.view.physicalSize = const Size(1680, 960);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final transport = _MockEngineTransport(language: 'en');
      addTearDown(transport.dispose);

      await tester.pumpWidget(NodeDeckApp(transport: transport));
      await tester.pumpAndSettle();

      // 1. Sidebar renders Cloud + Local SSH hosts, with offline Cloud Win sunk to bottom.
      expect(find.text('gpu-lab-01'), findsWidgets);
      expect(find.text('studio-mac'), findsOneWidget);
      expect(find.text('prod-ssh-01'), findsOneWidget);
      expect(find.text('win-gaming'), findsOneWidget);

      final gpuY = tester.getTopLeft(find.text('gpu-lab-01').first).dy;
      final macY = tester.getTopLeft(find.text('studio-mac')).dy;
      final sshY = tester.getTopLeft(find.text('prod-ssh-01')).dy;
      final offlineWinY = tester.getTopLeft(find.text('win-gaming')).dy;

      expect(offlineWinY, greaterThan(gpuY), reason: 'Offline host must sink below online GPU host');
      expect(offlineWinY, greaterThan(macY), reason: 'Offline host must sink below online Mac host');
      expect(offlineWinY, greaterThan(sshY), reason: 'Offline host must sink below online SSH host');

      // 2. Clicking a host renders Hero Launchpad and Desktop & Network tab has ZERO duplicate action buttons.
      await tester.tap(find.text('studio-mac'));
      await tester.pumpAndSettle();

      expect(find.text('Remote Desktop'), findsOneWidget);
      expect(find.text('Secondary Display'), findsOneWidget);
      expect(find.text('Terminal'), findsOneWidget);
      expect(find.text('File Transfer'), findsOneWidget);

      // Switch to Desktop & Network tab and assert zero duplicate launchpad buttons.
      await tester.tap(find.text('Desktop & Network'));
      await tester.pumpAndSettle();

      expect(find.text('Remote Desktop'), findsOneWidget);
      expect(find.text('Secondary Display'), findsOneWidget);
      expect(find.text('Terminal'), findsOneWidget);
      expect(find.text('File Transfer'), findsOneWidget);

      // 3. Switch to Co-op Rooms destination cleanly.
      await tester.tap(find.text('Co-op Rooms'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      // 4. Switch to Remote Assist destination cleanly.
      await tester.tap(find.text('Remote Assist'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      // 5. Switch to Settings destination and traverse all 3 sub-tabs cleanly.
      await tester.tap(find.text('Local Host'));
      await tester.pumpAndSettle();
      expect(find.text('Host & Settings'), findsOneWidget);
      expect(find.text('Account & Mesh'), findsOneWidget);
      expect(find.text('General & Updates'), findsOneWidget);
      expect(find.text('Local Security & Access Password'), findsOneWidget);

      // Account & Mesh sub-tab
      await tester.tap(find.text('Account & Mesh'));
      await tester.pumpAndSettle();
      expect(find.textContaining('Active Mesh Peers'), findsOneWidget);
      expect(find.text('10.144.0.21'), findsWidgets);
      expect(find.text('P2P · udp · 11ms'), findsOneWidget);

      // General & Updates sub-tab
      await tester.tap(find.text('General & Updates'));
      await tester.pumpAndSettle();
      expect(find.text('Software Update'), findsOneWidget);
      expect(find.text('Security & Open-Source Licenses'), findsOneWidget);
      expect(find.text('Quit NodeDeck'), findsWidgets);

      // Open User Agreement / Open-Source Attribution dialog and verify crisp render + close.
      await tester.tap(find.text('View'));
      await tester.pumpAndSettle();
      expect(find.text('GPL-3.0'), findsWidgets);
      expect(find.text('LGPL-3.0'), findsOneWidget);
      await tester.tap(find.text('Close'));
      await tester.pumpAndSettle();

      // Open Software Update dialog cleanly.
      await tester.tap(find.text('Check for Updates'));
      await tester.pumpAndSettle();
      expect(find.text('You are up to date'), findsOneWidget);
      await tester.tap(find.text('Close'));
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
    },
  );
}
