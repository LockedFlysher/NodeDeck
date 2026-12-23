import 'dart:async';
import 'dart:io';
import 'dart:ui';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:nodedeck_client/nodedeck_client.dart';
import 'package:nodedeck_ui/nodedeck_ui.dart';

import 'core/engine_launcher.dart';
import 'shell/desktop_shell.dart';

void main(List<String> args) {
  WidgetsFlutterBinding.ensureInitialized();
  final useMock = args.contains('--mock') ||
      Platform.environment['NODEDECK_MOCK'] == '1';
  runApp(NodeDeckApp(useMock: useMock));
}

/// Root Flutter application for NodeDeck v4.0 Desktop.
///
/// Boots [DesktopEngineLauncher.connectOrStart] on normal runs, or attaches
/// directly to an injected [EngineTransport] (for widget tests and `--mock`).
class NodeDeckApp extends StatefulWidget {
  const NodeDeckApp({
    super.key,
    this.transport,
    this.launcher,
    this.useMock = false,
  });

  /// Optional pre-constructed transport (used in widget tests or headless previews).
  final EngineTransport? transport;

  /// Optional custom engine launcher (defaults to [DesktopEngineLauncher]).
  final DesktopEngineLauncher? launcher;

  /// When true and [transport] is null, runs with an in-memory demo transport.
  final bool useMock;

  @override
  State<NodeDeckApp> createState() => _NodeDeckAppState();
}

class _NodeDeckAppState extends State<NodeDeckApp> with WidgetsBindingObserver {
  late final DesktopEngineLauncher _launcher;
  final NdToastController _toasts = NdToastController();

  EngineConnectionInfo? _connectionInfo;
  EngineTransport? _ownedTransport;
  NdAppStore? _store;
  String? _bootError;
  bool _booting = true;
  bool _shuttingDown = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _launcher = widget.launcher ?? DesktopEngineLauncher();
    unawaited(_boot());
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _store?.dispose();
    _toasts.dispose();
    unawaited(_cleanupEngine());
    super.dispose();
  }

  @override
  Future<AppExitResponse> didRequestAppExit() async {
    await _cleanupEngine();
    return AppExitResponse.exit;
  }

  Future<void> _cleanupEngine() async {
    if (_shuttingDown) return;
    _shuttingDown = true;
    final owned = _ownedTransport;
    _ownedTransport = null;
    if (owned != null) {
      await owned.dispose();
    }
    final info = _connectionInfo;
    _connectionInfo = null;
    if (info != null) {
      await _launcher.shutdownOwned(info);
    }
  }

  Future<void> _boot() async {
    if (mounted) {
      setState(() {
        _booting = true;
        _bootError = null;
      });
    }

    try {
      EngineTransport transport;
      if (widget.transport != null) {
        transport = widget.transport!;
      } else if (widget.useMock) {
        transport = _DemoEngineTransport();
        _ownedTransport = transport;
      } else {
        final info = await _launcher.connectOrStart();
        _connectionInfo = info;
        transport = HttpEngineTransport(
          baseUrl: info.baseUrl,
          uiToken: info.token,
        );
        _ownedTransport = transport;
      }

      final store = NdAppStore(transport);
      await store.initialize();
      if (!mounted) {
        store.dispose();
        return;
      }
      setState(() {
        _store = store;
        _booting = false;
        _bootError = null;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _booting = false;
        _bootError = e.toString();
      });
    }
  }

  ThemeMode _resolveThemeMode(NdAppStore? store) {
    final raw = (store?.engineState.settings.theme ?? 'system').toLowerCase();
    return switch (raw) {
      'light' => ThemeMode.light,
      'dark' => ThemeMode.dark,
      _ => ThemeMode.system,
    };
  }

  void _handleQuit() {
    unawaited(_cleanupEngine().whenComplete(() {
      if (widget.transport == null) {
        exit(0);
      }
    }));
  }

  @override
  Widget build(BuildContext context) {
    final store = _store;
    if (store == null) {
      return MaterialApp(
        title: 'NodeDeck',
        debugShowCheckedModeBanner: false,
        theme: NdTheme.light(),
        darkTheme: NdTheme.dark(),
        themeMode: ThemeMode.system,
        home: _EngineBootScreen(
          booting: _booting,
          error: _bootError,
          onRetry: () => unawaited(_boot()),
        ),
      );
    }

    return ListenableBuilder(
      listenable: store,
      builder: (context, _) {
        return MaterialApp(
          title: 'NodeDeck',
          debugShowCheckedModeBanner: false,
          theme: NdTheme.light(),
          darkTheme: NdTheme.dark(),
          themeMode: _resolveThemeMode(store),
          home: DesktopShell(
            store: store,
            toasts: _toasts,
            onQuitRequested: _handleQuit,
          ),
        );
      },
    );
  }
}

class _EngineBootScreen extends StatelessWidget {
  const _EngineBootScreen({
    required this.booting,
    required this.error,
    required this.onRetry,
  });

