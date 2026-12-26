import 'dart:async';
import 'dart:io';
import 'dart:ui';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:nodedeck_client/nodedeck_client.dart';
import 'package:nodedeck_ui/nodedeck_ui.dart';

import 'core/engine_launcher.dart';
import 'shell/desktop_shell.dart';

void main(List<String> args) {
  WidgetsFlutterBinding.ensureInitialized();
  final useMock = args.contains('--mock') ||
      Platform.environment['NODEDECK_MOCK'] == '1';
  String? initialDeepLink;
  for (final arg in args) {
    final trimmed = arg.trim();
    if (trimmed.toLowerCase().startsWith('nodedeck://')) {
      initialDeepLink = trimmed;
      break;
    }
  }
  runApp(NodeDeckApp(useMock: useMock, initialDeepLink: initialDeepLink));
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
    this.initialDeepLink,
  });

  /// Optional pre-constructed transport (used in widget tests or headless previews).
  final EngineTransport? transport;

  /// Optional custom engine launcher (defaults to [DesktopEngineLauncher]).
  final DesktopEngineLauncher? launcher;

  /// When true and [transport] is null, runs with an in-memory demo transport.
  final bool useMock;

  /// Optional initial `nodedeck://` URI passed via CLI arguments on Windows/Linux.
  final String? initialDeepLink;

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
  final ValueNotifier<ThemeMode> _themeModeNotifier = ValueNotifier<ThemeMode>(ThemeMode.system);

  void _syncThemeModeFromStore() {
    final next = _resolveThemeMode(_store);
    if (_themeModeNotifier.value != next) {
      _themeModeNotifier.value = next;
    }
  }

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
    _store?.removeListener(_syncThemeModeFromStore);
    _store?.dispose();
    _themeModeNotifier.dispose();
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

  Future<void> _boot({String? engineUrl, String? engineToken}) async {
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
        final info = await _launcher.connectOrStart(
          engineUrl: engineUrl,
          engineToken: engineToken,
        );
        _connectionInfo = info;
        transport = HttpEngineTransport(
          baseUrl: info.baseUrl,
          uiToken: info.token,
        );
        _ownedTransport = transport;
      }

      final store = NdAppStore(transport);
      store.onAppQuit = _handleQuit;
      await store.initialize();
      if (!mounted) {
        store.dispose();
        return;
      }
      _store?.removeListener(_syncThemeModeFromStore);
      store.addListener(_syncThemeModeFromStore);
      _themeModeNotifier.value = _resolveThemeMode(store);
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
        if (_launcher.isMobilePlatform) {
          unawaited(SystemNavigator.pop());
        } else {
          exit(0);
        }
      }
    }));
  }

  Widget _wrapSystemUiOverlay(BuildContext context, Widget? child) {
    final brightness = Theme.of(context).brightness;
    final isDark = brightness == Brightness.dark;
    final style = SystemUiOverlayStyle(
      statusBarColor: Colors.transparent,
      systemNavigationBarColor: Colors.transparent,
      statusBarIconBrightness: isDark ? Brightness.light : Brightness.dark,
      statusBarBrightness: isDark ? Brightness.dark : Brightness.light,
      systemNavigationBarIconBrightness: isDark ? Brightness.light : Brightness.dark,
    );
    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: style,
      child: child ?? const SizedBox.shrink(),
    );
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
        builder: _wrapSystemUiOverlay,
        home: _EngineBootScreen(
          booting: _booting,
          error: _bootError,
          isMobile: _launcher.isMobilePlatform,
          onRetry: () => unawaited(_boot()),
          onConnectEndpoint: (url, token) =>
              unawaited(_boot(engineUrl: url, engineToken: token)),
        ),
      );
    }

    return ValueListenableBuilder<ThemeMode>(
      valueListenable: _themeModeNotifier,
      child: DesktopShell(
        store: store,
        toasts: _toasts,
        onQuitRequested: _handleQuit,
        initialDeepLink: widget.initialDeepLink,
      ),
      builder: (context, themeMode, home) {
        return MaterialApp(
          title: 'NodeDeck',
          debugShowCheckedModeBanner: false,
          theme: NdTheme.light(),
          darkTheme: NdTheme.dark(),
          themeMode: themeMode,
          builder: _wrapSystemUiOverlay,
          home: home,
        );
      },
    );
  }
}

class _EngineBootScreen extends StatefulWidget {
  const _EngineBootScreen({
    required this.booting,
    required this.error,
    required this.isMobile,
    required this.onRetry,
    required this.onConnectEndpoint,
  });

  final bool booting;
  final String? error;
  final bool isMobile;
  final VoidCallback onRetry;
  final void Function(String url, String token) onConnectEndpoint;

  @override
  State<_EngineBootScreen> createState() => _EngineBootScreenState();
}

class _EngineBootScreenState extends State<_EngineBootScreen> {
  final TextEditingController _urlCtrl = TextEditingController(
    text: 'http://127.0.0.1:47980',
  );
  final TextEditingController _tokenCtrl = TextEditingController();

  @override
  void dispose() {
    _urlCtrl.dispose();
    _tokenCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    return Scaffold(
      backgroundColor: p.windowBg,
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(20),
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
                    if (widget.booting) ...[
                      Text(
                        widget.isMobile
                            ? 'Connecting to NodeDeck engine bridge…'
                            : 'Starting local nodedeck-engine…',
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
                        widget.isMobile
                            ? 'Connect to NodeDeck Engine'
                            : 'Could not connect to nodedeck-engine',
                        style: NdTextStyles.ui(
                          fontSize: 13,
                          fontWeight: FontWeight.w600,
                          color: widget.isMobile ? p.textPrimary : p.critical,
                        ),
                      ),
                      if (widget.error != null && widget.error!.isNotEmpty) ...[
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
                            widget.error!,
                            style: NdTextStyles.mono(fontSize: 11, color: p.textSecondary),
                          ),
                        ),
                      ],
                      if (widget.isMobile) ...[
                        const SizedBox(height: 14),
                        TextField(
                          controller: _urlCtrl,
                          style: NdTextStyles.mono(fontSize: 12.5, color: p.textPrimary),
                          decoration: const InputDecoration(
                            labelText: 'Engine URL',
                            hintText: 'http://192.168.1.10:47980',
                          ),
                        ),
                        const SizedBox(height: 8),
                        TextField(
                          controller: _tokenCtrl,
                          obscureText: true,
                          style: NdTextStyles.mono(fontSize: 12.5, color: p.textPrimary),
                          decoration: const InputDecoration(
                            labelText: 'UI Token (optional)',
                            hintText: 'X-NodeDeck-UI-Token',
                          ),
                        ),
                        const SizedBox(height: 14),
                        Row(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            NdButton(
                              icon: NdIconData.refresh,
                              label: 'Retry',
                              variant: NdButtonVariant.secondary,
                              onPressed: widget.onRetry,
                            ),
                            const SizedBox(width: 8),
                            NdButton(
                              icon: NdIconData.link,
                              label: 'Connect',
                              variant: NdButtonVariant.primary,
                              onPressed: () => widget.onConnectEndpoint(
                                _urlCtrl.text.trim(),
                                _tokenCtrl.text.trim(),
                              ),
                            ),
                          ],
                        ),
                      ] else ...[
                        const SizedBox(height: 16),
                        NdButton(
                          icon: NdIconData.refresh,
                          label: 'Retry Connection',
                          variant: NdButtonVariant.primary,
                          onPressed: widget.onRetry,
                        ),
                      ],
                    ],
                  ],
                ),
              ),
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
          'current_version': kNdAppVersion,
          'latest_version': kNdAppVersion,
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
