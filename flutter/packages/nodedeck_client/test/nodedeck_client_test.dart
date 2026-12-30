import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nodedeck_client/nodedeck_client.dart';

class MockEngineTransport implements EngineTransport {
  final List<(String method, String path, Map<String, dynamic>? body)> calls =
      <(String, String, Map<String, dynamic>?)>[];
  final Map<String, Future<Map<String, dynamic>> Function(Map<String, dynamic>?)> handlers =
      <String, Future<Map<String, dynamic>> Function(Map<String, dynamic>?)>{};
  final StreamController<EngineEvent> eventController =
      StreamController<EngineEvent>.broadcast();

  void whenCall(
    String method,
    String path,
    Future<Map<String, dynamic>> Function(Map<String, dynamic>? body) handler,
  ) {
    handlers['${method.toUpperCase()} $path'] = handler;
  }

  @override
  Future<Map<String, dynamic>> call(
    String method,
    String path, [
    Map<String, dynamic>? body,
  ]) async {
    calls.add((method.toUpperCase(), path, body));
    final key = '${method.toUpperCase()} $path';
    final h = handlers[key];
    if (h == null) {
      return <String, dynamic>{'ok': true};
    }
    return h(body);
  }

  @override
  Stream<EngineEvent> events() => eventController.stream;

  @override
  Future<void> dispose() async {
    await eventController.close();
  }
}