  final bool booting;
  final String? error;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    return Scaffold(
      backgroundColor: p.windowBg,
      body: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 420),
          child: NdCard(
            padding: const EdgeInsets.all(24),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(
                  width: 52,
                  height: 52,
                  alignment: Alignment.center,
                  decoration: BoxDecoration(
                    color: p.accent.withValues(alpha: p.isDark ? 0.20 : 0.12),
                    borderRadius: BorderRadius.circular(13),
                    border: Border.all(
                      color: p.accent.withValues(alpha: 0.36),
                      width: 1,
                    ),
                  ),
                  child: NdIcon(NdIconData.network, size: 24, color: p.accent),
                ),
                const SizedBox(height: 14),
                Text(
                  'NodeDeck',
                  style: NdTextStyles.ui(
                    fontSize: 18,
                    fontWeight: FontWeight.w700,
                    color: p.textPrimary,
                  ),
                ),
                const SizedBox(height: 6),
                if (booting) ...[
                  Text(
                    'Starting local nodedeck-engine…',
                    style: NdTextStyles.ui(fontSize: 12.5, color: p.textSecondary),
                  ),
                  const SizedBox(height: 18),
                  SizedBox(
                    width: 22,
                    height: 22,
                    child: CircularProgressIndicator(
                      strokeWidth: 2.2,
                      valueColor: AlwaysStoppedAnimation<Color>(p.accent),
                    ),
                  ),
                ] else ...[
                  Text(
                    'Could not connect to nodedeck-engine',
                    style: NdTextStyles.ui(
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                      color: p.critical,
                    ),
                  ),
                  if (error != null && error!.isNotEmpty) ...[
                    const SizedBox(height: 8),
                    Container(
                      width: double.infinity,
                      padding: const EdgeInsets.all(10),
                      decoration: BoxDecoration(
                        color: p.windowBg,
                        borderRadius: NdRadii.controlBorder,
                        border: Border.all(color: p.divider, width: 1),
                      ),
                      child: SelectableText(
                        error!,
                        style: NdTextStyles.mono(fontSize: 11, color: p.textSecondary),
                      ),
                    ),
                  ],
                  const SizedBox(height: 16),
                  NdButton(
                    icon: NdIconData.refresh,
                    label: 'Retry Connection',
                    variant: NdButtonVariant.primary,
                    onPressed: onRetry,
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Built-in `--mock` in-memory transport for offline UI previews without a Rust binary.
class _DemoEngineTransport implements EngineTransport {
  final StreamController<EngineEvent> _events = StreamController<EngineEvent>.broadcast();

  Map<String, dynamic> _settings = <String, dynamic>{
    'language': 'en',
    'mesh_routing_mode': 'latency',
    'theme': 'system',
    'launch_at_login': false,
    'silent_start': false,
    'auto_start_host': true,
    'accepted_terms_version': NdAppStore.currentTermsVersion,
  };

  Map<String, dynamic> _buildState() => <String, dynamic>{
        'host_platform': Platform.operatingSystem,
        'settings': _settings,
        'account': <String, dynamic>{
          'logged_in': true,
          'username': 'demo',
          'display_name': 'Demo User',
          'device_name': 'MacBook-Pro',
          'virtual_ip': '10.144.0.10',
          'virtual_cidr': '10.144.0.10/24',
          'routing_mode': _settings['mesh_routing_mode'],
          'daemon_running': true,
          'peers': <Map<String, dynamic>>[
            <String, dynamic>{
              'hostname': 'gpu-lab-01',
              'ipv4': '10.144.0.21',
              'is_p2p': true,
              'tunnel_proto': 'udp',
              'latency_ms': 12.4,
            },
          ],
        },
        'local_host': <String, dynamic>{
          'available': true,
          'running': true,
          'encoder': 'auto',
          'port': 47989,
          'paired_clients_count': 2,
          'ssh_installed': true,
          'ssh_running': true,
          'mesh_running': true,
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
            'sunshine_reachable': true,
            'sunshine_paired': true,
            'is_p2p': true,
            'route_badge': 'P2P',
            'latency_ms': 12.4,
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
    if (path == '/api/state') return _buildState();
    if (path == '/api/settings' && body != null) {
      _settings = <String, dynamic>{..._settings, ...body};
      return <String, dynamic>{'ok': true, 'state': _buildState()};
    }
    if (path == '/api/local-host/display-privacy') {
      return const <String, dynamic>{
        'ok': true,
        'privacy_active': false,
        'virtual_display_active': false,
        'virtual_display_supported': true,
        'displays': <Map<String, dynamic>>[
          <String, dynamic>{
            'id': '1',
            'name': 'Built-in Retina Display',
            'width': 2560,
            'height': 1600,
            'is_primary': true,
            'is_builtin': true,
          },
        ],
      };
    }
    if (path == '/api/local-host/permissions') {
      return const <String, dynamic>{
        'ok': true,
        'platform': 'macos',
        'screen_recording': true,
        'accessibility': true,
        'all_granted': true,
      };
    }
    if (path == '/api/local-host/access-password') {
      return const <String, dynamic>{
        'ok': true,
        'password': 'demo-pass-42',
        'require_same_account_password': false,
        'authorized_count': 1,
      };
    }
    if (path == '/api/rooms') {
      return const <String, dynamic>{
        'ok': true,
        'logged_in': true,
        'rooms': <Map<String, dynamic>>[],
        'room_peers': <Map<String, dynamic>>[],
      };
    }
    if (path == '/api/mounts') {
      return const <String, dynamic>{'ok': true, 'mounts': <Map<String, dynamic>>[]};
    }
    return <String, dynamic>{'ok': true, 'state': _buildState()};
  }

  @override
  Stream<EngineEvent> events() => _events.stream;

  @override
  Future<void> dispose() async {
    await _events.close();
  }
}
