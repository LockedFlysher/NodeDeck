import 'dart:async';
import 'dart:io' show Platform;
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show kIsWeb;
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:nodedeck_client/nodedeck_client.dart';
import 'package:nodedeck_ui/nodedeck_ui.dart';

import '../features/coop_rooms/coop_rooms_view.dart';
import '../features/file_transfer/file_transfer_view.dart';
import '../features/host_detail/host_detail_view.dart';
import '../features/mobile_controls/virtual_key_models.dart';
import '../features/modals/modals.dart';
import '../features/remote_assist/remote_assist_view.dart';
import '../features/session/stream_session_view.dart';
import '../features/session/stream_texture_controller.dart';
import '../features/settings/settings_view.dart';
import '../features/sidebar/sidebar_view.dart';
import '../features/terminal/pty_terminal_view.dart';
import 'mobile_shell.dart';

/// Main desktop workspace shell uniting [SidebarView], destination panes,
/// non-blocking [FileTransferOverlay], reactive modal orchestration,
/// global keyboard shortcuts, and [NdToastHost].
class DesktopShell extends StatefulWidget {
  const DesktopShell({
    super.key,
    required this.store,
    required this.toasts,
    this.onQuitRequested,
    this.streamTextureControllerFactory,
    this.initialDeepLink,
  });

  final NdAppStore store;
  final NdToastController toasts;
  final VoidCallback? onQuitRequested;
  final StreamTextureController Function()? streamTextureControllerFactory;
  final String? initialDeepLink;

  @override
  State<DesktopShell> createState() => _DesktopShellState();
}

class _DesktopShellState extends State<DesktopShell> {
  static const MethodChannel _deepLinkChannel = MethodChannel('com.nodedeck.app/deeplink');

  HostConfig? _fileTransferHost;
  HostConfig? _ptyTerminalHost;
  HostConfig? _activeStreamHost;
  StreamTextureController? _activeStreamController;
  String _activeStreamDisplayMode = 'primary';
  bool _openingStreamSession = false;
  bool _compactSidebarOpen = false;

  bool _showingAuthDialog = false;
  bool _showingRememberDialog = false;
  bool _showingConflictDialog = false;
  bool _showingAgreementDialog = false;
  bool _showingLanPairDialog = false;
  String? _showingLanPairRequestId;

  AppLifecycleListener? _lifecycleListener;
  Timer? _deepLinkPollTimer;
  bool _pollingDeepLinks = false;
  String? _lastDeepLinkUri;
  DateTime? _lastDeepLinkAt;

