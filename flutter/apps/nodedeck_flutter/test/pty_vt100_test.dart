import 'dart:async';
import 'dart:convert';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nodedeck_client/nodedeck_client.dart';
import 'package:nodedeck_flutter/features/terminal/pty_terminal_view.dart';
import 'package:nodedeck_ui/nodedeck_ui.dart';

class _PtyVtMockTransport implements EngineTransport {
  final StreamController<EngineEvent> eventController =
      StreamController<EngineEvent>.broadcast();

  final List<String> sentInputs = <String>[];
  final List<(int cols, int rows)> resizeCalls = <(int, int)>[];
  final List<String> queuedChunks = <String>[];
  Completer<Map<String, dynamic>>? pendingPoll;

  String initialOutput = 'user@host:~\$ ls\r\nREADME.md  src\r\nuser@host:~\$ ';
  int cursor = 48;

  void pushChunk(String chunk) {
    cursor += utf8.encode(chunk).length;
    final c = pendingPoll;
    if (c != null && !c.isCompleted) {
      pendingPoll = null;
      c.complete(<String, dynamic>{
        'ok': true,
        'session_id': 'pty-vt-1',
        'cursor': cursor,
        'data_b64': base64Encode(utf8.encode(chunk)),
        'alive': true,
        'exit_code': null,
      });
    } else {
      queuedChunks.add(chunk);
    }
  }

  Map<String, dynamic> _buildState() {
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
        'username': 'dev',
        'display_name': 'Dev',
        'device_name': 'Workstation',
        'virtual_ip': '10.144.0.10',
        'daemon_running': true,
        'peers': const <Map<String, dynamic>>[],
      },
      'local_host': <String, dynamic>{
        'available': true,
        'running': true,
        'port': 47989,
      },
      'hosts': <Map<String, dynamic>>[
        <String, dynamic>{
          'id': 'h-vt',
          'alias': 'linux-box',
          'hostname': '10.144.0.50',
          'virtual_ip': '10.144.0.50',
          'ssh_user': 'dev',
          'ssh_port': 22,
          'http_port': 47989,
          'source': 'account',
          'device_id': 'dev-linux-50',
          'platform': 'linux',
          'pinned': true,
        },
      ],
      'probes': <String, dynamic>{
        'h-vt': <String, dynamic>{
          'host_id': 'h-vt',
          'online': true,
          'ssh_reachable': true,
          'mesh_reachable': true,
          'file_agent_reachable': true,
          'sunshine_reachable': true,
          'sunshine_paired': true,
          'latency_ms': 4.0,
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
      case '/api/pty/list':
        return <String, dynamic>{
          'ok': true,
          'sessions': <Map<String, dynamic>>[
            <String, dynamic>{
              'session_id': 'pty-vt-1',
              'title': 'bash',
              'cols': 80,
              'rows': 24,
              'alive': true,
              'exit_code': null,
              'cursor': cursor,
              'created_at': 1700000000,
            },
          ],
        };
      case '/api/pty/open':
        return <String, dynamic>{
          'ok': true,
          'session_id': (body?['session_id'] ?? 'pty-vt-1').toString(),
          'title': 'bash',
          'cols': body?['cols'] ?? 80,
          'rows': body?['rows'] ?? 24,
          'alive': true,
          'base_offset': 0,
          'cursor': cursor,
          'data_b64': base64Encode(utf8.encode(initialOutput)),
        };
      case '/api/pty/input':
        final b64 = (body?['data_b64'] ?? '').toString();
        final decoded = utf8.decode(base64Decode(b64));
        sentInputs.add(decoded);
        return <String, dynamic>{'ok': true, 'written': decoded.length};
      case '/api/pty/poll':
        if (queuedChunks.isNotEmpty) {
          final chunk = queuedChunks.removeAt(0);
          return <String, dynamic>{
            'ok': true,
            'session_id': 'pty-vt-1',
            'cursor': cursor,
            'data_b64': base64Encode(utf8.encode(chunk)),
            'alive': true,
            'exit_code': null,
          };
        }
        final completer = Completer<Map<String, dynamic>>();
        pendingPoll = completer;
        return completer.future;
      case '/api/pty/resize':
        resizeCalls.add(
          ((body?['cols'] as num?)?.toInt() ?? 80, (body?['rows'] as num?)?.toInt() ?? 24),
        );
        return <String, dynamic>{
          'ok': true,
          'session_id': (body?['session_id'] ?? 'pty-vt-1').toString(),
          'cols': body?['cols'] ?? 80,
          'rows': body?['rows'] ?? 24,
        };
      case '/api/pty/close':
        return const <String, dynamic>{'ok': true, 'closed': true};
      default:
        return <String, dynamic>{'ok': true, 'state': _buildState()};
    }
  }

