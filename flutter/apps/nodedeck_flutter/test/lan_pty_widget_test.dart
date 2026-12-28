import 'dart:async';
import 'dart:convert';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nodedeck_client/nodedeck_client.dart';
import 'package:nodedeck_flutter/features/modals/lan_pairing_dialog.dart';
import 'package:nodedeck_flutter/core/direct_soft_keyboard.dart';
import 'package:nodedeck_flutter/features/terminal/pty_terminal_view.dart';
import 'package:nodedeck_flutter/main.dart';
import 'package:nodedeck_ui/nodedeck_ui.dart';

class _V4MockTransport implements EngineTransport {
  final StreamController<EngineEvent> eventController =
      StreamController<EngineEvent>.broadcast();

  final List<(String method, String path, Map<String, dynamic>? body)> calls =
      <(String, String, Map<String, dynamic>?)>[];

  List<Map<String, dynamic>> lanPeers = <Map<String, dynamic>>[
    <String, dynamic>{
      'device_id': 'lan-win-01',
      'device_name': 'Studio-Win',
      'os': 'windows',
      'lan_ip': '192.168.1.42',
      'peer_fs_port': 48025,
      'sunshine_port': 47989,
      'version': '4.0.0',
      'last_seen_epoch': 1700000000,
    },
  ];

  String nextPairPollStatus = 'pending';
  int pollCount = 0;
  bool lanHostAdded = false;

  String ptyInitialOutput =
      '\x1b]0;studio-mac: ~\x07\x1b[32mgreen-ok\x1b[0m\r\nready-prompt\$ ';
  final List<String> sentPtyInputs = <String>[];
  final List<String> queuedPollChunks = <String>[];
  Completer<Map<String, dynamic>>? pendingPollCompleter;
  int ptyCursor = 32;

  Map<String, dynamic> _buildState() {
    final hosts = <Map<String, dynamic>>[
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
        'pinned': true,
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
      if (lanHostAdded)
        <String, dynamic>{
          'id': 'h-lan-win',
          'alias': 'Studio-Win',
          'hostname': '192.168.1.42',
          'lan_ip': '192.168.1.42',
          'http_port': 47989,
          'source': 'lan',
          'device_id': 'lan-win-01',
          'platform': 'windows',
          'pinned': false,
        },
    ];

    final probes = <String, dynamic>{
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
        'latency_ms': 6.0,
      },
      'h-ssh': <String, dynamic>{
        'host_id': 'h-ssh',
        'online': true,
        'ssh_reachable': true,
        'mesh_reachable': false,
        'file_agent_reachable': false,
        'sunshine_reachable': false,
        'sunshine_paired': false,
        'latency_ms': 2.0,
      },
      if (lanHostAdded)
        'h-lan-win': <String, dynamic>{
          'host_id': 'h-lan-win',
          'online': true,
          'file_agent_reachable': true,
          'sunshine_reachable': true,
          'sunshine_paired': true,
          'route_badge': 'LAN',
          'latency_ms': 1.2,
        },
    };