  @override
  void initState() {
    super.initState();
    final stateDir = widget.store.engineState.stateDir;
    if (stateDir.isNotEmpty) {
      VirtualKeyLayoutRegistry.configureStorageDir(stateDir);
    }
    widget.store.addListener(_onStoreChanged);
    widget.store.jankMonitor.start();
    _deepLinkChannel.setMethodCallHandler(_handleDeepLinkMethodCall);
    _lifecycleListener = AppLifecycleListener(
      onResume: () {
        if (mounted) {
          unawaited(_pollPendingDeepLinks());
        }
      },
    );
    if (kIsWeb || (!Platform.isIOS && !Platform.isAndroid)) {
      _deepLinkPollTimer = Timer.periodic(const Duration(seconds: 3), (_) {
        if (mounted) {
          unawaited(_pollPendingDeepLinks());
        }
      });
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _checkReactiveDialogs();
      final cliLink = widget.initialDeepLink?.trim();
      if (cliLink != null && cliLink.isNotEmpty) {
        _handleIncomingDeepLink(cliLink);
      }
      unawaited(_fetchInitialNativeDeepLink());
      unawaited(_pollPendingDeepLinks());
      if (!kIsWeb && Platform.isAndroid) {
        unawaited(_tryAutoStartAndroidMeshVpn());
      }
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  Future<void> _tryAutoStartAndroidMeshVpn() async {
    try {
      if (!widget.store.termsAccepted) return;
      if (!widget.store.engineState.account.loggedIn) return;
      const meshChannel = MethodChannel('com.nodedeck.app/mobile_mesh');
      final status = await meshChannel.invokeMethod<dynamic>('getStatus');
      if (status is Map && status['tunnelActive'] == true) return;
      final cfg = await widget.store.fetchMeshRuntimeConfig();
      if (cfg['configured'] != true) return;
      await meshChannel.invokeMethod<dynamic>(
        'startMesh',
        <String, Object>{
          'instanceName': (cfg['instance_name'] ?? 'nodedeck-mesh').toString(),
          'ipv4': (cfg['ipv4'] ?? '').toString(),
          'hostname': (cfg['hostname'] ?? '').toString(),
          'toml': (cfg['toml'] ?? '').toString(),
        },
      );
    } catch (_) {
      // Best-effort auto-start on Android boot; users can always toggle in Settings -> Account & Mesh.
    }
  }

  @override
  void didUpdateWidget(covariant DesktopShell oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.store != widget.store) {
      oldWidget.store.removeListener(_onStoreChanged);
      widget.store.addListener(_onStoreChanged);
      widget.store.jankMonitor.start();
    }
  }

  @override
  void dispose() {
    _deepLinkChannel.setMethodCallHandler(null);
    _deepLinkPollTimer?.cancel();
    _deepLinkPollTimer = null;
    _lifecycleListener?.dispose();
    _lifecycleListener = null;
    widget.store.removeListener(_onStoreChanged);
    _activeStreamController?.dispose();
    _activeStreamController = null;
    super.dispose();
  }

  Future<dynamic> _handleDeepLinkMethodCall(MethodCall call) async {
    if (call.method == 'onDeepLink') {
      final raw = _extractDeepLinkArgument(call.arguments);
      if (raw != null && raw.isNotEmpty) {
        _handleIncomingDeepLink(raw);
      }
      return true;
    }
    return null;
  }

  String? _extractDeepLinkArgument(dynamic arguments) {
    if (arguments is String) {
      final trimmed = arguments.trim();
      return trimmed.isNotEmpty ? trimmed : null;
    }
    if (arguments is Map) {
      final candidate = (arguments['url'] ?? arguments['uri'] ?? '').toString().trim();
      return candidate.isNotEmpty ? candidate : null;
    }
    return null;
  }

  Future<void> _fetchInitialNativeDeepLink() async {
    try {
      final raw = await _deepLinkChannel.invokeMethod<dynamic>('getInitialDeepLink');
      if (!mounted) return;
      final link = _extractDeepLinkArgument(raw);
      if (link != null && link.isNotEmpty) {
        _handleIncomingDeepLink(link);
      }
    } on MissingPluginException {
      // Native platform channel is optional on platforms/tests without native runner wiring.
    } on PlatformException {
      // Ignore transient platform channel errors on startup.
    } catch (_) {
      // Best-effort initial deep-link fetch.
    }
  }

  Future<void> _pollPendingDeepLinks() async {
    if (!mounted || _pollingDeepLinks) return;
    _pollingDeepLinks = true;
    try {
      final links = await widget.store.pollPendingDeepLinks();
      if (!mounted) return;
      for (final link in links) {
        _handleIncomingDeepLink(link);
      }
    } finally {
      _pollingDeepLinks = false;
    }
  }

  void _handleIncomingDeepLink(String rawUri) {
    if (!mounted) return;
    final trimmed = rawUri.trim();
    if (trimmed.isEmpty) return;

    final now = DateTime.now();
    if (_lastDeepLinkUri == trimmed &&
        _lastDeepLinkAt != null &&
        now.difference(_lastDeepLinkAt!) < const Duration(milliseconds: 1500)) {
      return;
    }

    final uri = Uri.tryParse(trimmed);
    if (uri == null || uri.scheme.toLowerCase() != 'nodedeck') {
      return;
    }

    final host = uri.host.toLowerCase();
    final segments = uri.pathSegments
        .map((s) => s.trim())
        .where((s) => s.isNotEmpty)
        .toList(growable: false);
    final action = host.isNotEmpty
        ? host
        : (segments.isNotEmpty ? segments.first.toLowerCase() : '');
    final tailSegments = host.isNotEmpty
        ? segments
        : (segments.length > 1 ? segments.sublist(1) : const <String>[]);

    if (action == 'lan-pair' || parseLanPairDeepLink(trimmed) != null) {
      _lastDeepLinkUri = trimmed;
      _lastDeepLinkAt = now;
      _openLanPairing(initialDeepLink: trimmed);
      return;
    }

    if (action == 'join' || action == 'room') {
      final queryCode = (uri.queryParameters['code'] ?? uri.queryParameters['room_code'] ?? '').trim();
      final pathCode = tailSegments.isNotEmpty ? tailSegments.first : '';
      final code = queryCode.isNotEmpty ? queryCode : pathCode;
      if (code.isEmpty) return;
      final server = (uri.queryParameters['server'] ?? uri.queryParameters['server_url'] ?? '').trim();
      final inviteValue = server.isNotEmpty ? trimmed : code.toUpperCase();
      _lastDeepLinkUri = trimmed;
      _lastDeepLinkAt = now;
      widget.store.setPendingJoinInvite(inviteValue);
      widget.store.selectDestination(NdDestination.rooms);
      return;
    }

    if (action == 'collab' || action == 'assist') {
      final queryCode =
          (uri.queryParameters['code'] ?? uri.queryParameters['invite_code'] ?? '').trim();
      final pathCode = tailSegments.isNotEmpty ? tailSegments.first : '';
      final code = queryCode.isNotEmpty ? queryCode : pathCode;
      if (code.isEmpty) return;
      final server = (uri.queryParameters['server'] ?? uri.queryParameters['server_url'] ?? '').trim();
      final collabValue = server.isNotEmpty ? trimmed : code.toUpperCase();
      _lastDeepLinkUri = trimmed;
      _lastDeepLinkAt = now;
      widget.store.setPendingCollabCode(collabValue);
      widget.store.selectDestination(NdDestination.assist);
    }
  }

  void _onStoreChanged() {
    if (!mounted) return;
    final stateDir = widget.store.engineState.stateDir;
    if (stateDir.isNotEmpty) {
      VirtualKeyLayoutRegistry.configureStorageDir(stateDir);
    }
    final dest = widget.store.activeDestination;
    final selId = widget.store.selectedHostId;
    final closePty = _ptyTerminalHost != null &&
        (dest != NdDestination.hosts || _ptyTerminalHost!.id != selId);
    final closeFt = _fileTransferHost != null &&
        (dest != NdDestination.hosts || _fileTransferHost!.id != selId);
    if (closePty || closeFt) {
      setState(() {
        if (closePty) _ptyTerminalHost = null;
        if (closeFt) _fileTransferHost = null;
      });
    }
    final notice = widget.store.consumeStreamExitNotice();
    if (notice != null) {
      final msg = notice.localizedMessage(widget.store.locale);
      if (msg.isNotEmpty) {
        widget.toasts.info(msg);
      }
    }
    if (widget.store.engineState.hasPendingDeeplink) {
      unawaited(_pollPendingDeepLinks());
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _checkReactiveDialogs();
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  void _checkReactiveDialogs() {
    if (!mounted) return;
    final store = widget.store;

    if (!store.termsAccepted && !_showingAgreementDialog) {
      _showingAgreementDialog = true;
      showUserAgreementDialog(
        context,
        store: store,
        toasts: widget.toasts,
        requireAcceptance: true,
        onDeclineQuit: widget.onQuitRequested,
      ).whenComplete(() {
        _showingAgreementDialog = false;
      });
      return;
    }

    final authHostId = store.pendingAuthHostId;
    if (authHostId != null && !_showingAuthDialog) {
      _showingAuthDialog = true;
      showHostAuthDialog(
        context,
        store: store,
        toasts: widget.toasts,
        hostId: authHostId,
      ).whenComplete(() {
        _showingAuthDialog = false;
      });
      return;
    }

    final rememberHostId = store.pendingRememberAuthHostId;
    if (rememberHostId != null && !_showingRememberDialog) {
      _showingRememberDialog = true;
      showRememberAuthDialog(
        context,
        store: store,
        toasts: widget.toasts,
        hostId: rememberHostId,
      ).whenComplete(() {
        _showingRememberDialog = false;
      });
      return;
    }

    final conflict = store.pendingStreamConflict;
    if (conflict != null && !_showingConflictDialog) {
      _showingConflictDialog = true;
      showStreamConflictDialog(
        context,
        store: store,
        toasts: widget.toasts,
        conflict: conflict,
        onConfirmTakeover: (c) async {
          HostConfig? targetHost;
          for (final h in store.engineState.hosts) {
            if (h.id == c.hostId) {
              targetHost = h;
              break;
            }
          }
          if (targetHost != null) {
            await openEmbeddedStreamSession(
              targetHost,
              forceTakeover: true,
              secondaryDisplay: c.secondaryDisplay,
              placement: c.placement,
            );
          } else {
            final res = await store.startStream(
              c.hostId,
              appTitle: c.appTitle,
              forceTakeover: true,
              secondaryDisplay: c.secondaryDisplay,
              placement: c.placement,
            );
            if (res.message.isNotEmpty) widget.toasts.ok(res.message);
          }
        },
      ).whenComplete(() {
        _showingConflictDialog = false;
      });
      return;
    }

    final pendingLan = store.pendingLanPairRequests;
    if (pendingLan.isNotEmpty && _showingLanPairRequestId == null) {
      final req = pendingLan.first;
      _showingLanPairRequestId = req.requestId;
      showIncomingLanPairDialog(
        context,
        store: store,
        toasts: widget.toasts,
        request: req,
      ).whenComplete(() {
        _showingLanPairRequestId = null;
        if (mounted) _checkReactiveDialogs();
      });
    }
  }

  void _openAddHost() {
    unawaited(
      showHostEditorDialog(
        context,
        store: widget.store,
        toasts: widget.toasts,
      ),
    );
  }

  void _openEditHost(HostConfig host) {
    unawaited(
      showHostEditorDialog(
        context,
        store: widget.store,
        toasts: widget.toasts,
        existing: host,
      ),
    );
  }

  void _openFileTransfer(HostConfig host) {
    if (widget.store.activeDestination != NdDestination.hosts ||
        widget.store.selectedHostId != host.id) {
      widget.store.selectHost(host.id);
    }
    setState(() {
      _fileTransferHost = host;
      _ptyTerminalHost = null;
      _compactSidebarOpen = false;
    });
  }

  void _closeFileTransfer() {
    if (_fileTransferHost == null) return;
    setState(() => _fileTransferHost = null);
  }

  void _openPtyTerminal(HostConfig host) {
    if (widget.store.activeDestination != NdDestination.hosts ||
        widget.store.selectedHostId != host.id) {
      widget.store.selectHost(host.id);
    }
    setState(() {
      _ptyTerminalHost = host;
      _fileTransferHost = null;
      _compactSidebarOpen = false;
    });
  }

  void _closePtyTerminal() {
    if (_ptyTerminalHost == null) return;
    setState(() => _ptyTerminalHost = null);
  }

  Future<void> _fallbackExternalStream(
    HostConfig host, {
    bool secondaryDisplay = false,
    String? placement,
  }) async {
    try {
      final res = secondaryDisplay
          ? await widget.store.startSecondaryDisplay(
              host.id,
              placement: placement ?? host.extendPlacement,
            )
          : await widget.store.startStream(host.id);
      if (res.message.isNotEmpty) {
        widget.toasts.ok(res.message);
      }
    } on EngineApiException catch (e) {
      if (e.isHostAuthRequired) {
        widget.store.setPendingAuthAction(
          () => _fallbackExternalStream(
            host,
            secondaryDisplay: secondaryDisplay,
            placement: placement,
          ),
        );
        return;
      }
      if (e.isHostStreamBusy || e.isLocalStreamActive) {
        return;
      }
      widget.toasts.err(e.message);
    } catch (e) {
      widget.toasts.err(e.toString());
    }
  }

  Future<void> openEmbeddedStreamSession(
    HostConfig host, {
    bool secondaryDisplay = false,
    String? placement,
    bool forceTakeover = false,
    String? overrideDisplayMode,
  }) async {
    if (_openingStreamSession) return;
    _openingStreamSession = true;

    StreamTextureController? controller;
    try {
      controller = (widget.streamTextureControllerFactory ??
          StreamTextureController.new)();
      StreamTextureSessionInfo? session;
      try {
        session = await controller.createSession();
      } on MissingPluginException {
        controller.dispose();
        controller = null;
        await _fallbackExternalStream(
          host,
          secondaryDisplay: secondaryDisplay,
          placement: placement,
        );
        return;
      } on PlatformException {
        controller.dispose();
        controller = null;
        await _fallbackExternalStream(
          host,
          secondaryDisplay: secondaryDisplay,
          placement: placement,
        );
        return;
      }

      if (session == null || !session.supported) {
        controller.dispose();
        controller = null;
        await _fallbackExternalStream(
          host,
          secondaryDisplay: secondaryDisplay,
          placement: placement,
        );
        return;
      }

      final prep = await widget.store.prepareTextureStream(
        host.id,
        forceTakeover: forceTakeover,
        secondaryDisplay: secondaryDisplay,
        placement: placement ?? (secondaryDisplay ? host.extendPlacement : null),
        displayMode: overrideDisplayMode,
        texturePort: session.port,
        textureToken: session.token,
      );

      if (!mounted) {
        await controller.destroySession();
        controller.dispose();
        unawaited(widget.store.teardownStream(hostId: host.id).catchError((_) {}));
        return;
      }

      if (prep.isEmbeddedTexture || prep.isNativeMobileTexture) {
        if (prep.isNativeMobileTexture) {
          try {
            await controller.startNativeMoonlight(prep.nativeLaunch!);
          } catch (_) {
            unawaited(widget.store.teardownStream(hostId: host.id).catchError((_) {}));
            rethrow;
          }
          if (!mounted) {
            await controller.destroySession();
            controller.dispose();
            unawaited(widget.store.teardownStream(hostId: host.id).catchError((_) {}));
            return;
          }
        }
        controller.seedMetadata(
          width: prep.width,
          height: prep.height,
          codec: prep.codec,
        );
        final previous = _activeStreamController;
        setState(() {
          _activeStreamHost = host;
          _activeStreamController = controller;
          _activeStreamDisplayMode = overrideDisplayMode ?? prep.displayMode;
          _fileTransferHost = null;
          _ptyTerminalHost = null;
          _compactSidebarOpen = false;
        });
        if (previous != null && previous != controller) {
          unawaited(previous.destroySession().whenComplete(previous.dispose));
        }
        controller = null;
        return;
      }

      // Clean fallback when engine returns mode: "external_window"
      await controller.destroySession();
      controller.dispose();
      controller = null;
      if (prep.message.isNotEmpty) {
        widget.toasts.ok(prep.message);
      }
    } on EngineApiException catch (e) {
      if (controller != null) {
        await controller.destroySession();
        controller.dispose();
        controller = null;
      }
      if (e.isHostAuthRequired) {
        widget.store.setPendingAuthAction(
          () => openEmbeddedStreamSession(
            host,
            forceTakeover: forceTakeover,
            secondaryDisplay: secondaryDisplay,
            placement: placement,
            overrideDisplayMode: overrideDisplayMode,
          ),
        );
        return;
      }
      if (e.isHostStreamBusy || e.isLocalStreamActive) {
        return;
      }
      if (e.statusCode == 404 ||
          e.statusCode == 405 ||
          e.code == 'NOT_FOUND' ||
          e.code == 'UNSUPPORTED') {
        await _fallbackExternalStream(
          host,
          secondaryDisplay: secondaryDisplay,
          placement: placement,
        );
        return;
      }
      widget.toasts.err(e.message);
    } catch (e) {
      if (controller != null) {
        await controller.destroySession();
        controller.dispose();
        controller = null;
      }
      widget.toasts.err(e.toString());
    } finally {
      _openingStreamSession = false;
    }
  }

  void _closeEmbeddedStreamSession() {
    final prev = _activeStreamController;
    setState(() {
      _activeStreamHost = null;
      _activeStreamController = null;
    });
    prev?.dispose();
  }

  void _openLanPairing({String? initialDeepLink}) {
    if (_showingLanPairDialog) return;
    _showingLanPairDialog = true;
    unawaited(
      showLanPairingDialog(
        context,
        store: widget.store,
        toasts: widget.toasts,
        initialDeepLink: initialDeepLink,
      ).whenComplete(() {
        _showingLanPairDialog = false;
      }),
    );
  }

  void _openPairPin(HostConfig host) {
    unawaited(
      showPairPinDialog(
        context,
        store: widget.store,
        toasts: widget.toasts,
        host: host,
      ),
    );
  }

  void _openAddForward(HostConfig host) {
    unawaited(
      showPortForwardDialog(
        context,
        store: widget.store,
        toasts: widget.toasts,
        host: host,
      ),
    );
  }

  void _openEncoderSettings(HostConfig host) {
    unawaited(
      showEncoderProfileDialog(
        context,
        store: widget.store,
        toasts: widget.toasts,
        host: host,
      ),
    );
  }

  void _openAddMount(HostConfig host) {
    unawaited(
      showMountEditorDialog(
        context,
        store: widget.store,
        toasts: widget.toasts,
        host: host,
      ),
    );
  }

  void _openUpdater() {
    final hasUpdate = widget.store.updateInfo?.hasUpdate ?? false;
    unawaited(
      showUpdateDialog(
        context,
        store: widget.store,
        toasts: widget.toasts,
        autoCheck: !hasUpdate,
      ),
    );
  }

  void _openAgreement() {
    if (_showingAgreementDialog) return;
    _showingAgreementDialog = true;
    showUserAgreementDialog(
      context,
      store: widget.store,
      toasts: widget.toasts,
      requireAcceptance: false,
    ).whenComplete(() {
      _showingAgreementDialog = false;
    });
  }

  Future<void> _probeAllShortcut() async {
    final l10n = widget.store.l10n;
    if (widget.store.isBusy('probeAll')) return;
    try {
      await widget.store.probeAll();
      widget.toasts.ok(l10n.t('已刷新全部设备状态', 'Refreshed all host statuses'));
    } catch (e) {
      widget.toasts.err(e is EngineApiException ? e.message : e.toString());
    }
  }

  bool _isTextInputFocused() {
    final ctx = FocusManager.instance.primaryFocus?.context;
    if (ctx == null) return false;
    return ctx.widget is EditableText || ctx.findAncestorWidgetOfExactType<EditableText>() != null;
  }

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    final store = widget.store;
    final isMobileClient = store.isMobileClient;
    final isAppleDesktop = !kIsWeb && Platform.isMacOS;

    return CallbackShortcuts(
      bindings: (isMobileClient || _ptyTerminalHost != null || _activeStreamHost != null)
          ? const <ShortcutActivator, VoidCallback>{}
          : <ShortcutActivator, VoidCallback>{
              SingleActivator(LogicalKeyboardKey.keyN, meta: isAppleDesktop, control: !isAppleDesktop): () {
                if (!_isTextInputFocused()) _openAddHost();
              },
              SingleActivator(LogicalKeyboardKey.keyR, meta: isAppleDesktop, control: !isAppleDesktop): () {
                if (!_isTextInputFocused()) unawaited(_probeAllShortcut());
              },
            },
      child: Focus(
        autofocus: !isMobileClient,
        child: Scaffold(
          backgroundColor: p.windowBg,
          body: ListenableBuilder(
            listenable: store,
            builder: (context, _) {
              final sidebar = SidebarView(
                store: store,
                toasts: widget.toasts,
                onAddHost: _openAddHost,
                onEditHost: _openEditHost,
                onOpenFileTransfer: _openFileTransfer,
                onOpenPtyTerminal: _openPtyTerminal,
                onOpenLanPairing: _openLanPairing,
                onPairPin: _openPairPin,
                onOpenEncoderSettings: _openEncoderSettings,
                onOpenUpdater: _openUpdater,
                onStartStream: openEmbeddedStreamSession,
              );

              final destination = switch (store.activeDestination) {
                NdDestination.hosts => HostDetailView(
                    store: store,
                    toasts: widget.toasts,
                    onAddHost: _openAddHost,
                    onEditHost: _openEditHost,
                    onOpenFileTransfer: _openFileTransfer,
                    onOpenPtyTerminal: _openPtyTerminal,
                    onPairPin: _openPairPin,
                    onAddForward: () {
                      final h = store.selectedHost;
                      if (h != null) _openAddForward(h);
                    },
                    onOpenEncoderSettings: _openEncoderSettings,
                    onAddMount: () {
                      final h = store.selectedHost;
                      if (h != null) _openAddMount(h);
                    },
                    onStartStream: openEmbeddedStreamSession,
                  ),
                NdDestination.rooms => CoopRoomsView(
                    store: store,
                    toasts: widget.toasts,
                  ),
                NdDestination.assist => RemoteAssistView(
                    store: store,
                    toasts: widget.toasts,
                  ),
                NdDestination.settings => SettingsView(
                    store: store,
                    toasts: widget.toasts,
                    onOpenUpdater: _openUpdater,
                    onOpenAgreement: _openAgreement,
                    onQuitRequested: widget.onQuitRequested,
                  ),
              };

              final stallAlert = store.activeStreamStall;
              final stallBanner = stallAlert != null
                  ? _StreamStallBanner(
                      alert: stallAlert,
                      store: store,
                      toasts: widget.toasts,
                    )
                  : null;

              return NdToastHost(
                controller: widget.toasts,
                topOffset: (_activeStreamHost != null)
                    ? 16.0
                    : (stallAlert != null ? 60.0 : 14.0),
                child: (_activeStreamHost != null && _activeStreamController != null)
                    ? StreamSessionView(
                        store: store,
                        toasts: widget.toasts,
                        host: _activeStreamHost!,
                        controller: _activeStreamController!,
                        initialDisplayMode: _activeStreamDisplayMode,
                        onDisconnect: _closeEmbeddedStreamSession,
                        onReconnect: () async {
                          final h = _activeStreamHost;
                          if (h == null || !mounted) return;
                          await openEmbeddedStreamSession(
                            h,
                            secondaryDisplay: false,
                            forceTakeover: true,
                            overrideDisplayMode: _activeStreamDisplayMode,
                          );
                        },
                        onReconnectAfterDisplaySwitch: (mode) async {
                          final h = _activeStreamHost;
                          if (h == null) return;
                          await Future<void>.delayed(
                            const Duration(milliseconds: 900),
                          );
                          if (!mounted || _activeStreamHost?.id != h.id) return;
                          await openEmbeddedStreamSession(
                            h,
                            secondaryDisplay: false,
                            forceTakeover: true,
                            overrideDisplayMode: mode,
                          );
                        },
                      )
                    : LayoutBuilder(
                  builder: (context, constraints) {
                    if (store.isMobileClient && constraints.maxWidth < 760.0) {
                      return MobileShell(
                        store: store,
                        toasts: widget.toasts,
                        fileTransferHost: _fileTransferHost,
                        ptyTerminalHost: _ptyTerminalHost,
                        onAddHost: _openAddHost,
                        onEditHost: _openEditHost,
                        onOpenFileTransfer: _openFileTransfer,
                        onCloseFileTransfer: _closeFileTransfer,
                        onOpenPtyTerminal: _openPtyTerminal,
                        onClosePtyTerminal: _closePtyTerminal,
                        onOpenLanPairing: _openLanPairing,
                        onPairPin: _openPairPin,
                        onAddForward: _openAddForward,
                        onOpenEncoderSettings: _openEncoderSettings,
                        onAddMount: _openAddMount,
                        onOpenUpdater: _openUpdater,
                        onOpenAgreement: _openAgreement,
                        onStartStream: openEmbeddedStreamSession,
                        onQuitRequested: widget.onQuitRequested,
                        stallBanner: stallBanner,
                      );
                    }

                    final isNarrowDesktop =
                        !store.isMobileClient && constraints.maxWidth < 760.0;
                    final detailContent = Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        if (isNarrowDesktop)
                          Container(
                            height: 38,
                            padding: const EdgeInsets.symmetric(horizontal: 10),
                            decoration: BoxDecoration(
                              color: p.sidebarBg,
                              border: Border(
                                bottom: BorderSide(color: p.divider, width: 1),
                              ),
                            ),
                            child: Row(
                              children: [
                                NdButton(
                                  icon: NdIconData.server,
                                  label: store.l10n.t('设备列表', 'Devices'),
                                  variant: NdButtonVariant.ghost,
                                  size: NdButtonSize.small,
                                  onPressed: () =>
                                      setState(() => _compactSidebarOpen = true),
                                ),
                              ],
                            ),
                          ),
                        if (stallBanner != null) stallBanner,
                        Expanded(child: destination),
                      ],
                    );

                    final detailWithOverlay = Stack(
                      fit: StackFit.expand,
                      children: [
                        detailContent,
                        if (_fileTransferHost != null)
                          Positioned.fill(
                            child: Padding(
                              padding: const EdgeInsets.all(14),
                              child: DecoratedBox(
                                decoration: BoxDecoration(
                                  color: p.modalBg,
                                  borderRadius: NdRadii.modalBorder,
                                  border: Border.all(color: p.border, width: 1),
                                  boxShadow: <BoxShadow>[
                                    BoxShadow(
                                      color: Colors.black.withValues(
                                        alpha: p.isDark ? 0.45 : 0.16,
                                      ),
                                      blurRadius: 24,
                                      offset: const Offset(0, 8),
                                    ),
                                  ],
                                ),
                                child: ClipRRect(
                                  borderRadius: NdRadii.modalBorder,
                                  child: FileTransferOverlay(
                                    store: store,
                                    toasts: widget.toasts,
                                    host: _fileTransferHost!,
                                    onClose: _closeFileTransfer,
                                  ),
                                ),
                              ),
                            ),
                          ),
                        if (_ptyTerminalHost != null)
                          Positioned.fill(
                            child: Padding(
                              padding: const EdgeInsets.all(14),
                              child: DecoratedBox(
                                decoration: BoxDecoration(
                                  color: p.cardBg,
                                  borderRadius: NdRadii.modalBorder,
                                  border: Border.all(
                                    color: p.border,
                                    width: 1,
                                  ),
                                  boxShadow: <BoxShadow>[
                                    BoxShadow(
                                      color: Colors.black.withValues(
                                        alpha: p.isDark ? 0.55 : 0.16,
                                      ),
                                      blurRadius: 24,
                                      offset: const Offset(0, 8),
                                    ),
                                  ],
                                ),
                                child: ClipRRect(
                                  borderRadius: NdRadii.modalBorder,
                                  child: PtyTerminalView(
                                    store: store,
                                    toasts: widget.toasts,
                                    host: _ptyTerminalHost!,
                                    onClose: _closePtyTerminal,
                                  ),
                                ),
                              ),
                            ),
                          ),
                      ],
                    );

                    final mediaPad = MediaQuery.paddingOf(context);
                    final isIos = !kIsWeb && Platform.isIOS;
                    final isMobileOs = !kIsWeb && (Platform.isIOS || Platform.isAndroid);
                    final topSafeInset = isIos
                        ? math.max(mediaPad.top, 24.0) + 14.0
                        : (isMobileOs ? mediaPad.top : 0.0);

                    final splitView = NdSplitView(
                      sidebar: isMobileOs
                          ? ColoredBox(
                              color: p.sidebarBg,
                              child: Padding(
                                padding: EdgeInsets.only(
                                  top: topSafeInset,
                                  left: mediaPad.left,
                                  bottom: mediaPad.bottom,
                                ),
                                child: sidebar,
                              ),
                            )
                          : sidebar,
                      detail: isMobileOs
                          ? ColoredBox(
                              color: p.windowBg,
                              child: Padding(
                                padding: EdgeInsets.only(
                                  top: topSafeInset,
                                  right: mediaPad.right,
                                  bottom: mediaPad.bottom,
                                ),
                                child: detailWithOverlay,
                              ),
                            )
                          : detailWithOverlay,
                      initialSidebarWidth: 296.0,
                      compactSidebarOpen: _compactSidebarOpen,
                      onCompactSidebarOpenChanged: (open) {
                        setState(() => _compactSidebarOpen = open);
                      },
                    );
                    if (store.isAndroidClient &&
                        (_fileTransferHost != null || _ptyTerminalHost != null)) {
                      return PopScope(
                        canPop: false,
                        onPopInvokedWithResult: (didPop, _) {
                          if (didPop) return;
                          if (_fileTransferHost != null) {
                            _closeFileTransfer();
                          } else if (_ptyTerminalHost != null) {
                            _closePtyTerminal();
                          }
                        },
                        child: splitView,
                      );
                    }
                    return splitView;
                  },
                ),
              );
            },
          ),
        ),
      ),
    );
  }
}

