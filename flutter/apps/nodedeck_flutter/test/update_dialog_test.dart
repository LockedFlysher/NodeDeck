import 'dart:async';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nodedeck_client/nodedeck_client.dart';
import 'package:nodedeck_flutter/features/modals/update_dialog.dart';
import 'package:nodedeck_ui/nodedeck_ui.dart';

class _UpdateTestTransport implements EngineTransport {
  _UpdateTestTransport({required Map<String, dynamic> initialUpdate})
      : _update = Map<String, dynamic>.from(initialUpdate);

  final StreamController<EngineEvent> _events =
      StreamController<EngineEvent>.broadcast();
  final List<String> calls = <String>[];
  Map<String, dynamic> _update;

  void emitUpdate(Map<String, dynamic> update) {
    _update = Map<String, dynamic>.from(update);
    _events.add(
      EngineEvent(
        type: 'update_progress',
        data: <String, dynamic>{'data': _update},
      ),
    );
  }

  Map<String, dynamic> _state() => <String, dynamic>{
        'host_platform': 'ios',
        'settings': <String, dynamic>{
          'language': 'zh',
          'theme': 'dark',
          'accepted_terms_version': NdAppStore.currentTermsVersion,
        },
        'account': const <String, dynamic>{},
        'local_host': const <String, dynamic>{},
        'hosts': const <Map<String, dynamic>>[],
        'probes': const <String, dynamic>{},
        'port_forwards': const <Map<String, dynamic>>[],
        'active_forward_ids': const <String>[],
        'update': _update,
      };

  @override
  Future<Map<String, dynamic>> call(
    String method,
    String path, [
    Map<String, dynamic>? body,
  ]) async {
    calls.add('$method $path');
    switch (path) {
      case '/api/state':
        return _state();
      case '/api/update/install':
        _update = <String, dynamic>{
          ..._update,
          'state': 'downloading',
          'bytes_received': 0,
          'total_bytes': 52428800,
          'downloaded_path': '',
          'message': '',
        };
        return <String, dynamic>{'ok': true, 'update': _update};
      case '/api/update/cancel':
        _update = <String, dynamic>{
          ..._update,
          'state': 'available',
          'bytes_received': 0,
          'message': '',
        };
        return <String, dynamic>{'ok': true, 'update': _update};
      default:
        return <String, dynamic>{'ok': true};
    }
  }

  @override
  Stream<EngineEvent> events() => _events.stream;

  @override
  Future<void> dispose() async {
    await _events.close();
  }
}