    return <String, dynamic>{
      'host_platform': 'macos',
      'settings': <String, dynamic>{
        'language': 'en',
        'mesh_routing_mode': 'latency',
        'theme': 'light',
        'accepted_terms_version': NdAppStore.currentTermsVersion,
      },
      'account': <String, dynamic>{
        'logged_in': true,
        'username': 'alex',
        'display_name': 'Alex',
        'device_name': 'MacBook-Pro',
        'virtual_ip': '10.144.0.10',
        'daemon_running': true,
        'peers': const <Map<String, dynamic>>[],
      },
      'local_host': <String, dynamic>{
        'available': true,
        'running': true,
        'port': 47989,
      },
      'hosts': hosts,
      'probes': probes,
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
      case '/api/lan/peers':
        return <String, dynamic>{
          'ok': true,
          'peers': lanPeers,
          'pending_incoming': const <Map<String, dynamic>>[],
        };
      case '/api/lan/pair/request':
        return <String, dynamic>{
          'ok': true,
          'request_id': 'req-1234567890ab',
          'code': '482910',
          'host_name': 'Studio-Win',
          'host_os': 'windows',
          'lan_ip': (body?['lan_ip'] ?? '192.168.1.42').toString(),
          'peer_fs_port': body?['peer_fs_port'] ?? 48025,
          'expires_in_sec': 90,
        };
      case '/api/lan/pair/poll':
        pollCount++;
        if (nextPairPollStatus == 'approved') {
          lanHostAdded = true;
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
              'device_id': 'lan-win-01',
              'platform': 'windows',
            },
            'state': _buildState(),
          };
        }
        return <String, dynamic>{
          'ok': true,
          'status': nextPairPollStatus,
        };
      case '/api/lan/pair/respond':
        return <String, dynamic>{
          'ok': true,
          'request_id': (body?['request_id'] ?? '').toString(),
          'approved': body?['approve'] == true,
          'sunshine_paired': body?['approve'] == true,
        };
      case '/api/pty/list':
        return <String, dynamic>{
          'ok': true,
          'sessions': <Map<String, dynamic>>[
            <String, dynamic>{
              'session_id': 'pty-sess-1',
              'title': 'zsh',
              'cols': 100,
              'rows': 30,
              'alive': true,
              'exit_code': null,
              'cursor': ptyCursor,
              'created_at': 1700000000,
            },
          ],
        };
      case '/api/pty/open':
        return <String, dynamic>{
          'ok': true,
          'session_id': (body?['session_id'] ?? 'pty-sess-1').toString(),
          'title': 'zsh',
          'cols': body?['cols'] ?? 100,
          'rows': body?['rows'] ?? 30,
          'alive': true,
          'base_offset': 0,
          'cursor': ptyCursor,
          'data_b64': base64Encode(utf8.encode(ptyInitialOutput)),
        };
      case '/api/pty/input':
        final b64 = (body?['data_b64'] ?? '').toString();
        final decoded = utf8.decode(base64Decode(b64));
        sentPtyInputs.add(decoded);
        if (decoded.contains('uname -a')) {
          const reply = 'Darwin arm64\r\n';
          ptyCursor += reply.length;
          final c = pendingPollCompleter;
          if (c != null && !c.isCompleted) {
            pendingPollCompleter = null;
            c.complete(<String, dynamic>{
              'ok': true,
              'session_id': 'pty-sess-1',
              'cursor': ptyCursor,
              'data_b64': base64Encode(utf8.encode(reply)),
              'alive': true,
              'exit_code': null,
            });
          } else {
            queuedPollChunks.add(reply);
          }
        }
        return <String, dynamic>{'ok': true, 'written': decoded.length};
      case '/api/pty/poll':
        if (queuedPollChunks.isNotEmpty) {
          final chunk = queuedPollChunks.removeAt(0);
          return <String, dynamic>{
            'ok': true,
            'session_id': 'pty-sess-1',
            'cursor': ptyCursor,
            'data_b64': base64Encode(utf8.encode(chunk)),
            'alive': true,
            'exit_code': null,
          };
        }
        final completer = Completer<Map<String, dynamic>>();
        pendingPollCompleter = completer;
        return completer.future;
      case '/api/pty/resize':
        return <String, dynamic>{
          'ok': true,
          'session_id': (body?['session_id'] ?? '').toString(),
          'cols': body?['cols'] ?? 100,
          'rows': body?['rows'] ?? 30,
        };
      case '/api/pty/close':
        return const <String, dynamic>{'ok': true, 'closed': true};
      default:
        return <String, dynamic>{'ok': true, 'state': _buildState()};
    }
  }

  void completePendingPollAsExited() {
    final c = pendingPollCompleter;
    if (c != null && !c.isCompleted) {
      pendingPollCompleter = null;
      c.complete(<String, dynamic>{
        'ok': true,
        'session_id': 'pty-sess-1',
        'cursor': ptyCursor,
        'data_b64': '',
        'alive': false,
        'exit_code': 0,
      });
    }
  }

  @override
  Stream<EngineEvent> events() => eventController.stream;

  @override
  Future<void> dispose() async {
    completePendingPollAsExited();
    await eventController.close();
  }
}

