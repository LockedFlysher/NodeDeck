import 'dart:async';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nodedeck_client/nodedeck_client.dart';
import 'package:nodedeck_flutter/core/engine_launcher.dart';
import 'package:nodedeck_flutter/features/file_transfer/file_transfer_view.dart';
import 'package:nodedeck_flutter/features/mobile_controls/key_layout_editor_view.dart';
import 'package:nodedeck_flutter/features/mobile_controls/virtual_key_models.dart';
import 'package:nodedeck_flutter/main.dart';
import 'package:nodedeck_flutter/shell/mobile_shell.dart';
import 'package:nodedeck_ui/nodedeck_ui.dart';

class _MobileTestTransport implements EngineTransport {
  _MobileTestTransport({this.language = 'zh'});

  final String language;
  final StreamController<EngineEvent> _events =
      StreamController<EngineEvent>.broadcast();

  Map<String, dynamic> _buildState() => <String, dynamic>{
        'host_platform': 'ios',
        'settings': <String, dynamic>{
          'language': language,
          'mesh_routing_mode': 'latency',
          'theme': 'dark',
          'accepted_terms_version': NdAppStore.currentTermsVersion,
        },
        'account': <String, dynamic>{
          'logged_in': true,
          'username': 'alex',
          'display_name': 'Alex',
          'device_name': 'iPhone-16-Pro',
          'virtual_ip': '10.144.0.15',
          'virtual_cidr': '10.144.0.15/24',
          'routing_mode': 'latency',
          'daemon_running': true,
          'peers': const <Map<String, dynamic>>[],
        },
        'local_host': <String, dynamic>{
          'available': false,
          'running': false,
          'encoder': 'auto',
          'port': 47989,
          'full_ready': false,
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
          <String, dynamic>{
            'id': 'h-win-off',
            'alias': 'win-gaming',
            'hostname': '10.144.0.30',
            'virtual_ip': '10.144.0.30',
            'http_port': 47989,
            'source': 'account',
            'device_id': 'dev-win-30',
            'platform': 'windows',
            'pinned': false,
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
            'is_p2p': true,
            'route_badge': 'P2P',
            'latency_ms': 9.4,
            'metrics': <String, dynamic>{
              'os_name': 'Ubuntu 24.04',
              'cpu_cores': 16,
              'cpu_pct': 20.0,
              'mem_used_mb': 8192,
              'mem_total_mb': 65536,
              'disk_used_gb': 200,
              'disk_total_gb': 1000,
              'disk_pct': 20.0,
            },
          },
          'h-win-off': <String, dynamic>{
            'host_id': 'h-win-off',
            'online': false,
            'ssh_reachable': false,
            'mesh_reachable': false,
            'sunshine_reachable': false,
            'sunshine_paired': true,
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
    switch (path) {
      case '/api/state':
        return _buildState();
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
          'privacy_active': false,
          'virtual_display_active': false,
          'virtual_display_supported': false,
          'displays': <Map<String, dynamic>>[],
        };
      case '/api/local-host/permissions':
        return const <String, dynamic>{
          'ok': true,
          'platform': 'ios',
          'screen_recording': true,
          'accessibility': true,
          'all_granted': true,
        };
      case '/api/local-host/access-password':
        return const <String, dynamic>{
          'ok': true,
          'password': 'demo',
          'require_same_account_password': false,
          'authorized_count': 0,
        };
      case '/api/mounts':
        return const <String, dynamic>{'ok': true, 'mounts': <Map<String, dynamic>>[]};
      case '/api/fs/list':
      case '/api/sftp/list':
        final reqPath = (body?['path'] ?? '/home/ubuntu/projects').toString();
        final resolvedPath = reqPath == '~' ? '/home/ubuntu/projects' : reqPath;
        return <String, dynamic>{
          'ok': true,
          'cwd': resolvedPath,
          'home': '/home/ubuntu',
          'transport': path == '/api/sftp/list' ? 'peer_agent' : 'local',
          'entries': List<Map<String, dynamic>>.generate(
            40,
            (i) => <String, dynamic>{
              'name': 'dataset_${i.toString().padLeft(2, '0')}.bin',
              'path': '$resolvedPath/dataset_${i.toString().padLeft(2, '0')}.bin',
              'is_dir': false,
              'size': 1024 * (i + 1),
              'modified': 1734900000 + i * 60,
            },
          ),
        };
      case '/api/transfers':
        return const <String, dynamic>{'ok': true, 'tasks': <Map<String, dynamic>>[]};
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
    'Compact 390x844 viewport renders MobileShell 3-tab bottom bar, switches tabs, opens Host Detail & pops back with 0 overflow',
    (WidgetTester tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final transport = _MobileTestTransport(language: 'zh');
      addTearDown(transport.dispose);

      await tester.pumpWidget(NodeDeckApp(transport: transport));
      await tester.pumpAndSettle();

      // Verify MobileShell and crisp 3-tab bottom bar render.
      expect(find.byType(MobileShell), findsOneWidget);
      expect(find.byKey(const ValueKey<String>('mobile_bottom_nav')), findsOneWidget);
      expect(find.byKey(const ValueKey<String>('mobile_tab_devices')), findsOneWidget);
      expect(find.byKey(const ValueKey<String>('mobile_tab_coop')), findsOneWidget);
      expect(find.byKey(const ValueKey<String>('mobile_tab_settings')), findsOneWidget);

      expect(find.text('设备'), findsOneWidget);
      expect(find.text('协作'), findsOneWidget);
      expect(find.text('设置'), findsOneWidget);

      // Host list displays online & offline hosts.
      expect(find.text('gpu-lab-01'), findsOneWidget);
      expect(find.text('win-gaming'), findsOneWidget);

      // Tap a host -> enters Host Detail with pinned Back bar.
      await tester.tap(find.byKey(const ValueKey<String>('mobile_host_h-gpu')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey<String>('mobile_host_detail_bar')), findsOneWidget);
      expect(find.byKey(const ValueKey<String>('mobile_host_detail_back')), findsOneWidget);

      // Open Desktop & Network tab -> verify Touch & Game Key Layout entry opens editor & saves.
      await tester.tap(find.text('远程与网络'));
      await tester.pumpAndSettle();
      final keyLayoutBtn = find.text('触控与游戏键位布局');
      expect(keyLayoutBtn, findsOneWidget);
      await tester.ensureVisible(keyLayoutBtn);
      await tester.pumpAndSettle();
      await tester.tap(keyLayoutBtn);
      await tester.pumpAndSettle();
      expect(find.byType(KeyLayoutEditorView), findsOneWidget);
      await tester.tap(find.text('完成保存'));
      await tester.pumpAndSettle();
      expect(find.byType(KeyLayoutEditorView), findsNothing);
      // Let top-right saved toast auto-dismiss before tapping top controls.
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();

      // Pop back to mobile host list.
      await tester.tap(find.byKey(const ValueKey<String>('mobile_host_detail_back')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey<String>('mobile_host_detail_bar')), findsNothing);
      expect(find.byKey(const ValueKey<String>('mobile_host_h-gpu')), findsOneWidget);

      // Switch to Co-op tab and toggle between 游戏联机 & 远程协助.
      await tester.tap(find.byKey(const ValueKey<String>('mobile_tab_coop')));
      await tester.pumpAndSettle();
      expect(find.text('游戏联机'), findsWidgets);
      expect(find.text('远程协作'), findsOneWidget);

      await tester.tap(find.text('远程协作'));
      await tester.pumpAndSettle();
      expect(find.text('远程协助'), findsOneWidget);

      // Switch to Settings tab (mobile hides desktop-only 本机被控端 tab).
      await tester.tap(find.byKey(const ValueKey<String>('mobile_tab_settings')));
      await tester.pumpAndSettle();
      expect(find.text('本机被控端'), findsNothing);
      expect(find.text('账号与组网'), findsOneWidget);
      expect(find.text('通用与更新'), findsOneWidget);

      // Switch back to Devices tab.
      await tester.tap(find.byKey(const ValueKey<String>('mobile_tab_devices')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey<String>('mobile_host_h-gpu')), findsOneWidget);

      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'FileTransferOverlay keeps breadcrumb and Up/Back directory bar pinned while scrolling long file list',
    (WidgetTester tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final transport = _MobileTestTransport(language: 'zh');
      final store = NdAppStore(transport);
      final toasts = NdToastController();
      addTearDown(() async {
        store.dispose();
        toasts.dispose();
        await transport.dispose();
      });
      await store.initialize();

      final host = store.engineState.hosts.first;
      await tester.pumpWidget(
        MaterialApp(
          theme: NdTheme.dark(),
          home: Scaffold(
            body: FileTransferOverlay(
              store: store,
              toasts: toasts,
              host: host,
              onClose: () {},
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final navFinder = find.byKey(const ValueKey<String>('ft_nav_remote'));
      final bcFinder = find.byKey(const ValueKey<String>('ft_breadcrumb_remote'));
      expect(navFinder, findsOneWidget);
      expect(bcFinder, findsOneWidget);

      final navBefore = tester.getTopLeft(navFinder);
      final bcBefore = tester.getTopLeft(bcFinder);

      // Scroll down the remote file list significantly.
      await tester.drag(find.byType(ListView).first, const Offset(0, -500));
      await tester.pumpAndSettle();

      // Both nav bar and breadcrumb bar must remain pinned at identical Y coordinates!
      expect(tester.getTopLeft(navFinder), equals(navBefore));
      expect(tester.getTopLeft(bcFinder), equals(bcBefore));

      // Switch to local pane and verify its nav + breadcrumb bar also stay pinned on scroll.
      await tester.tap(find.text('本地文件'));
      await tester.pumpAndSettle();

      final localNavFinder = find.byKey(const ValueKey<String>('ft_nav_local'));
      final localBcFinder = find.byKey(const ValueKey<String>('ft_breadcrumb_local'));
      expect(localNavFinder, findsOneWidget);
      expect(localBcFinder, findsOneWidget);

      final localNavBefore = tester.getTopLeft(localNavFinder);
      final localBcBefore = tester.getTopLeft(localBcFinder);

      await tester.drag(find.byType(ListView).first, const Offset(0, -500));
      await tester.pumpAndSettle();

      expect(tester.getTopLeft(localNavFinder), equals(localNavBefore));
      expect(tester.getTopLeft(localBcFinder), equals(localBcBefore));
      expect(tester.takeException(), isNull);
    },
  );

  test('VirtualKeyLayout JSON serialization roundtrip and all 3 built-in presets', () {
    final wasd = VirtualKeyPresets.wasd();
    final moba = VirtualKeyPresets.moba();
    final office = VirtualKeyPresets.office();

    // Verify WASD preset contains W/A/S/D, Shift, Space, Ctrl, E, R, Esc, Tab, LMB, RMB.
    final wasdLabels = wasd.keys.map((k) => k.label).toSet();
    expect(
      wasdLabels,
      containsAll(<String>[
        'W', 'A', 'S', 'D', 'Shift', 'Space', 'Ctrl', 'E', 'R', 'Esc', 'Tab', 'LMB', 'RMB',
      ]),
    );

    // Verify MOBA preset contains Q/W/E/R, D/F, B, Space, LMB, RMB.
    final mobaLabels = moba.keys.map((k) => k.label).toSet();
    expect(
      mobaLabels,
      containsAll(<String>['Q', 'W', 'E', 'R', 'D', 'F', 'B', 'Space', 'LMB', 'RMB']),
    );

    // Verify Office preset contains Esc, Tab, Ctrl+C, Ctrl+V, Ctrl+Z, Win/Cmd, LMB, RMB, Scroll.
    final officeLabels = office.keys.map((k) => k.label).toSet();
    expect(
      officeLabels,
      containsAll(<String>[
        'Esc', 'Tab', 'Ctrl+C', 'Ctrl+V', 'Ctrl+Z', 'Win/Cmd', 'LMB', 'RMB', 'Scroll',
      ]),
    );

    // JSON roundtrip check across all 3 presets.
    for (final preset in <VirtualKeyLayout>[wasd, moba, office]) {
      final encoded = preset.toJsonString();
      final decoded = VirtualKeyLayout.fromJsonString(encoded);
      expect(decoded.id, preset.id);
      expect(decoded.name, preset.name);
      expect(decoded.opacity, closeTo(preset.opacity, 1e-6));
      expect(decoded.inputMode, preset.inputMode);
      expect(decoded.keys.length, preset.keys.length);
      for (var i = 0; i < preset.keys.length; i++) {
        expect(decoded.keys[i], equals(preset.keys[i]));
      }
    }
  });

  testWidgets(
    'KeyLayoutEditorView renders WASD preset, switches preset, adds, drags, deletes, and saves cleanly',
    (WidgetTester tester) async {
      tester.view.physicalSize = const Size(960, 640);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      VirtualKeyLayout? savedLayout;
      const l10n = NdL10n(NdLocale.zh);

      await tester.pumpWidget(
        MaterialApp(
          theme: NdTheme.dark(),
          home: KeyLayoutEditorView(
            initialLayout: VirtualKeyPresets.wasd(),
            l10n: l10n,
            hostAlias: 'gpu-lab-01',
            onSave: (layout) => savedLayout = layout,
            onClose: () {},
          ),
        ),
      );
      await tester.pumpAndSettle();

      // 1. Renders WASD preset keys.
      final wKeyFinder = find.byKey(const ValueKey<String>('vkey_wasd_w'));
      expect(wKeyFinder, findsOneWidget);
      expect(find.byKey(const ValueKey<String>('vkey_wasd_lmb')), findsOneWidget);

      // 2. Drag 'W' key across canvas and verify position changes.
      final beforeDrag = tester.getCenter(wKeyFinder);
      await tester.drag(wKeyFinder, const Offset(80, -40));
      await tester.pumpAndSettle();
      final afterDrag = tester.getCenter(wKeyFinder);
      expect((afterDrag - beforeDrag).distance, greaterThan(30));

      // 3. Switch preset to MOBA.
      await tester.tap(find.text('MOBA'));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey<String>('vkey_moba_q')), findsOneWidget);
      expect(find.byKey(const ValueKey<String>('vkey_wasd_w')), findsNothing);

      final mobaInitialCount = VirtualKeyPresets.moba().keys.length;

      // 4. Add a new key.
      await tester.tap(find.text('添加按键'));
      await tester.pumpAndSettle();
      expect(find.text('F1'), findsOneWidget);

      // 5. Delete the newly added (auto-selected) key.
      await tester.tap(find.text('删除'));
      await tester.pumpAndSettle();
      expect(find.text('F1'), findsNothing);

      // 6. Add one more key, then save and verify saved layout.
      await tester.tap(find.text('添加按键'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('完成保存'));
      await tester.pumpAndSettle();

      expect(savedLayout, isNotNull);
      expect(savedLayout!.id, VirtualKeyPresets.mobaId);
      expect(savedLayout!.keys.length, mobaInitialCount + 1);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'KeyLayoutEditorView adapts canvas surface cleanly to Light and Dark themes',
    (WidgetTester tester) async {
      tester.view.physicalSize = const Size(960, 640);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      const l10n = NdL10n(NdLocale.en);

      await tester.pumpWidget(
        MaterialApp(
          theme: NdTheme.light(),
          home: KeyLayoutEditorView(
            initialLayout: VirtualKeyPresets.wasd(),
            l10n: l10n,
            hostAlias: 'gpu-lab-01',
            onSave: (_) {},
            onClose: () {},
          ),
        ),
      );
      await tester.pumpAndSettle();

      final lightCanvas = tester.widget<Container>(
        find.byKey(const ValueKey<String>('virtual_key_canvas')),
      );
      final lightDecoration = lightCanvas.decoration! as BoxDecoration;
      expect(lightDecoration.color, NdPalette.light.cardBg);
      expect(tester.takeException(), isNull);

      await tester.pumpWidget(
        MaterialApp(
          theme: NdTheme.dark(),
          home: KeyLayoutEditorView(
            initialLayout: VirtualKeyPresets.wasd(),
            l10n: l10n,
            hostAlias: 'gpu-lab-01',
            onSave: (_) {},
            onClose: () {},
          ),
        ),
      );
      await tester.pumpAndSettle();

      final darkCanvas = tester.widget<Container>(
        find.byKey(const ValueKey<String>('virtual_key_canvas')),
      );
      final darkDecoration = darkCanvas.decoration! as BoxDecoration;
      expect(
        darkDecoration.color!.computeLuminance(),
        lessThan(lightDecoration.color!.computeLuminance()),
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'VirtualKeyOverlay fires key down/up callbacks on pointer press/release and mouse click callbacks',
    (WidgetTester tester) async {
      final events = <String>[];

      const layout = VirtualKeyLayout(
        id: 'test_overlay',
        name: 'Test',
        opacity: 0.8,
        keys: <VirtualKeyItem>[
          VirtualKeyItem(
            id: 'k_w',
            label: 'W',
            keyCode: 'KeyW',
            xNorm: 0.25,
            yNorm: 0.5,
          ),
          VirtualKeyItem(
            id: 'k_shift',
            label: 'Shift',
            keyCode: 'ShiftLeft',
            xNorm: 0.5,
            yNorm: 0.5,
            toggleMode: true,
          ),
          VirtualKeyItem(
            id: 'k_lmb',
            label: 'LMB',
            keyCode: 'MouseLeft',
            xNorm: 0.75,
            yNorm: 0.5,
            isMouseButton: true,
          ),
        ],
      );

      await tester.pumpWidget(
        MaterialApp(
          theme: NdTheme.dark(),
          home: Scaffold(
            body: SizedBox(
              width: 640,
              height: 360,
              child: VirtualKeyOverlay(
                layout: layout,
                onKeyDown: (code) => events.add('down:$code'),
                onKeyUp: (code) => events.add('up:$code'),
                onMouseClick: (btn) => events.add('mouse:$btn'),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Momentary keyboard key: pointer down -> onKeyDown, pointer up -> onKeyUp.
      final wCenter = tester.getCenter(find.byKey(const ValueKey<String>('overlay_vkey_k_w')));
      final g1 = await tester.startGesture(wCenter);
      await tester.pump();
      expect(events, equals(<String>['down:KeyW']));
      await g1.up();
      await tester.pump();
      expect(events, equals(<String>['down:KeyW', 'up:KeyW']));

      // Toggle-mode key: first press latches down, second press releases up.
      final shiftCenter =
          tester.getCenter(find.byKey(const ValueKey<String>('overlay_vkey_k_shift')));
      await tester.tapAt(shiftCenter);
      await tester.pump();
      expect(events.last, 'down:ShiftLeft');
      await tester.tapAt(shiftCenter);
      await tester.pump();
      expect(events.last, 'up:ShiftLeft');

      // Mouse button: fires onMouseClick.
      final lmbCenter =
          tester.getCenter(find.byKey(const ValueKey<String>('overlay_vkey_k_lmb')));
      await tester.tapAt(lmbCenter);
      await tester.pump();
      expect(events.last, 'mouse:MouseLeft');
    },
  );

  test('DesktopEngineLauncher on mobile never spawns desktop subprocess binary', () async {
    final launcher = DesktopEngineLauncher(
      overrideStateDir: '/nonexistent_mobile_state_dir_for_test',
      isMobileOverride: true,
    );
    expect(launcher.isMobilePlatform, isTrue);
    await expectLater(
      launcher.connectOrStart(timeout: const Duration(milliseconds: 500)),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          contains('mobile bridge'),
        ),
      ),
    );
  });
}