  @override
  Stream<EngineEvent> events() => eventController.stream;

  @override
  Future<void> dispose() async {
    final c = pendingPoll;
    if (c != null && !c.isCompleted) {
      pendingPoll = null;
      c.complete(<String, dynamic>{
        'ok': true,
        'session_id': 'pty-vt-1',
        'cursor': cursor,
        'data_b64': '',
        'alive': false,
        'exit_code': 0,
      });
    }
    await eventController.close();
  }
}

void main() {
  group('PtyTerminalBuffer 2D VT100/xterm emulator', () {
    test('Alternate screen (?1049h / ?1049l) isolates full-screen TUI and restores primary screen & cursor', () {
      final buf = PtyTerminalBuffer(cols: 40, rows: 10);

      // Populate primary screen and place cursor at row 2, col 10
      buf.write('primary-line-1\r\nprimary-line-2\r\n1234567890');
      expect(buf.inAltScreen, isFalse);
      expect(buf.cursorRow, 2);
      expect(buf.cursorCol, 10);

      // Enter alternate screen (like vim / htop)
      buf.write('\x1b[?1049h\x1b[?1h');
      expect(buf.inAltScreen, isTrue);
      expect(buf.applicationCursorKeys, isTrue);
      expect(buf.lineCount, 10);
      expect(buf.cursorRow, 0);
      expect(buf.cursorCol, 0);

      // Draw colored TUI at explicit 2D coordinates with CSI H + SGR 24-bit & 256 colors
      buf.write('\x1b[1;1H\x1b[1;38;2;20;184;166mHTOP HEADER\x1b[0m');
      buf.write('\x1b[5;6H\x1b[38;5;208mPID 4242 python\x1b[0m');
      buf.write('\x1b[10;1H\x1b[7mF10 Quit\x1b[27m');

      expect(buf.screenRowText(0), 'HTOP HEADER');
      expect(buf.screenRowText(4), '     PID 4242 python');
      expect(buf.screenRowText(9), 'F10 Quit');
      expect(buf.plainText, isNot(contains('primary-line-1')));

      // Exit alternate screen -> primary screen & cursor MUST be restored intact
      buf.write('\x1b[?1l\x1b[?1049l');
      expect(buf.inAltScreen, isFalse);
      expect(buf.applicationCursorKeys, isFalse);
      expect(buf.cursorRow, 2);
      expect(buf.cursorCol, 10);
      expect(buf.plainText, 'primary-line-1\nprimary-line-2\n1234567890');

      // Continue typing on primary screen at restored cursor
      buf.write('XYZ');
      expect(buf.screenRowText(2), '1234567890XYZ');
    });

    test('DECSTBM scroll region (CSI r), insert/delete lines (CSI L/M), scroll up/down (CSI S/T), and reverse index (ESC M)', () {
      final buf = PtyTerminalBuffer(cols: 30, rows: 6);
      buf.write(
        '\x1b[1;1HHEADER\r\n'
        'row-1\r\n'
        'row-2\r\n'
        'row-3\r\n'
        'row-4\r\n'
        'FOOTER',
      );

      // Set scroll region to rows 2..5 (1-based => 0-based 1..4)
      buf.write('\x1b[2;5r');
      expect(buf.scrollTop, 1);
      expect(buf.scrollBottom, 4);
      expect(buf.cursorRow, 0);
      expect(buf.cursorCol, 0);

      // Scroll up 1 line inside region via LF at bottom margin (row 5 = index 4)
      buf.write('\x1b[5;1H\nrow-5');
      expect(buf.screenRowText(0), 'HEADER');
      expect(buf.screenRowText(1), 'row-2');
      expect(buf.screenRowText(2), 'row-3');
      expect(buf.screenRowText(3), 'row-4');
      expect(buf.screenRowText(4), 'row-5');
      expect(buf.screenRowText(5), 'FOOTER');

      // Reverse index (ESC M) at top margin (row 2 = index 1) scrolls region DOWN
      buf.write('\x1b[2;1H\x1bMtop-new');
      expect(buf.screenRowText(0), 'HEADER');
      expect(buf.screenRowText(1), 'top-new');
      expect(buf.screenRowText(2), 'row-2');
      expect(buf.screenRowText(3), 'row-3');
      expect(buf.screenRowText(4), 'row-4');
      expect(buf.screenRowText(5), 'FOOTER');

      // Insert 1 line at row 3 (index 2) via CSI L
      buf.write('\x1b[3;1H\x1b[1Linserted');
      expect(buf.screenRowText(0), 'HEADER');
      expect(buf.screenRowText(1), 'top-new');
      expect(buf.screenRowText(2), 'inserted');
      expect(buf.screenRowText(3), 'row-2');
      expect(buf.screenRowText(4), 'row-3');
      expect(buf.screenRowText(5), 'FOOTER');

      // Delete 1 line at row 3 (index 2) via CSI M
      buf.write('\x1b[3;1H\x1b[1M');
      expect(buf.screenRowText(1), 'top-new');
      expect(buf.screenRowText(2), 'row-2');
      expect(buf.screenRowText(3), 'row-3');
      expect(buf.screenRowText(4), '');
      expect(buf.screenRowText(5), 'FOOTER');

      // CSI S / CSI T explicit scroll up/down inside scroll region
      buf.write('\x1b[1S');
      expect(buf.screenRowText(0), 'HEADER');
      expect(buf.screenRowText(1), 'row-2');
      expect(buf.screenRowText(2), 'row-3');
      expect(buf.screenRowText(5), 'FOOTER');

      buf.write('\x1b[1T');
      expect(buf.screenRowText(1), '');
      expect(buf.screenRowText(2), 'row-2');
      expect(buf.screenRowText(5), 'FOOTER');
    });

    test('Cursor positioning, erase modes (CSI 2K/1K/0K/0J/1J/3J), char edits (CSI @/P/X), and save/restore cursor', () {
      final buf = PtyTerminalBuffer(cols: 20, rows: 5);

      // Cursor movement: H, A, B, C, D, E, F, G, d
      buf.write('\x1b[3;5Hhello');
      expect(buf.cursorRow, 2);
      expect(buf.cursorCol, 9);

      // Save cursor via ESC 7, move elsewhere, restore via ESC 8
      buf.write('\x1b7\x1b[1;1HTOP\x1b8!');
      expect(buf.screenRowText(0), 'TOP');
      expect(buf.screenRowText(2), '    hello!');

      // CSI s / CSI u save/restore
      buf.write('\x1b[s\x1b[5;1HBOT\x1b[u?');
      expect(buf.screenRowText(4), 'BOT');
      expect(buf.screenRowText(2), '    hello!?');

      // CSI @ (insert chars), CSI P (delete chars), CSI X (erase chars)
      buf.write('\x1b[2;1Habcdef');
      buf.write('\x1b[2;3H\x1b[2@XY'); // insert 2 spaces at col 2 ('c') then write XY -> abXYcdef
      expect(buf.screenRowText(1), 'abXYcdef');

      buf.write('\x1b[2;3H\x1b[2P'); // delete 2 chars ('XY') -> abcdef
      expect(buf.screenRowText(1), 'abcdef');

      buf.write('\x1b[2;2H\x1b[3X'); // erase 3 chars ('bcd') -> a   ef
      expect(buf.screenRowText(1), 'a   ef');

      // CSI 2K erases entire current line
      buf.write('\x1b[2;4H\x1b[2K');
      expect(buf.screenRowText(1), '');

      // CSI ?25l / ?25h cursor visibility
      expect(buf.cursorVisible, isTrue);
      buf.write('\x1b[?25l');
      expect(buf.cursorVisible, isFalse);
      buf.write('\x1b[?25h');
      expect(buf.cursorVisible, isTrue);

      // CSI E / F / G / d / A / B / C / D
      buf.write('\x1b[2;10H');
      buf.write('\x1b[1A'); // row 0, col 9
      expect((buf.cursorRow, buf.cursorCol), (0, 9));
      buf.write('\x1b[2B\x1b[3D\x1b[1C'); // row 2, col 7
      expect((buf.cursorRow, buf.cursorCol), (2, 7));
      buf.write('\x1b[1E'); // next line col 0 => (3, 0)
      expect((buf.cursorRow, buf.cursorCol), (3, 0));
      buf.write('\x1b[2F'); // prev 2 lines col 0 => (1, 0)
      expect((buf.cursorRow, buf.cursorCol), (1, 0));
      buf.write('\x1b[12G\x1b[4d'); // col 11, row 3
      expect((buf.cursorRow, buf.cursorCol), (3, 11));
    });

    test('Split escape sequences, OSC/DCS stripping, split UTF-8 bytes, scrollback ring, and resize', () {
      final buf = PtyTerminalBuffer(cols: 20, rows: 5, maxScrollback: 100);

      // Split OSC with ST (ESC \) and DCS across chunks
      buf.write('\x1b]2;Window ');
      buf.write('Title\x1b\\');
      buf.write('\x1bP1+r544E\x1b');
      buf.write('\\ok-');
      expect(buf.windowTitle, 'Window Title');
      expect(buf.plainText, 'ok-');

      // Split 3-byte UTF-8 characters ('─' = E2 94 80, '中' = E4 B8 AD) across chunks
      final fullUtf8 = utf8.encode('─中');
      buf.writeBytes(fullUtf8.sublist(0, 2)); // incomplete '─'
      buf.writeBytes(fullUtf8.sublist(2, 4)); // completes '─', starts '中'
      buf.writeBytes(fullUtf8.sublist(4)); // completes '中'
      expect(buf.plainText, 'ok-─中');

      // Overflow into scrollback and verify CSI 3J clears scrollback
      for (var i = 0; i < 8; i++) {
        buf.write('\r\nline-$i');
      }
      expect(buf.scrollbackLength, greaterThan(0));
      expect(buf.plainText, contains('ok-─中'));
      expect(buf.plainText, contains('line-7'));

      // Resize cleanly preserves content
      buf.resize(40, 8);
      expect(buf.cols, 40);
      expect(buf.rows, 8);
      expect(buf.plainText, contains('line-7'));

      // CSI 3J clears scrollback and active screen
      buf.write('\x1b[3Jclean');
      expect(buf.scrollbackLength, 0);
      expect(buf.plainText, 'clean');
    });

    test('encodeVtKey covers arrows (normal + DECCKM), nav, editing, F1-F12, Shift+Tab, Ctrl+A..Z, and Alt', () {
      // Arrows normal mode
      expect(encodeVtKey(key: LogicalKeyboardKey.arrowUp), '\x1b[A');
      expect(encodeVtKey(key: LogicalKeyboardKey.arrowDown), '\x1b[B');
      expect(encodeVtKey(key: LogicalKeyboardKey.arrowRight), '\x1b[C');
      expect(encodeVtKey(key: LogicalKeyboardKey.arrowLeft), '\x1b[D');

      // Arrows DECCKM application cursor mode
      expect(encodeVtKey(key: LogicalKeyboardKey.arrowUp, appCursorKeys: true), '\x1bOA');
      expect(encodeVtKey(key: LogicalKeyboardKey.arrowDown, appCursorKeys: true), '\x1bOB');
      expect(encodeVtKey(key: LogicalKeyboardKey.arrowRight, appCursorKeys: true), '\x1bOC');
      expect(encodeVtKey(key: LogicalKeyboardKey.arrowLeft, appCursorKeys: true), '\x1bOD');

      // Home/End/PageUp/PageDown/Insert/Delete
      expect(encodeVtKey(key: LogicalKeyboardKey.home), '\x1b[H');
      expect(encodeVtKey(key: LogicalKeyboardKey.end), '\x1b[F');
      expect(encodeVtKey(key: LogicalKeyboardKey.pageUp), '\x1b[5~');
      expect(encodeVtKey(key: LogicalKeyboardKey.pageDown), '\x1b[6~');
      expect(encodeVtKey(key: LogicalKeyboardKey.insert), '\x1b[2~');
      expect(encodeVtKey(key: LogicalKeyboardKey.delete), '\x1b[3~');

      // Esc, Tab, Shift+Tab, Enter, Backspace
      expect(encodeVtKey(key: LogicalKeyboardKey.escape), '\x1b');
      expect(encodeVtKey(key: LogicalKeyboardKey.tab), '\t');
      expect(encodeVtKey(key: LogicalKeyboardKey.tab, shift: true), '\x1b[Z');
      expect(encodeVtKey(key: LogicalKeyboardKey.enter), '\r');
      expect(encodeVtKey(key: LogicalKeyboardKey.backspace), '\x7f');

      // F1-F12
      expect(encodeVtKey(key: LogicalKeyboardKey.f1), '\x1bOP');
      expect(encodeVtKey(key: LogicalKeyboardKey.f4), '\x1bOS');
      expect(encodeVtKey(key: LogicalKeyboardKey.f5), '\x1b[15~');
      expect(encodeVtKey(key: LogicalKeyboardKey.f10), '\x1b[21~');
      expect(encodeVtKey(key: LogicalKeyboardKey.f12), '\x1b[24~');

      // Ctrl+A, Ctrl+C, Ctrl+D, Ctrl+Z
      expect(encodeVtKey(key: LogicalKeyboardKey.keyA, ctrl: true), '\x01');
      expect(encodeVtKey(key: LogicalKeyboardKey.keyC, ctrl: true), '\x03');
      expect(encodeVtKey(key: LogicalKeyboardKey.keyD, ctrl: true), '\x04');
      expect(encodeVtKey(key: LogicalKeyboardKey.keyZ, ctrl: true), '\x1a');

      // Alt + character
      expect(encodeVtKey(key: LogicalKeyboardKey.keyB, character: 'b', alt: true), '\x1bb');
    });
  });

  group('PtyTerminalView full-screen TUI & VT keyboard widget tests', () {
    testWidgets(
      'renders full-screen alt-screen TUI, sends VT arrows/Escape/Ctrl+C, toggles IME bar, and restores primary screen',
      (WidgetTester tester) async {
        tester.view.physicalSize = const Size(1280, 820);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final transport = _PtyVtMockTransport();
        final store = NdAppStore(transport);
        final toasts = NdToastController();
        addTearDown(() async {
          store.dispose();
          toasts.dispose();
          await transport.dispose();
        });
        await store.initialize();
        final host = store.selectedHost!;

        await tester.pumpWidget(
          MaterialApp(
            theme: NdTheme.light(),
            home: Scaffold(
              body: NdToastHost(
                controller: toasts,
                child: PtyTerminalView(
                  store: store,
                  toasts: toasts,
                  host: host,
                  onClose: () {},
                  enableResizeDebounce: false,
                  isMobileOverride: true,
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 60));

        // Primary screen renders initial shell output
        expect(find.textContaining('README.md', findRichText: true), findsOneWidget);

        // Remote shell launches a full-screen TUI (alt screen + DECCKM + positioned rows)
        transport.pushChunk(
          '\x1b[?1049h\x1b[?1h'
          '\x1b[1;1H\x1b[1;32mNVITOP MONITOR\x1b[0m'
          '\x1b[3;1HGPU0 42C 120W'
          '\x1b[5;1HPress q to quit',
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 60));

        expect(find.text('NVITOP MONITOR', findRichText: true), findsOneWidget);
        expect(find.text('GPU0 42C 120W', findRichText: true), findsOneWidget);
        expect(find.textContaining('README.md', findRichText: true), findsNothing);

        // Canvas auto-focused on alt-screen entry: send ArrowUp (DECCKM -> ESC O A), Escape, Ctrl+C
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.keyC);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));

        expect(transport.sentInputs, contains('\x1bOA'));
        expect(transport.sentInputs, contains('\x1b'));
        expect(transport.sentInputs, contains('\x03'));

        // Zero visible TextField: direct keyboard toggle + Tab/Ctrl/Paste latch chips on mobile
        expect(find.byType(TextField), findsNothing);
        expect(find.byKey(const ValueKey<String>('pty_keyboard_toggle')), findsOneWidget);
        expect(find.byKey(const ValueKey<String>('pty_ctrl_latch')), findsOneWidget);
        expect(find.byKey(const ValueKey<String>('pty_paste_chip')), findsOneWidget);
        expect(find.text('Hide'), findsOneWidget);
        await tester.tap(find.byKey(const ValueKey<String>('pty_keyboard_toggle')));
        await tester.pump();
        expect(find.text('Keyboard'), findsOneWidget);
        await tester.tap(find.byKey(const ValueKey<String>('pty_keyboard_toggle')));
        await tester.pump();
        expect(find.text('Hide'), findsOneWidget);

        // Exit TUI alt screen -> primary screen returns intact
        transport.pushChunk('\x1b[?1l\x1b[?1049l');
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 60));

        expect(find.text('NVITOP MONITOR', findRichText: true), findsNothing);
        expect(find.textContaining('README.md', findRichText: true), findsOneWidget);
      },
    );
  });
}