class _StreamStallBanner extends StatelessWidget {
  const _StreamStallBanner({
    required this.alert,
    required this.store,
    required this.toasts,
  });

  final StreamStallAlert alert;
  final NdAppStore store;
  final NdToastController toasts;

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    final l10n = store.l10n;
    final detailParts = <String>[
      if (alert.hostAlias.isNotEmpty) alert.hostAlias,
      if (alert.stallMs != null && alert.stallMs! > 0)
        '${(alert.stallMs! / 1000.0).toStringAsFixed(1)}s',
      if (alert.message.isNotEmpty) alert.message,
    ];

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 9),
      decoration: BoxDecoration(
        color: p.warning.withValues(alpha: p.isDark ? 0.18 : 0.12),
        border: Border(
          bottom: BorderSide(
            color: p.warning.withValues(alpha: p.isDark ? 0.45 : 0.32),
            width: 1,
          ),
        ),
      ),
      child: Wrap(
        spacing: 10,
        runSpacing: 8,
        crossAxisAlignment: WrapCrossAlignment.center,
        alignment: WrapAlignment.spaceBetween,
        children: [
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              NdIcon(NdIconData.warning, size: 15, color: p.warning),
              const SizedBox(width: 9),
              Flexible(
                child: Wrap(
                  spacing: 8,
                  runSpacing: 2,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Text(
                      l10n.streamStallBannerTitle,
                      style: NdTextStyles.ui(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w600,
                        color: p.textPrimary,
                      ),
                    ),
                    if (detailParts.isNotEmpty)
                      Text(
                        detailParts.join(' · '),
                        style: NdTextStyles.mono(
                          fontSize: 11.5,
                          color: p.textSecondary,
                        ),
                      ),
                  ],
                ),
              ),
            ],
          ),
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              NdAsyncButton(
                icon: NdIconData.refresh,
                label: l10n.reconnectNow,
                busyLabel: l10n.reconnectingStream,
                variant: NdButtonVariant.primary,
                size: NdButtonSize.small,
                onPressed: () async {
                  try {
                    final res = await store.reconnectStream(hostId: alert.hostId);
                    toasts.ok(
                      res.message.isNotEmpty ? res.message : l10n.streamReconnectStarted,
                    );
                  } catch (e) {
                    toasts.err(e is EngineApiException ? e.message : e.toString());
                  }
                },
              ),
              const SizedBox(width: 6),
              NdButton(
                label: l10n.close,
                variant: NdButtonVariant.ghost,
                size: NdButtonSize.small,
                onPressed: store.dismissStreamStall,
              ),
            ],
          ),
        ],
      ),
    );
  }
}