void main() {
  group('PtyTerminalBuffer ANSI parser', () {
    test('strips OSC window titles, parses ANSI SGR colors, and handles CR/BS/CSI erase', () {
      final buf = PtyTerminalBuffer();
      buf.write('\x1b]0;alex@mac: ~/repo\x07');
      buf.write('\x1b[1;32mhello\x1b[0m world\r\n');
      buf.write('progress 10%\rprogress 100%\r\n');
      buf.write('ab\bc');
      expect(buf.plainText, 'hello world\nprogress 100%\nac');

      // Split escape sequence across write chunks
      buf.write('\x1b[38;2;20;');
      buf.write('184;166mteal\x1b[0m');
      expect(buf.plainText, contains('acteal'));

      // CSI 2J clears buffer
      buf.write('\x1b[2Jfresh');
      expect(buf.plainText, 'fresh');
    });
  });

  group('LAN Discovery & 6-Digit Pairing UI', () {
    testWidgets(
      'LanPairingDialog displays discovered peers, initiates 6-digit code challenge, and completes on poll approval',
      (WidgetTester tester) async {
        tester.view.physicalSize = const Size(1440, 900);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final transport = _V4MockTransport();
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
            theme: NdTheme.light(),
            home: Scaffold(
              body: NdToastHost(
                controller: toasts,
                child: LanPairingDialog(
                  store: store,
                  toasts: toasts,
                  pollInterval: const Duration(milliseconds: 200),
                  peerRefreshInterval: const Duration(seconds: 30),
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));

        // 1. Discovered LAN peer renders with device name, OS, and IP
        expect(find.text('Studio-Win'), findsOneWidget);
        expect(find.text('Windows'), findsOneWidget);
        expect(find.text('192.168.1.42:48025'), findsOneWidget);

        // 2. Clicking Pair triggers /api/lan/pair/request and displays prominent 6-digit code
        await tester.tap(find.text('Pair'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));

        expect(find.text('4 8 2   9 1 0'), findsOneWidget);
        expect(find.text('Waiting for host confirmation…'), findsOneWidget);

        // 3. Approve on next poll -> dialog completes and new LAN host is selected in store
        transport.nextPairPollStatus = 'approved';
        await tester.pump(const Duration(milliseconds: 250));
        await tester.pump(const Duration(milliseconds: 50));

        expect(transport.pollCount, greaterThanOrEqualTo(1));
        expect(store.selectedHostId, 'h-lan-win');
        expect(store.selectedHost?.isLan, isTrue);
      },
    );

    testWidgets(
      'DesktopShell shows global IncomingLanPairDialog on real-time SSE lan_pair_request for approve & decline',
      (WidgetTester tester) async {
        tester.view.physicalSize = const Size(1680, 960);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final transport = _V4MockTransport();
        addTearDown(transport.dispose);

        await tester.pumpWidget(NodeDeckApp(transport: transport));
        await tester.pumpAndSettle();

        // 1. Emit real-time SSE lan_pair_request -> Approve
        transport.eventController.add(
          const EngineEvent(
            type: 'lan_pair_request',
            data: <String, dynamic>{
              'type': 'lan_pair_request',
              'request': <String, dynamic>{
                'request_id': 'incoming-req-1',
                'code': '739204',
                'requester_device_id': 'dev-ubuntu-9',
                'requester_name': 'Lab-Ubuntu',
                'requester_os': 'linux',
                'requester_ip': '10.211.55.3',
                'expires_in_sec': 90,
              },
            },
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        await tester.pump(const Duration(milliseconds: 200));

        expect(find.text('Incoming LAN Pairing Request'), findsOneWidget);
        expect(find.text('Lab-Ubuntu'), findsOneWidget);
        expect(find.text('7 3 9   2 0 4'), findsOneWidget);

        await tester.tap(find.text('Approve Pairing'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 250));

        final approveCall = transport.calls.lastWhere((c) => c.$2 == '/api/lan/pair/respond');
        expect(approveCall.$3?['request_id'], 'incoming-req-1');
        expect(approveCall.$3?['approve'], isTrue);
        expect(find.text('Incoming LAN Pairing Request'), findsNothing);

        // 2. Emit second real-time SSE lan_pair_request -> Decline
        transport.eventController.add(
          const EngineEvent(
            type: 'lan_pair_request',
            data: <String, dynamic>{
              'type': 'lan_pair_request',
              'request': <String, dynamic>{
                'request_id': 'incoming-req-2',
                'code': '112233',
                'requester_device_id': 'dev-win-2',
                'requester_name': 'Guest-PC',
                'requester_os': 'windows',
                'requester_ip': '192.168.1.99',
                'expires_in_sec': 90,
              },
            },
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        await tester.pump(const Duration(milliseconds: 200));

        expect(find.text('1 1 2   2 3 3'), findsOneWidget);
        await tester.tap(find.text('Decline'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 250));

        final rejectCall = transport.calls.lastWhere((c) => c.$2 == '/api/lan/pair/respond');
        expect(rejectCall.$3?['request_id'], 'incoming-req-2');
        expect(rejectCall.$3?['approve'], isFalse);
        expect(find.text('Incoming LAN Pairing Request'), findsNothing);
      },
    );
  });

  group('Zero-SSH Persistent OS PTY Terminal UI', () {
    testWidgets(
      'Host Detail opens Built-in PTY Terminal for NodeDeck hosts (zero duplicate buttons), renders ANSI output, sends input, and falls back to native SSH for SSH-only hosts',
      (WidgetTester tester) async {
        tester.view.physicalSize = const Size(1680, 960);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final transport = _V4MockTransport();
        addTearDown(transport.dispose);

        await tester.pumpWidget(NodeDeckApp(transport: transport));
        await tester.pumpAndSettle();

        // 1. studio-mac is selected by default (pinned + online) and has strictly ONE Terminal button
        expect(find.text('Terminal'), findsOneWidget);

        // 2. Tap Terminal -> opens Built-in Persistent PTY Terminal directly
        await tester.tap(find.text('Terminal'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));

        expect(find.byType(PtyTerminalView), findsOneWidget);
        expect(find.text('Zero-SSH PTY'), findsOneWidget);
        expect(find.text('System SSH'), findsOneWidget);
        expect(find.text('zsh'), findsOneWidget);

        // Verify ANSI SGR text renders cleanly and OSC window title noise is stripped
        expect(find.text('green-ok', findRichText: true), findsOneWidget);
        expect(find.textContaining('studio-mac: ~', findRichText: true), findsNothing);

        // 3. No visible TextField! Open direct soft keyboard, type 'cd /us', hit Tab for completion, Backspace, and Enter
        expect(
          find.descendant(
            of: find.byType(PtyTerminalView),
            matching: find.byType(TextField),
          ),
          findsNothing,
        );
        await tester.tap(find.byKey(const ValueKey<String>('pty_keyboard_toggle')));
        await tester.pump();
        tester.testTextInput.updateEditingValue(
          const TextEditingValue(
            text: '${DirectSoftKeyboardController.sentinel}cd /us',
            selection: TextSelection.collapsed(offset: 7),
          ),
        );
        await tester.pump();
        await tester.tap(find.text('Tab'));
        await tester.pump();
        tester.testTextInput.updateEditingValue(
          const TextEditingValue(text: '', selection: TextSelection.collapsed(offset: 0)),
        );
        await tester.pump();
        tester.testTextInput.updateEditingValue(
          const TextEditingValue(
            text: '${DirectSoftKeyboardController.sentinel}uname -a',
            selection: TextSelection.collapsed(offset: 9),
          ),
        );
        await tester.testTextInput.receiveAction(TextInputAction.send);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));

        expect(
          transport.sentPtyInputs,
          containsAllInOrder(<String>['cd /us', '\t', '\x7f', 'uname -a', '\r']),
        );
        expect(find.textContaining('Darwin arm64', findRichText: true), findsOneWidget);

        // 4. Tap Back -> detaches terminal view cleanly WITHOUT calling /api/pty/close
        await tester.tap(find.text('Back'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));

        expect(find.byType(PtyTerminalView), findsNothing);
        expect(transport.calls.where((c) => c.$2 == '/api/pty/close'), isEmpty);

        // 5. Select SSH-only host (prod-ssh-01) -> Terminal calls native /api/ops/terminal instead of PTY
        await tester.tap(find.text('prod-ssh-01'));
        await tester.pumpAndSettle();
        expect(find.text('Terminal'), findsOneWidget);

        await tester.tap(find.text('Terminal'));
        await tester.pumpAndSettle();

        expect(find.byType(PtyTerminalView), findsNothing);
        expect(
          transport.calls.any(
            (c) => c.$2 == '/api/ops/terminal' && c.$3?['host_id'] == 'h-ssh',
          ),
          isTrue,
        );
      },
    );

    testWidgets(
      'PtyTerminalView auto-focuses with blinking cursor, accepts direct keyboard typing, and follows Light/Dark mode',
      (WidgetTester tester) async {
        tester.view.physicalSize = const Size(1680, 960);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final transport = _V4MockTransport();
        addTearDown(transport.dispose);

        await tester.pumpWidget(NodeDeckApp(transport: transport));
        await tester.pumpAndSettle();

        // Open terminal in Light Mode (default mock theme = 'light')
        await tester.tap(find.text('Terminal'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 120));

        expect(find.byType(PtyTerminalView), findsOneWidget);

        // Verify Light Mode canvas background (#FAFBFD, NOT dark #0F1419)
        final lightBgBox = tester.widget<ColoredBox>(
          find.descendant(
            of: find.byType(PtyTerminalView),
            matching: find.byType(ColoredBox),
          ).first,
        );
        expect(lightBgBox.color, const Color(0xFFFAFBFD));

        // Verify explicit WidgetSpan cursor box is visibly rendered AND actually blinks ON -> OFF -> ON
        final cursorFinder = find.byKey(const ValueKey<String>('pty_blinking_cursor'));
        expect(cursorFinder, findsOneWidget);
        Color? cursorColor() =>
            (tester.widget<Container>(cursorFinder).decoration as BoxDecoration?)?.color;
        expect(cursorColor(), isNot(Colors.transparent));

        // Verify direct keyboard input works immediately without clicking the IME TextField
        await tester.sendKeyEvent(LogicalKeyboardKey.keyL);
        await tester.sendKeyEvent(LogicalKeyboardKey.keyS);
        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await tester.pump(const Duration(milliseconds: 60));

        expect(transport.sentPtyInputs, containsAllInOrder(<String>['l', 's', '\r']));
        // Typing keeps cursor solid ON immediately
        expect(cursorColor(), isNot(Colors.transparent));

        // After 530ms blink period, cursor MUST toggle OFF (transparent)
        await tester.pump(const Duration(milliseconds: 560));
        expect(cursorColor(), Colors.transparent);

        // After another 530ms, cursor MUST toggle back ON (solid teal)
        await tester.pump(const Duration(milliseconds: 560));
        expect(cursorColor(), isNot(Colors.transparent));

        // Close cleanly so periodic timer cancels without leak
        await tester.tap(find.text('Back'));
        await tester.pump(const Duration(milliseconds: 100));
        expect(find.byType(PtyTerminalView), findsNothing);
      },
    );
  });
}