Future<void> _pumpDialog(
  WidgetTester tester, {
  required NdAppStore store,
  required NdToastController toasts,
  required bool isIosOverride,
}) async {
  await tester.pumpWidget(
    MaterialApp(
      theme: NdTheme.dark(),
      home: Builder(
        builder: (context) => Scaffold(
          body: NdToastHost(
            controller: toasts,
            child: Center(
              child: ElevatedButton(
                onPressed: () {
                  showUpdateDialog(
                    context,
                    store: store,
                    toasts: toasts,
                    isIosOverride: isIosOverride,
                  );
                },
                child: const Text('OPEN_UPDATE'),
              ),
            ),
          ),
        ),
      ),
    ),
  );
  await tester.tap(find.text('OPEN_UPDATE'));
  await tester.pump(const Duration(milliseconds: 50));
  await tester.pump(const Duration(milliseconds: 250));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const platformChannel = MethodChannel('com.nodedeck.app/platform');

  late List<MethodCall> platformCalls;

  setUp(() {
    platformCalls = <MethodCall>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(platformChannel, (call) async {
      platformCalls.add(call);
      if (call.method == 'installIpa') {
        return 'shared';
      }
      if (call.method == 'openUrl') {
        return true;
      }
      return null;
    });
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(platformChannel, null);
  });

  testWidgets('iOS available update downloads in-app with live progress and cancel', (tester) async {
    final transport = _UpdateTestTransport(
      initialUpdate: <String, dynamic>{
        'current_version': '4.0.13',
        'latest_version': '4.0.14',
        'has_update': true,
        'state': 'available',
        'release_title': 'NodeDeck v4.0.14',
        'release_url': 'https://github.com/LockedFlysher/NodeDeck/releases/tag/v4.0.14',
        'asset_name': 'NodeDeck-ios-arm64-v4.0.14.ipa',
        'download_url': 'https://example.invalid/NodeDeck-ios-arm64-v4.0.14.ipa',
        'total_bytes': 52428800,
      },
    );
    final store = NdAppStore(transport);
    final toasts = NdToastController();
    addTearDown(() async {
      toasts.dispose();
      store.dispose();
      await transport.dispose();
    });
    await store.initialize();

    await _pumpDialog(tester, store: store, toasts: toasts, isIosOverride: true);

    expect(find.text('下载并安装 IPA'), findsOneWidget);
    expect(find.text('打开下载页'), findsNothing);

    await tester.tap(find.text('下载并安装 IPA'));
    await tester.pump(const Duration(milliseconds: 50));
    expect(transport.calls, contains('POST /api/update/install'));

    transport.emitUpdate(<String, dynamic>{
      'current_version': '4.0.13',
      'latest_version': '4.0.14',
      'has_update': true,
      'state': 'downloading',
      'bytes_received': 23592960,
      'total_bytes': 52428800,
    });
    await tester.pump(const Duration(milliseconds: 50));

    expect(find.textContaining('45%'), findsWidgets);
    expect(find.text('22.5 MB / 50.0 MB'), findsOneWidget);
    expect(find.text('取消下载'), findsOneWidget);

    await tester.tap(find.text('取消下载'));
    await tester.pump(const Duration(milliseconds: 50));
    expect(transport.calls, contains('POST /api/update/cancel'));
  });

  testWidgets('iOS ready_to_install auto-invokes installIpa and allows 1-tap re-trigger', (tester) async {
    const ipaPath =
        '/var/mobile/Documents/Updates/nodedeck-update-4.0.14/NodeDeck-ios-arm64-v4.0.14.ipa';
    final transport = _UpdateTestTransport(
      initialUpdate: <String, dynamic>{
        'current_version': '4.0.13',
        'latest_version': '4.0.14',
        'has_update': true,
        'state': 'downloading',
        'bytes_received': 10485760,
        'total_bytes': 52428800,
      },
    );
    final store = NdAppStore(transport);
    final toasts = NdToastController();
    addTearDown(() async {
      toasts.dispose();
      store.dispose();
      await transport.dispose();
    });
    await store.initialize();

    await _pumpDialog(tester, store: store, toasts: toasts, isIosOverride: true);

    transport.emitUpdate(<String, dynamic>{
      'current_version': '4.0.13',
      'latest_version': '4.0.14',
      'has_update': true,
      'state': 'ready_to_install',
      'downloaded_path': ipaPath,
      'bytes_received': 52428800,
      'total_bytes': 52428800,
      'message': 'IPA 已下载并完成 SHA-256 校验，正在调起系统安装菜单。',
    });
    await tester.pump(const Duration(milliseconds: 50));

    final installCalls = platformCalls.where((c) => c.method == 'installIpa').toList();
    expect(installCalls, hasLength(1));
    expect((installCalls.first.arguments as Map<dynamic, dynamic>)['path'], ipaPath);

    expect(find.text('安装 / 导入 IPA'), findsOneWidget);
    final callsBeforeRetap = List<String>.from(transport.calls);
    await tester.tap(find.text('安装 / 导入 IPA'));
    await tester.pump(const Duration(milliseconds: 50));

    expect(platformCalls.where((c) => c.method == 'installIpa'), hasLength(2));
    expect(
      transport.calls.skip(callsBeforeRetap.length),
      isNot(contains('POST /api/update/install')),
    );
  });

  testWidgets('iOS downloading with unknown total_bytes renders indeterminate bar and MB count', (tester) async {
    final transport = _UpdateTestTransport(
      initialUpdate: <String, dynamic>{
        'current_version': '4.0.13',
        'latest_version': '4.0.14',
        'has_update': true,
        'state': 'downloading',
        'bytes_received': 5242880,
        'total_bytes': 0,
      },
    );
    final store = NdAppStore(transport);
    final toasts = NdToastController();
    addTearDown(() async {
      toasts.dispose();
      store.dispose();
      await transport.dispose();
    });
    await store.initialize();

    await _pumpDialog(tester, store: store, toasts: toasts, isIosOverride: true);

    expect(find.byType(LinearProgressIndicator), findsOneWidget);
    expect(find.text('5.0 MB'), findsOneWidget);
    expect(find.textContaining('0%'), findsNothing);
  });

  testWidgets('iOS error state shows both retry download and release page fallback', (tester) async {
    final transport = _UpdateTestTransport(
      initialUpdate: <String, dynamic>{
        'current_version': '4.0.13',
        'latest_version': '4.0.14',
        'has_update': true,
        'state': 'error',
        'release_url': 'https://github.com/LockedFlysher/NodeDeck/releases/tag/v4.0.14',
        'message': 'Download failed (timeout)',
      },
    );
    final store = NdAppStore(transport);
    final toasts = NdToastController();
    addTearDown(() async {
      toasts.dispose();
      store.dispose();
      await transport.dispose();
    });
    await store.initialize();

    await _pumpDialog(tester, store: store, toasts: toasts, isIosOverride: true);

    expect(find.text('下载并安装 IPA'), findsOneWidget);
    expect(find.text('打开下载页'), findsOneWidget);
  });
}