Map<String, dynamic> sampleEngineStateJson() {
  return <String, dynamic>{
    'host_platform': 'macos',
    'hosts': <Map<String, dynamic>>[
      <String, dynamic>{
        'id': 'h-offline-pinned',
        'alias': 'Alpha-Offline',
        'hostname': '10.66.0.10',
        'virtual_ip': '10.66.0.10',
        'pinned': true,
        'source': 'account',
        'device_id': 'dev-1',
        'platform': 'windows',
      },
      <String, dynamic>{
        'id': 'h-online-b',
        'alias': 'Bravo-GPU',
        'hostname': '10.66.0.11',
        'virtual_ip': '10.66.0.11',
        'pinned': false,
        'source': 'ssh_config',
        'platform': 'linux',
        'resolution': '1440p',
        'fps': 120,
      },
      <String, dynamic>{
        'id': 'h-online-pinned',
        'alias': 'Zulu-Pinned',
        'hostname': '10.66.0.12',
        'virtual_ip': '10.66.0.12',
        'pinned': true,
        'source': 'account',
        'device_id': 'dev-2',
        'platform': 'linux',
      },
      <String, dynamic>{
        'id': 'h-self',
        'alias': 'Charlie-Mac',
        'hostname': '10.66.0.1',
        'virtual_ip': '10.66.0.1',
        'pinned': false,
        'source': 'account',
        'device_id': 'dev-self',
        'platform': 'macos',
      },
      <String, dynamic>{
        'id': 'h-mobile',
        'alias': 'iPad-Pro',
        'hostname': '10.66.0.20',
        'virtual_ip': '10.66.0.20',
        'source': 'account',
        'device_id': 'dev-ipad',
        'platform': 'ios',
      },
    ],
    'probes': <String, dynamic>{
      'h-offline-pinned': <String, dynamic>{
        'host_id': 'h-offline-pinned',
        'online': false,
        'active_address': '10.66.0.10',
        'route_badge': 'Mesh',
      },
      'h-online-b': <String, dynamic>{
        'host_id': 'h-online-b',
        'online': true,
        'ssh_reachable': true,
        'file_agent_reachable': true,
        'sunshine_reachable': true,
        'sunshine_paired': true,
        'active_address': '10.66.0.11',
        'route_badge': 'P2P',
        'is_p2p': true,
        'latency_ms': 4.2,
        'metrics': <String, dynamic>{
          'os_name': 'Ubuntu 24.04',
          'cpu_cores': 16,
          'cpu_pct': 34.5,
          'mem_used_mb': 16384,
          'mem_total_mb': 65536,
          'disk_used_gb': 420,
          'disk_total_gb': 1000,
          'disk_pct': 42.0,
          'gpus': <Map<String, dynamic>>[
            <String, dynamic>{
              'index': 0,
              'vendor': 'NVIDIA',
              'name': 'RTX 4090',
              'utilization_pct': 78.0,
              'memory_used_mb': 18432,
              'memory_total_mb': 24576,
              'temperature_c': 68.0,
              'power_watts': 310.0,
            },
          ],
          'slurm_nodes': <Map<String, dynamic>>[
            <String, dynamic>{
              'name': 'node01',
              'partition': 'gpu',
              'state': 'idle',
              'cpus_alloc': 0,
              'cpus_total': 64,
              'memory_mb': 262144,
              'gres': 'gpu:4',
            },
          ],
          'top_processes': <Map<String, dynamic>>[
            <String, dynamic>{
              'pid': 1234,
              'user': 'alice',
              'cpu_pct': 98.4,
              'mem_pct': 12.5,
              'command': 'python train.py',
            },
          ],
        },
      },
      'h-online-pinned': <String, dynamic>{
        'host_id': 'h-online-pinned',
        'online': true,
        'ssh_reachable': true,
        'sunshine_paired': false,
        'active_address': '10.66.0.12',
        'route_badge': 'Relay',
        'latency_ms': 38.0,
      },
      'h-self': <String, dynamic>{
        'host_id': 'h-self',
        'online': false,
        'is_current_device': true,
        'active_address': '10.66.0.1',
        'route_badge': 'Local',
      },
      'h-mobile': <String, dynamic>{
        'host_id': 'h-mobile',
        'online': true,
        'active_address': '10.66.0.20',
        'route_badge': 'P2P',
      },
    },
    'mesh': <String, dynamic>{
      'logged_in': true,
      'username': 'alice',
      'display_name': 'Alice',
      'server_url': 'https://example.test/nodedeck-api',
      'device_name': 'Charlie-Mac',
      'virtual_ip': '10.66.0.1',
      'virtual_cidr': '10.66.0.1/24',
      'routing_mode': 'latency',
      'daemon_running': true,
      'peers': <Map<String, dynamic>>[
        <String, dynamic>{
          'ipv4': '10.66.0.11',
          'hostname': 'Bravo-GPU',
          'is_p2p': true,
          'hop_count': 1,
          'tunnel_proto': 'udp',
          'latency_ms': 4.2,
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
    'port_forwards': <Map<String, dynamic>>[
      <String, dynamic>{
        'id': 'pf-1',
        'host_id': 'h-online-b',
        'name': 'Jupyter',
        'direction': 'local',
        'local_port': 8888,
        'remote_host': '127.0.0.1',
        'remote_port': 8888,
      },
    ],
    'active_forward_ids': <String>['pf-1'],
    'settings': <String, dynamic>{
      'language': 'en',
      'mesh_routing_mode': 'latency',
      'theme': 'dark',
      'launch_at_login': true,
      'accepted_terms_version': '2026-01',
    },
    'state_dir': '/tmp/nodedeck',
    'client_unique_id': 'cid-123',
    'update': <String, dynamic>{
      'current_version': '4.0.0',
      'latest_version': '4.1.0',
      'has_update': true,
      'state': 'available',
      'bytes_received': 50,
      'total_bytes': 100,
    },
  };
}

void main() {
  group('Models & Capabilities', () {
    test('parses complete Rust EngineState payload accurately', () {
      final state = EngineState.fromJson(sampleEngineStateJson());
      expect(state.hostPlatform, 'macos');
      expect(state.hosts.length, 5);
      expect(state.account.loggedIn, isTrue);
      expect(state.account.virtualIp, '10.66.0.1');
      expect(state.account.peers.single.routeBadge, 'P2P');
      expect(state.localHost.fullReady, isTrue);
      expect(state.settings.locale, NdLocale.en);
      expect(state.update.hasUpdate, isTrue);
      expect(state.update.downloadPercent, 50);

      final gpuProbe = state.probes['h-online-b']!;
      expect(gpuProbe.metrics!.gpus.single.name, 'RTX 4090');
      expect(gpuProbe.metrics!.gpus.single.vramFraction, closeTo(0.75, 0.001));
      expect(gpuProbe.metrics!.slurmNodes.single.isIdle, isTrue);
      expect(gpuProbe.metrics!.topProcesses.single.pid, 1234);
    });

    test('HostCapabilities resolves self, mobile, windows, and linux hosts accurately', () {
      final state = EngineState.fromJson(sampleEngineStateJson());
      final selfHost = state.hosts.firstWhere((h) => h.id == 'h-self');
      final selfCaps = HostCapabilities.resolve(
        host: selfHost,
        probe: state.probes[selfHost.id],
        localVirtualIp: state.account.virtualIp,
        localHostPlatform: state.hostPlatform,
      );
      expect(selfCaps.isSelf, isTrue);
      expect(selfCaps.platform, 'macos');
      expect(selfCaps.supportsRemoteDesktop, isFalse);
      expect(selfCaps.supportsSsh, isFalse);

      final mobileHost = state.hosts.firstWhere((h) => h.id == 'h-mobile');
      final mobileCaps = HostCapabilities.resolve(
        host: mobileHost,
        probe: state.probes[mobileHost.id],
      );
      expect(mobileCaps.isMobile, isTrue);
      expect(mobileCaps.platformLabel, 'iOS / iPadOS');
      expect(mobileCaps.supportsFileTransfer, isFalse);

      final linuxHost = state.hosts.firstWhere((h) => h.id == 'h-online-b');
      final linuxCaps = HostCapabilities.resolve(
        host: linuxHost,
        probe: state.probes[linuxHost.id],
      );
      expect(linuxCaps.supportsRemoteDesktop, isTrue);
      expect(linuxCaps.supportsSsh, isTrue);
      expect(linuxCaps.supportsFileTransfer, isTrue);
    });

    test('parses CoopRoomsPayload, TransferTask, and DisplayPrivacyStatus', () {
      final rooms = CoopRoomsPayload.fromJson(<String, dynamic>{
        'logged_in': true,
        'rooms': <Map<String, dynamic>>[
          <String, dynamic>{
            'id': 'r-1',
            'room_type': 'game',
            'room_code': 'K7M9P2',
            'name': 'MC Night',
            'game_name': 'Minecraft',
            'is_active_on_this_device': true,
            'exposed_ports': <Map<String, dynamic>>[
              <String, dynamic>{'port': 25565, 'protocol': 'tcp', 'label': 'MC'},
            ],
            'members': <Map<String, dynamic>>[
              <String, dynamic>{
                'user_id': 7,
                'username': 'bob',
                'display_name': 'Bob',
                'virtual_ip': '10.100.1.2',
                'online': true,
              },
            ],
          },
        ],
      });
      expect(rooms.activeGameRoom?.roomCode, 'K7M9P2');
      expect(rooms.activeGameRoom?.exposedPorts.single.port, 25565);
      expect(rooms.activeGameRoom?.members.single.effectiveName, 'Bob');

      final task = TransferTask.fromJson(<String, dynamic>{
        'id': 't-1',
        'host_id': 'h-online-b',
        'name': 'weights.safetensors',
        'direction': 'upload',
        'bytes_transferred': 500,
        'total_bytes': 1000,
        'status': 'transferring',
      });
      expect(task.isActive, isTrue);
      expect(task.progressFraction, closeTo(0.5, 0.001));

      final dp = DisplayPrivacyStatus.fromJson(<String, dynamic>{
        'ok': true,
        'os': 'windows',
        'privacy_active': true,
        'virtual_display_supported': true,
        'displays': <Map<String, dynamic>>[
          <String, dynamic>{'id': 'd1', 'name': 'Primary', 'width': 2560, 'height': 1440, 'is_primary': true},
        ],
      });
      expect(dp.privacyActive, isTrue);
      expect(dp.displays.single.width, 2560);
    });
  });

  group('NdAppStore & MockEngineTransport', () {
    test('sortedFilteredHosts follows strict online/self -> pinned -> alias order', () async {
      final transport = MockEngineTransport();
      transport.whenCall('GET', '/api/state', (_) async => sampleEngineStateJson());

      final store = NdAppStore(transport);
      addTearDown(() async {
        store.dispose();
        await transport.dispose();
      });

      await store.initialize();
      final ids = store.sortedFilteredHosts.map((h) => h.id).toList();
      // Online/self group first:
      // 1. h-online-pinned (online + pinned)
      // 2. h-online-b (Bravo-GPU, online, unpinned)
      // 3. h-self (Charlie-Mac, isSelf, unpinned)
      // 4. h-mobile (iPad-Pro, online, unpinned)
      // Offline group next:
      // 5. h-offline-pinned (Alpha-Offline, offline + pinned)
      expect(ids, <String>[
        'h-online-pinned',
        'h-online-b',
        'h-self',
        'h-mobile',
        'h-offline-pinned',
      ]);

      store.setHostFilter(NdHostFilter.gpu);
      expect(store.sortedFilteredHosts.map((h) => h.id).toList(), <String>['h-online-b']);

      store.setHostFilter(NdHostFilter.all);
      store.setSearchQuery('10.66.0.12');
      expect(store.sortedFilteredHosts.map((h) => h.id).toList(), <String>['h-online-pinned']);
    });

    test('handles HOST_AUTH_REQUIRED, HOST_STREAM_BUSY, and LOCAL_STREAM_ACTIVE cleanly', () async {
      final transport = MockEngineTransport();
      transport.whenCall('GET', '/api/state', (_) async => sampleEngineStateJson());

      final store = NdAppStore(transport);
      addTearDown(() async {
        store.dispose();
        await transport.dispose();
      });
      await store.initialize();

      // 1. HOST_AUTH_REQUIRED sets pendingAuthHostId
      transport.whenCall('POST', '/api/stream/start', (_) async {
        throw const EngineApiException(
          statusCode: 200,
          code: 'HOST_AUTH_REQUIRED',
          message: 'Password required',
        );
      });
      await expectLater(
        store.startStream('h-online-b'),
        throwsA(isA<EngineApiException>().having((e) => e.isHostAuthRequired, 'isHostAuthRequired', isTrue)),
      );
      expect(store.pendingAuthHostId, 'h-online-b');

      // 2. HOST_STREAM_BUSY sets pendingStreamConflict
      transport.whenCall('POST', '/api/stream/start', (_) async {
        throw const EngineApiException(
          statusCode: 200,
          code: 'HOST_STREAM_BUSY',
          message: 'Host is busy',
        );
      });
      await expectLater(
        store.startStream('h-online-b', secondaryDisplay: true, placement: 'left'),
        throwsA(isA<EngineApiException>().having((e) => e.isHostStreamBusy, 'isHostStreamBusy', isTrue)),
      );
      expect(store.pendingStreamConflict?.isRemoteBusy, isTrue);
      expect(store.pendingStreamConflict?.secondaryDisplay, isTrue);
      expect(store.pendingStreamConflict?.placement, 'left');

      // 3. LOCAL_STREAM_ACTIVE sets pendingStreamConflict
      transport.whenCall('POST', '/api/stream/start', (_) async {
        throw const EngineApiException(
          statusCode: 200,
          code: 'LOCAL_STREAM_ACTIVE',
          message: 'Local stream active',
        );
      });
      await expectLater(
        store.startStream('h-online-pinned'),
        throwsA(isA<EngineApiException>().having((e) => e.isLocalStreamActive, 'isLocalStreamActive', isTrue)),
      );
      expect(store.pendingStreamConflict?.isLocalActive, isTrue);

      // 4. Successful startStream with prompt_remember sets pendingRememberAuthHostId
      transport.whenCall('POST', '/api/stream/start', (_) async {
        return <String, dynamic>{
          'ok': true,
          'message': 'Streaming',
          'prompt_remember': true,
        };
      });
      final launch = await store.startStream('h-online-b', forceTakeover: true);
      expect(launch.ok, isTrue);
      expect(store.pendingStreamConflict, isNull);
      expect(store.pendingRememberAuthHostId, 'h-online-b');
    });

    test('NdL10n switches between zh and en cleanly', () {
      const zh = NdL10n(NdLocale.zh);
      const en = NdL10n(NdLocale.en);
      expect(zh.streamDesktop, '连接桌面');
      expect(en.streamDesktop, 'Stream Desktop');
      expect(zh.onlineCount(2, 5), '2/5 在线');
      expect(en.onlineCount(2, 5), '2/5 online');
      expect(zh.t('中文', 'English'), '中文');
      expect(en.t('中文', 'English'), 'English');
    });

    test('transport roundtrips for settings, transfers, rooms, and mounts', () async {
      final transport = MockEngineTransport();
      transport.whenCall('GET', '/api/state', (_) async => sampleEngineStateJson());
      transport.whenCall('POST', '/api/settings', (body) async {
        final next = sampleEngineStateJson();
        (next['settings'] as Map<String, dynamic>)['language'] = body?['language'] ?? 'zh';
        return <String, dynamic>{'ok': true, 'state': next};
      });
      transport.whenCall('POST', '/api/transfer/start', (_) async {
        return <String, dynamic>{
          'ok': true,
          'task_id': 'task-99',
          'tasks': <Map<String, dynamic>>[
            <String, dynamic>{
              'id': 'task-99',
              'host_id': 'h-online-b',
              'name': 'report.pdf',
              'status': 'queued',
            },
          ],
        };
      });
      transport.whenCall('GET', '/api/mounts', (_) async {
        return <String, dynamic>{
          'ok': true,
          'mounts': <Map<String, dynamic>>[
            <String, dynamic>{
              'id': 'm-1',
              'host_id': 'h-online-b',
              'name': 'Workspace',
              'remote_path': '/data',
              'local_path': '/Users/alice/mnt/data',
              'mounted': true,
            },
          ],
        };
      });

      final store = NdAppStore(transport);
      addTearDown(() async {
        store.dispose();
        await transport.dispose();
      });

      await store.initialize();
      await store.updateSettings(language: 'zh');
      expect(store.locale, NdLocale.zh);

      final taskId = await store.startTransfer(
        hostId: 'h-online-b',
        direction: 'upload',
        localPath: '/tmp/report.pdf',
        remotePath: '/home/report.pdf',
      );
      expect(taskId, 'task-99');
      expect(store.transferTasks.single.name, 'report.pdf');

      final mounts = await store.refreshMounts();
      expect(mounts.single.mounted, isTrue);
      expect(store.mountsForHost('h-online-b').length, 1);
    });

    test('handles LAN discovery, SSE lan_pair_request, 6-digit pair poll approval, and respond', () async {
      final transport = MockEngineTransport();
      transport.whenCall('GET', '/api/state', (_) async => sampleEngineStateJson());
      transport.whenCall('GET', '/api/lan/peers', (_) async {
        return <String, dynamic>{
          'ok': true,
          'peers': <Map<String, dynamic>>[
            <String, dynamic>{
              'device_id': 'lan-dev-1',
              'device_name': 'Studio-Win',
              'os': 'windows',
              'lan_ip': '192.168.1.42',
              'peer_fs_port': 48025,
              'sunshine_port': 47989,
              'version': '4.0.0',
              'last_seen_epoch': 1700000000,
            },
          ],
          'pending_incoming': const <Map<String, dynamic>>[],
        };
      });
      transport.whenCall('POST', '/api/lan/pair/request', (body) async {
        expect(body?['lan_ip'], '192.168.1.42');
        return <String, dynamic>{
          'ok': true,
          'request_id': 'abcdef0123456789',
          'code': '482910',
          'host_name': 'Studio-Win',
          'host_os': 'windows',
          'lan_ip': '192.168.1.42',
          'peer_fs_port': 48025,
          'expires_in_sec': 90,
        };
      });
      transport.whenCall('POST', '/api/lan/pair/poll', (_) async {
        final next = sampleEngineStateJson();
        (next['hosts'] as List<dynamic>).add(<String, dynamic>{
          'id': 'h-lan-win',
          'alias': 'Studio-Win',
          'hostname': '192.168.1.42',
          'lan_ip': '192.168.1.42',
          'source': 'lan',
          'device_id': 'lan-dev-1',
          'platform': 'windows',
        });
        return <String, dynamic>{
          'ok': true,
          'status': 'approved',
          'host_id': 'h-lan-win',
          'host_name': 'Studio-Win',
          'host_os': 'windows',
          'host': <String, dynamic>{
            'id': 'h-lan-win',
            'alias': 'Studio-Win',
            'hostname': '192.168.1.42',
            'lan_ip': '192.168.1.42',
            'source': 'lan',
            'device_id': 'lan-dev-1',
            'platform': 'windows',
          },
          'state': next,
        };
      });
      transport.whenCall('POST', '/api/lan/pair/respond', (body) async {
        expect(body?['request_id'], 'req-sse-99');
        expect(body?['approve'], isTrue);
        return <String, dynamic>{
          'ok': true,
          'request_id': 'req-sse-99',
          'approved': true,
          'sunshine_paired': true,
        };
      });

      final store = NdAppStore(transport);
      addTearDown(() async {
        store.dispose();
        await transport.dispose();
      });

      await store.initialize();
      await store.refreshLanPeers();
      expect(store.lanPeers.single.displayName, 'Studio-Win');
      expect(store.lanPeers.single.osLabel, 'Windows');

      // Real-time SSE lan_pair_request adds to pendingLanPairRequests immediately
      transport.eventController.add(
        const EngineEvent(
          type: 'lan_pair_request',
          data: <String, dynamic>{
            'type': 'lan_pair_request',
            'request': <String, dynamic>{
              'request_id': 'req-sse-99',
              'code': '135790',
              'requester_device_id': 'req-dev-9',
              'requester_name': 'Lab-Linux',
              'requester_os': 'linux',
              'requester_ip': '10.211.55.3',
              'expires_in_sec': 90,
            },
          },
        ),
      );
      await Future<void>.delayed(Duration.zero);
      expect(store.pendingLanPairRequests.length, 1);
      expect(store.pendingLanPairRequests.single.formattedCode, '1 3 5   7 9 0');

      await store.respondLanPair(requestId: 'req-sse-99', approve: true);
      expect(store.pendingLanPairRequests, isEmpty);

      final challenge = await store.requestLanPair(lanIp: '192.168.1.42');
      expect(challenge.formattedCode, '4 8 2   9 1 0');

      final poll = await store.pollLanPair(
        lanIp: '192.168.1.42',
        requestId: challenge.requestId,
      );
      expect(poll.isApproved, isTrue);
      expect(store.selectedHostId, 'h-lan-win');
      expect(store.selectedHost?.isLan, isTrue);
      expect(store.capabilitiesFor(store.selectedHost!).supportsPty, isTrue);
    });

    test('handles Zero-SSH PTY list, open, input, poll, resize, and close', () async {
      final transport = MockEngineTransport();
      transport.whenCall('GET', '/api/state', (_) async => sampleEngineStateJson());
      transport.whenCall('POST', '/api/pty/list', (_) async {
        return <String, dynamic>{
          'ok': true,
          'sessions': <Map<String, dynamic>>[
            <String, dynamic>{
              'session_id': 'pty-1',
              'title': 'zsh',
              'cols': 100,
              'rows': 30,
              'alive': true,
              'exit_code': null,
              'cursor': 12,
              'created_at': 1700000000,
            },
          ],
        };
      });
      transport.whenCall('POST', '/api/pty/open', (_) async {
        return <String, dynamic>{
          'ok': true,
          'session_id': 'pty-1',
          'title': 'zsh',
          'cols': 100,
          'rows': 30,
          'alive': true,
          'base_offset': 0,
          'cursor': 12,
          'data_b64': base64Encode(utf8.encode('hello world\n')),
        };
      });
      transport.whenCall('POST', '/api/pty/input', (body) async {
        expect(utf8.decode(base64Decode(body!['data_b64'] as String)), 'ls\r');
        return <String, dynamic>{'ok': true, 'written': 3};
      });
      transport.whenCall('POST', '/api/pty/poll', (_) async {
        return <String, dynamic>{
          'ok': true,
          'session_id': 'pty-1',
          'cursor': 20,
          'data_b64': base64Encode(utf8.encode('Cargo.toml\n')),
          'alive': true,
          'exit_code': null,
        };
      });
      transport.whenCall('POST', '/api/pty/resize', (_) async {
        return <String, dynamic>{'ok': true, 'session_id': 'pty-1', 'cols': 120, 'rows': 36};
      });
      transport.whenCall('POST', '/api/pty/close', (_) async {
        return <String, dynamic>{'ok': true, 'closed': true};
      });

      final store = NdAppStore(transport);
      addTearDown(() async {
        store.dispose();
        await transport.dispose();
      });
      await store.initialize();

      final sessions = await store.listPtySessions('self');
      expect(sessions.single.sessionId, 'pty-1');

      final opened = await store.openPtySession(hostId: 'self', cols: 100, rows: 30);
      expect(opened.decodeUtf8(), 'hello world\n');

      final written = await store.sendPtyText(hostId: 'self', sessionId: 'pty-1', text: 'ls\r');
      expect(written, 3);

      final polled = await store.pollPtySession(hostId: 'self', sessionId: 'pty-1', cursor: opened.cursor);
      expect(polled.decodeUtf8(), 'Cargo.toml\n');

      await store.resizePtySession(hostId: 'self', sessionId: 'pty-1', cols: 120, rows: 36);
      final closed = await store.closePtySession(hostId: 'self', sessionId: 'pty-1');
      expect(closed, isTrue);
    });
  });

  group('HttpEngineTransport loopback HTTP & SSE', () {
    test('sends X-NodeDeck-UI-Token, parses EngineApiException, and receives SSE events', () async {
      const token = 'secret-test-token-42';
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() async => server.close(force: true));

      final serverSub = server.listen((HttpRequest req) async {
        if (req.uri.path == '/api/events') {
          expect(req.uri.queryParameters['token'], token);
          req.response.statusCode = 200;
          req.response.headers.set(HttpHeaders.contentTypeHeader, 'text/event-stream; charset=utf-8');
          req.response.bufferOutput = false;
          req.response.write('id: 1\n');
          req.response.write('event: state\n');
          req.response.write('data: {"hosts":[],"host_platform":"macos"}\n\n');
          await req.response.flush();
          await Future<void>.delayed(const Duration(milliseconds: 200));
          await req.response.close();
          return;
        }

        final hdrToken = req.headers.value('X-NodeDeck-UI-Token');
        if (hdrToken != token) {
          req.response.statusCode = 401;
          req.response.write(jsonEncode(<String, dynamic>{'ok': false, 'error': 'Unauthorized'}));
          await req.response.close();
          return;
        }

        if (req.uri.path == '/api/state') {
          req.response.statusCode = 200;
          req.response.headers.contentType = ContentType.json;
          req.response.write(jsonEncode(sampleEngineStateJson()));
          await req.response.close();
          return;
        }

        if (req.uri.path == '/api/stream/start') {
          req.response.statusCode = 200;
          req.response.headers.contentType = ContentType.json;
          req.response.write(jsonEncode(<String, dynamic>{
            'ok': false,
            'code': 'HOST_AUTH_REQUIRED',
            'error': 'Password required',
          }));
          await req.response.close();
          return;
        }

        req.response.statusCode = 404;
        await req.response.close();
      });
      addTearDown(serverSub.cancel);

      final transport = HttpEngineTransport(
        baseUrl: 'http://127.0.0.1:${server.port}',
        uiToken: token,
      );
      addTearDown(transport.dispose);

      // Authenticated GET /api/state succeeds
      final stateRes = await transport.call('GET', '/api/state');
      expect(EngineState.fromJson(stateRes).hosts.length, 5);

      // Structured ok:false error throws typed EngineApiException with code
      await expectLater(
        transport.call('POST', '/api/stream/start', <String, dynamic>{'host_id': 'h-online-b'}),
        throwsA(isA<EngineApiException>().having((e) => e.isHostAuthRequired, 'isHostAuthRequired', isTrue)),
      );

      // SSE stream receives live 'state' event
      final sseEvent = await transport.events().firstWhere((e) => e.type == 'state').timeout(
            const Duration(seconds: 5),
          );
      expect(sseEvent.id, '1');
      expect(sseEvent.data['host_platform'], 'macos');
    });
  });

  group('Stream Stall, Lock Screen, Diagnostics, LAN Deep-Link & Jank Monitor', () {
    test('parses and builds nodedeck://lan-pair deep links accurately', () {
      final link = buildLanPairDeepLink(
        ip: '192.168.1.42',
        port: 48025,
        name: 'Studio Mac',
      );
      expect(link, startsWith('nodedeck://lan-pair?'));

      final parsed = parseLanPairDeepLink(link);
      expect(parsed, isNotNull);
      expect(parsed!.ip, '192.168.1.42');
      expect(parsed.port, 48025);
      expect(parsed.name, 'Studio Mac');

      // Default port fallback when omitted
      final minimal = parseLanPairDeepLink('nodedeck://lan-pair?ip=10.211.55.3');
      expect(minimal, isNotNull);
      expect(minimal!.ip, '10.211.55.3');
      expect(minimal.port, 48025);
      expect(minimal.name, '');

      // Invalid schemes / missing ip return null
      expect(parseLanPairDeepLink('https://example.com/?ip=1.2.3.4'), isNull);
      expect(parseLanPairDeepLink('nodedeck://collab?code=ABC123'), isNull);
      expect(parseLanPairDeepLink('nodedeck://lan-pair?port=48025'), isNull);
      expect(parseLanPairDeepLink('192.168.1.10'), isNull);
    });

    test('handles stream_stall, stream_recovered, dismissStreamStall, reconnectStream, lockScreen, autoLockOnDisconnect & exportDiagnostics', () async {
      final transport = MockEngineTransport();
      transport.whenCall('GET', '/api/state', (_) async => sampleEngineStateJson());
      transport.whenCall('POST', '/api/settings', (body) async {
        final next = sampleEngineStateJson();
        (next['settings'] as Map<String, dynamic>)['auto_lock_on_disconnect'] =
            body?['auto_lock_on_disconnect'] == true;
        return <String, dynamic>{'ok': true, 'state': next};
      });
      transport.whenCall('POST', '/api/local-host/lock-screen', (_) async {
        return const <String, dynamic>{'ok': true, 'message': 'Local screen locked'};
      });
      transport.whenCall('POST', '/api/hosts/lock-screen', (body) async {
        expect(body?['host_id'], 'h-online-b');
        return const <String, dynamic>{'ok': true, 'message': 'Remote screen locked'};
      });
      transport.whenCall('POST', '/api/stream/reconnect', (body) async {
        expect(body?['host_id'], 'h-online-b');
        return const <String, dynamic>{'ok': true, 'message': 'Reconnecting'};
      });
      transport.whenCall('POST', '/api/diagnostics/export', (_) async {
        return const <String, dynamic>{
          'ok': true,
          'path': '/tmp/nodedeck-diag-2026.json',
          'bytes': 4096,
        };
      });

      final store = NdAppStore(transport);
      addTearDown(() async {
        store.dispose();
        await transport.dispose();
      });

      await store.initialize();
      expect(store.engineState.settings.autoLockOnDisconnect, isFalse);

      // 1. autoLockOnDisconnect update
      await store.updateSettings(autoLockOnDisconnect: true);
      expect(store.engineState.settings.autoLockOnDisconnect, isTrue);

      // 2. Local & remote lock screen
      expect(await store.lockLocalScreen(), 'Local screen locked');
      expect(await store.lockRemoteScreen('h-online-b'), 'Remote screen locked');

      // 3. Diagnostics export
      final diag = await store.exportDiagnostics();
      expect(diag.path, '/tmp/nodedeck-diag-2026.json');
      expect(diag.bytes, 4096);

      // 4. SSE stream_stall -> activeStreamStall -> stream_recovered clears it
      expect(store.activeStreamStall, isNull);
      transport.eventController.add(
        const EngineEvent(
          type: 'stream_stall',
          data: <String, dynamic>{
            'host_id': 'h-online-b',
            'host_alias': 'Bravo-GPU',
            'reason': 'no_frames',
            'stall_ms': 4200,
          },
        ),
      );
      await Future<void>.delayed(Duration.zero);
      expect(store.activeStreamStall, isNotNull);
      expect(store.activeStreamStall!.hostId, 'h-online-b');
      expect(store.activeStreamStall!.hostAlias, 'Bravo-GPU');
      expect(store.activeStreamStall!.stallMs, 4200);

      transport.eventController.add(
        const EngineEvent(type: 'stream_recovered', data: <String, dynamic>{'host_id': 'h-online-b'}),
      );
      await Future<void>.delayed(Duration.zero);
      expect(store.activeStreamStall, isNull);

      // 5. Re-trigger stall -> dismissStreamStall clears it
      transport.eventController.add(
        const EngineEvent(
          type: 'stream_stall',
          data: <String, dynamic>{'host_id': 'h-online-b', 'host_alias': 'Bravo-GPU'},
        ),
      );
      await Future<void>.delayed(Duration.zero);
      expect(store.activeStreamStall, isNotNull);
      store.dismissStreamStall();
      expect(store.activeStreamStall, isNull);

      // 6. Re-trigger stall -> reconnectStream sends host_id and clears stall
      transport.eventController.add(
        const EngineEvent(
          type: 'stream_stall',
          data: <String, dynamic>{'host_id': 'h-online-b', 'host_alias': 'Bravo-GPU'},
        ),
      );
      await Future<void>.delayed(Duration.zero);
      final reconnect = await store.reconnectStream();
      expect(reconnect.ok, isTrue);
      expect(store.activeStreamStall, isNull);
    });

    test('NdUiJankMonitor tracks total frames, slow frames (>32ms), P95, and FPS accurately', () {
      final monitor = NdUiJankMonitor(notifyThrottle: Duration.zero);
      addTearDown(monitor.dispose);

      // 19 fast frames (8ms total) + 1 slow frame (48ms total)
      for (var i = 0; i < 19; i++) {
        monitor.recordSample(buildMs: 3.0, rasterMs: 5.0, frameIntervalMs: 16.67);
      }
      monitor.recordSample(buildMs: 20.0, rasterMs: 28.0, frameIntervalMs: 50.0);

      final snap = monitor.snapshot;
      expect(snap.totalFrames, 20);
      expect(snap.slowFrames, 1);
      expect(snap.p95Ms, closeTo(8.0, 0.01));
      expect(snap.estimatedFps, greaterThan(45.0));
      expect(snap.isHealthy, isTrue);

      // Add another slow frame -> P95 now reflects 48ms
      monitor.recordSample(buildMs: 25.0, rasterMs: 25.0, frameIntervalMs: 50.0);
      expect(monitor.snapshot.slowFrames, 2);
      expect(monitor.snapshot.p95Ms, greaterThanOrEqualTo(48.0));

      monitor.reset();
      expect(monitor.snapshot.totalFrames, 0);
      expect(monitor.snapshot.slowFrames, 0);
    });

    test('Engine <-> Flutter contract alignment: camelCase MountRule, SSE transfer_progress, stream_stall, switch-display, LAN & mic', () async {
      final transport = MockEngineTransport();
      final store = NdAppStore(transport);
      addTearDown(() async {
        store.dispose();
        await transport.dispose();
      });
      await store.initialize();

      // 1. MountRule.fromJson parses Rust engine camelCase MountStatusItem and matches by hostId OR hostAlias
      final camelMount = MountRule.fromJson(const <String, dynamic>{
        'id': 'mnt-1',
        'hostId': 'h-online-b',
        'hostAlias': 'Bravo-GPU',
        'label': 'Workspace',
        'remotePath': '/home/dev/work',
        'localPath': '~/Mounts/work',
        'autoMount': true,
        'mounted': true,
      });
      expect(camelMount.hostId, 'h-online-b');
      expect(camelMount.hostAlias, 'Bravo-GPU');
      expect(camelMount.name, 'Workspace');
      expect(camelMount.remotePath, '/home/dev/work');
      expect(camelMount.localPath, '~/Mounts/work');
      expect(camelMount.autoMount, isTrue);
      expect(camelMount.mounted, isTrue);

      // 2. StreamStallAlert.fromJson parses Rust engine's host_name + stall_sec + ts
      final stall = StreamStallAlert.fromJson(const <String, dynamic>{
        'type': 'stream_stall',
        'host_id': 'h-online-b',
        'host_name': 'Bravo-GPU',
        'reason': 'decoder_timeout',
        'stall_sec': 5,
        'ts': 1735000000000,
      });
      expect(stall.hostAlias, 'Bravo-GPU');
      expect(stall.stallMs, 5000);
      expect(stall.detectedAtEpoch, 1735000000000);
      expect(stall.message, 'decoder_timeout');

      // 3. DisplayPrivacyStatus.fromJson parses switch-display's active/mode/width/height/fps
      final dp = DisplayPrivacyStatus.fromJson(const <String, dynamic>{
        'ok': true,
        'mode': 'virtual_isolated',
        'active': true,
        'width': 2560,
        'height': 1440,
        'fps': 120,
      });
      expect(dp.virtualDisplayActive, isTrue);
      expect(dp.virtualDisplayMode, 'virtual_isolated');
      expect(dp.virtualDisplayWidth, 2560);
      expect(dp.virtualDisplayHeight, 1440);
      expect(dp.virtualDisplayFps, 120);

      // 4. LanPeersPayload.fromJson reads peer_fs_port; VsCodeWorkspace handles null host_alias & last_opened_at
      final lan = LanPeersPayload.fromJson(const <String, dynamic>{
        'local_ip': '192.168.1.10',
        'local_name': 'Mac',
        'peer_fs_port': 48123,
        'peers': <dynamic>[],
      });
      expect(lan.localPeerFsPort, 48123);

      final ws = VsCodeWorkspace.fromJson(const <String, dynamic>{
        'host_alias': null,
        'authority_host': 'dev-box',
        'remote_path': '/srv/app',
        'last_opened_at': 1735000123,
      });
      expect(ws.hostAlias, 'dev-box');
      expect(ws.lastOpenedEpoch, 1735000123);

      // 5. RemoteMicStatus.fromJson reads sink_name, level, packets_tx
      final mic = RemoteMicStatus.fromJson(const <String, dynamic>{
        'ok': true,
        'active': true,
        'host_id': 'h-online-b',
        'sink_name': 'VB-Audio Cable',
        'level': 0.42,
        'packets_tx': 128,
      });
      expect(mic.deviceName, 'VB-Audio Cable');
      expect(mic.level, closeTo(0.42, 0.001));
      expect(mic.packetsTx, 128);

      // 6. SSE transfer_progress event upserts live task progress without needing a full refresh
      transport.eventController.add(
        const EngineEvent(
          type: 'transfer_progress',
          data: <String, dynamic>{
            'type': 'transfer_progress',
            'data': <String, dynamic>{
              'id': 'tx-live-1',
              'host_id': 'h-online-b',
              'direction': 'upload',
              'file_name': 'model.bin',
              'status': 'running',
              'bytes_transferred': 512,
              'total_bytes': 1024,
            },
          },
        ),
      );
      await Future<void>.delayed(Duration.zero);
      expect(store.transferTasks.any((t) => t.id == 'tx-live-1' && t.bytesTransferred == 512), isTrue);
    });

    test('activateFullHost formats structured Map detail cleanly without raw JSON toast leaks', () async {
      final transport = MockEngineTransport();
      transport.whenCall('GET', '/api/state', (_) async => sampleEngineStateJson());
      transport.whenCall('POST', '/api/local_host/activate_full', (body) async {
        final incSsh = body?['include_openssh'] == true;
        return <String, dynamic>{
          'ok': true,
          'detail': <String, dynamic>{
            'host_error': null,
            'local_host': <String, dynamic>{
              'running': true,
              'ssh_running': !incSsh ? true : false,
              'encoder': 'amdvce',
            },
            'script': <String, dynamic>{
              'ok': true,
              'ssh_running': !incSsh ? true : false,
              'steps': <String>['Configured Windows Firewall rules'],
              'errors': incSsh ? <String>['OpenSSH MSI download timed out'] : <String>[],
            },
            'summary': incSsh ? '' : '本机被控服务已就绪，防火墙与网络放行已静默同步',
          },
          'state': sampleEngineStateJson(),
        };
      });

      final store = NdAppStore(transport);
      addTearDown(() async {
        store.dispose();
        await transport.dispose();
      });
      await store.initialize();

      final msg = await store.activateFullHost(includeOpenssh: false);
      expect(msg, isNot(contains('{host_error')));
      expect(msg, contains('本机被控服务已就绪'));

      await expectLater(
        () => store.activateFullHost(includeOpenssh: true),
        throwsA(
          isA<EngineApiException>()
              .having((e) => e.code, 'code', 'OPENSSH_NOT_READY')
              .having((e) => e.message, 'message', contains('OpenSSH')),
        ),
      );
    });

    test('HostCapabilities classifies darwin as macOS, avoids empty self->windows, and gates mobile SSH', () {
      const darwinHost = HostConfig(
        id: 'h-mac',
        alias: 'MacStudio',
        hostname: '10.99.0.5',
        platform: 'darwin',
        source: 'account',
      );
      final macCaps = HostCapabilities.resolve(
        host: darwinHost,
        localVirtualIp: '10.99.0.10',
        localHostPlatform: 'macos',
      );
      expect(macCaps.platform, 'macos');
      expect(macCaps.supportsSsh, isTrue);

      final macFromMobile = HostCapabilities.resolve(
        host: darwinHost,
        localVirtualIp: '10.99.0.6',
        localHostPlatform: 'ios',
        isMobileClient: true,
      );
      expect(macFromMobile.platform, 'macos');
      expect(macFromMobile.supportsSsh, isFalse);

      const unknownSelf = HostConfig(
        id: 'h-self',
        alias: 'ThisDevice',
        hostname: '10.99.0.99',
        virtualIp: '10.99.0.99',
        platform: '',
      );
      final selfCaps = HostCapabilities.resolve(
        host: unknownSelf,
        localVirtualIp: '10.99.0.99',
        localHostPlatform: '',
      );
      expect(selfCaps.isSelf, isTrue);
      expect(selfCaps.platform, 'unknown');

      final emptyPerms = LocalHostPermissions.fromJson(const <String, dynamic>{});
      expect(emptyPerms.screenRecording, isFalse);
      expect(emptyPerms.accessibility, isFalse);
      expect(emptyPerms.allGranted, isFalse);
    });
  });
}
