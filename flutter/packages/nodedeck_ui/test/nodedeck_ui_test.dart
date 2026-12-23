import 'dart:async';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nodedeck_ui/nodedeck_ui.dart';

void main() {
  group('NdPalette & NdTheme', () {
    test('light and dark palettes match exact NodeDeck v4.0 tokens', () {
      expect(NdPalette.light.windowBg, const Color(0xFFF5F5F7));
      expect(NdPalette.light.sidebarBg, const Color(0xFFEBEBEF));
      expect(NdPalette.light.cardBg, const Color(0xFFFFFFFF));
      expect(NdPalette.light.textPrimary, const Color(0xFF1C1C1E));
      expect(NdPalette.light.accent, const Color(0xFF148575));
      expect(NdPalette.light.accentHover, const Color(0xFF107062));

      expect(NdPalette.dark.windowBg, const Color(0xFF1E1E1E));
      expect(NdPalette.dark.sidebarBg, const Color(0xFF252527));
      expect(NdPalette.dark.cardBg, const Color(0xFF29292C));
      expect(NdPalette.dark.textPrimary, const Color(0xFFF2F2F4));
      expect(NdPalette.dark.accent, const Color(0xFF148575));
      expect(NdPalette.dark.accentHover, const Color(0xFF179886));
    });

    test('severityColor thresholds apply warning at 0.80 and critical at 0.92', () {
      const p = NdPalette.dark;
      expect(p.severityColor(0.50, p.cpu), p.cpu);
      expect(p.severityColor(0.799, p.cpu), p.cpu);
      expect(p.severityColor(0.80, p.cpu), p.warning);
      expect(p.severityColor(0.919, p.cpu), p.warning);
      expect(p.severityColor(0.92, p.cpu), p.critical);
      expect(p.severityColor(1.0, p.cpu), p.critical);
    });

    test('avatarColorFor deterministically maps alias to avatarPalette', () {
      const p = NdPalette.dark;
      final c1 = p.avatarColorFor('gpu-node-01');
      final c2 = p.avatarColorFor('gpu-node-01');
      expect(c1, c2);
      expect(p.avatarPalette, contains(c1));
    });

    testWidgets('NdTheme exposes NdPalette extension on context', (tester) async {
      late NdPalette resolved;
      await tester.pumpWidget(
        MaterialApp(
          theme: NdTheme.dark(),
          home: Builder(
            builder: (context) {
              resolved = context.nd;
              return const SizedBox.shrink();
            },
          ),
        ),
      );
      expect(resolved.windowBg, NdPalette.dark.windowBg);
    });
  });

  group('NdIcon', () {
    testWidgets('renders every NdIconData without throwing', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: NdTheme.dark(),
          home: Scaffold(
            body: SingleChildScrollView(
              child: Wrap(
                spacing: 4,
                runSpacing: 4,
                children: NdIconData.values
                    .map((icon) => NdIcon(icon, size: 18))
                    .toList(growable: false),
              ),
            ),
          ),
        ),
      );
      expect(find.byType(NdIcon), findsNWidgets(NdIconData.values.length));
    });
  });

  group('Primitives', () {
    testWidgets('NdAsyncButton prevents double-click and shows spinner while pending', (tester) async {
      var calls = 0;
      final completer = Completer<void>();

      await tester.pumpWidget(
        MaterialApp(
          theme: NdTheme.light(),
          home: Scaffold(
            body: NdAsyncButton(
              label: 'Connect',
              busyLabel: 'Connecting',
              variant: NdButtonVariant.primary,
              onPressed: () {
                calls++;
                return completer.future;
              },
            ),
          ),
        ),
      );

      await tester.tap(find.text('Connect'));
      await tester.pump();
      expect(calls, 1);
      expect(find.text('Connecting'), findsOneWidget);
      expect(find.byType(CircularProgressIndicator), findsOneWidget);

      // Second tap while busy must be ignored.
      await tester.tap(find.text('Connecting'));
      await tester.pump();
      expect(calls, 1);

      completer.complete();
      await tester.pump();
      expect(find.text('Connect'), findsOneWidget);
      expect(find.byType(CircularProgressIndicator), findsNothing);
    });

    testWidgets('NdSegmentedBar notifies on selection change', (tester) async {
      var selected = 'all';
      await tester.pumpWidget(
        MaterialApp(
          theme: NdTheme.dark(),
          home: Scaffold(
            body: StatefulBuilder(
              builder: (context, setState) {
                return NdSegmentedBar<String>(
                  selected: selected,
                  items: const [
                    NdSegmentItem(value: 'all', label: 'All', count: 4),
                    NdSegmentItem(value: 'online', label: 'Online', count: 2),
                  ],
                  onChanged: (v) => setState(() => selected = v),
                );
              },
            ),
          ),
        ),
      );

      await tester.tap(find.text('Online'));
      await tester.pump();
      expect(selected, 'online');
    });

    testWidgets('NdToastHost caps visible toasts at 4 and dismisses on click', (tester) async {
      final ctrl = NdToastController(
        defaultDuration: const Duration(seconds: 30),
        errorDuration: const Duration(seconds: 30),
      );
      addTearDown(ctrl.dispose);

      await tester.pumpWidget(
        MaterialApp(
          theme: NdTheme.dark(),
          home: NdToastHost(
            controller: ctrl,
            child: const Scaffold(body: Text('Main')),
          ),
        ),
      );

      for (var i = 1; i <= 5; i++) {
        ctrl.ok('Toast $i');
      }
      await tester.pump();

      expect(ctrl.items.length, 4);
      expect(find.text('Toast 1'), findsNothing);
      expect(find.text('Toast 5'), findsOneWidget);

      await tester.tap(find.text('Toast 5'));
      await tester.pump();
      expect(find.text('Toast 5'), findsNothing);
      expect(ctrl.items.length, 3);
    });

    testWidgets('NdSplitView shows side-by-side on desktop and collapses below 760px', (tester) async {
      tester.view.physicalSize = const Size(1000, 700);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);

      await tester.pumpWidget(
        MaterialApp(
          theme: NdTheme.dark(),
          home: const NdSplitView(
            sidebar: Text('SidebarPane'),
            detail: Text('DetailPane'),
          ),
        ),
      );
      expect(find.text('SidebarPane'), findsOneWidget);
      expect(find.text('DetailPane'), findsOneWidget);

      tester.view.physicalSize = const Size(640, 700);
      await tester.pumpWidget(
        MaterialApp(
          theme: NdTheme.dark(),
          home: const NdSplitView(
            sidebar: Text('SidebarPane'),
            detail: Text('DetailPane'),
            compactSidebarOpen: false,
          ),
        ),
      );
      expect(find.text('SidebarPane'), findsNothing);
      expect(find.text('DetailPane'), findsOneWidget);
    });

    test('HostAvatar infers icons from alias and platform', () {
      expect(HostAvatar.inferIcon('rtx-4090-box', 'linux'), NdIconData.cpu);
      expect(HostAvatar.inferIcon('hpc-slurm-01', 'linux'), NdIconData.cluster);
      expect(HostAvatar.inferIcon('iPad-Pro', 'ios'), NdIconData.phone);
      expect(HostAvatar.inferIcon('MacBook-Studio', 'macos'), NdIconData.desktop);
      expect(HostAvatar.inferIcon('aws-vps', 'linux'), NdIconData.cloud);
      expect(HostAvatar.inferIcon('db-01', 'linux'), NdIconData.server);
    });
  });
}
