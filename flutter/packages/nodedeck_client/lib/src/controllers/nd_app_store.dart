import 'dart:async';
import 'dart:convert';
import 'dart:io' show Platform;

import 'package:flutter/foundation.dart';

import '../diagnostics/ui_jank_monitor.dart';
import '../i18n/nd_l10n.dart';
import '../models/models.dart';
import '../transport/engine_transport.dart';

/// Top-level navigation destinations.
enum NdDestination { hosts, rooms, assist, settings }

/// Host detail sub-tabs.
enum NdHostTab { overview, remote, ops }

/// Settings sub-tabs.
enum NdSettingsTab { host, account, general }

/// Sidebar host list filters.
enum NdHostFilter { all, online, paired, gpu }

/// Pending stream takeover / local-stream conflict payload for confirmation UI.
@immutable
class StreamConflictInfo {
  const StreamConflictInfo({
    required this.hostId,
    required this.code,
    required this.message,
    this.appTitle,
    this.secondaryDisplay = false,
    this.placement,
  });

  final String hostId;
  final String code; // 'HOST_STREAM_BUSY' | 'LOCAL_STREAM_ACTIVE'
  final String message;
  final String? appTitle;
  final bool secondaryDisplay;
  final String? placement;

  bool get isRemoteBusy => code == 'HOST_STREAM_BUSY';
  bool get isLocalActive => code == 'LOCAL_STREAM_ACTIVE';
}

/// Central reactive store connecting the Flutter UI to `nodedeck-engine`.
class NdAppStore extends ChangeNotifier {
  NdAppStore(this.transport);

  final EngineTransport transport;

  static const String currentTermsVersion = '2026-01';

  EngineState _engineState = const EngineState();
  CoopRoomsPayload _roomsPayload = const CoopRoomsPayload();
  List<TransferTask> _transferTasks = const <TransferTask>[];
  DisplayPrivacyStatus? _displayPrivacy;
  LocalHostPermissions? _localPermissions;
  AccessPasswordState? _accessPassword;
  List<MountRule> _mounts = const <MountRule>[];
  List<VsCodeWorkspace> _vscodeWorkspaces = const <VsCodeWorkspace>[];
  UpdateInfo? _updateInfo;
  VoiceState _voiceState = const VoiceState();
  List<LanPeer> _lanPeers = const <LanPeer>[];
  List<IncomingLanPairRequest> _pendingLanPairRequests = const <IncomingLanPairRequest>[];
  String _lanLocalIp = '';
  String _lanLocalName = '';
  int _lanLocalPeerFsPort = 48025;
  StreamStallAlert? _activeStreamStall;
  RemoteMicStatus _remoteMicStatus = const RemoteMicStatus();
  final NdUiJankMonitor jankMonitor = NdUiJankMonitor();

  String? _selectedHostId;
  NdDestination _activeDestination = NdDestination.hosts;
  NdHostTab _activeHostTab = NdHostTab.overview;
  NdSettingsTab _activeSettingsTab = NdSettingsTab.host;
  NdHostFilter _hostFilter = NdHostFilter.all;
  String _searchQuery = '';
  final Set<String> _busyActions = <String>{};

  bool _isConnectingStream = false;
  bool _engineConnected = true;
  StreamConflictInfo? _pendingStreamConflict;
  String? _pendingAuthHostId;
  Future<void> Function()? _pendingAuthAction;
  String? _pendingRememberAuthHostId;
  String? _pendingJoinInvite;
  String? _pendingCollabCode;
  bool _termsAcceptedLocal = false;
  int _lastSeenNoticeId = 0;

  /// Optional host-shell callback invoked when `nodedeck-engine` broadcasts
  /// an `app_quit` SSE event (for example right before applying an in-app update).
  VoidCallback? onAppQuit;

  StreamSubscription<EngineEvent>? _eventSub;
  Timer? _stateRefreshDebounce;
  Timer? _heartbeatTimer;
  bool _disposed = false;

  // ---------------------------------------------------------------------------
  // State Getters
  // ---------------------------------------------------------------------------

  EngineState get engineState => _engineState;
  bool get engineConnected => _engineConnected;
  bool get hasPendingAuthAction => _pendingAuthAction != null;

  void setPendingAuthAction(Future<void> Function()? action) {
    _pendingAuthAction = action;
  }

  Future<void> runPendingAuthAction() async {
    final action = _pendingAuthAction;
    _pendingAuthAction = null;
    if (action != null) {
      await action();
    }
  }
  CoopRoomsPayload get roomsPayload => _roomsPayload;
  List<TransferTask> get transferTasks => _transferTasks;
  DisplayPrivacyStatus? get displayPrivacy => _displayPrivacy;
  LocalHostPermissions? get localPermissions => _localPermissions;
  AccessPasswordState? get accessPassword => _accessPassword;
  List<MountRule> get mounts => _mounts;
  List<VsCodeWorkspace> get vscodeWorkspaces => _vscodeWorkspaces;
  UpdateInfo? get updateInfo => _updateInfo ?? _engineState.update;
  VoiceState get voiceState => _voiceState;
  List<LanPeer> get lanPeers => _lanPeers;
  List<IncomingLanPairRequest> get pendingLanPairRequests => _pendingLanPairRequests;
  String get lanLocalIp => _lanLocalIp;
  String get lanLocalName => _lanLocalName;
  int get lanLocalPeerFsPort => _lanLocalPeerFsPort;
  StreamStallAlert? get activeStreamStall => _activeStreamStall;
  RemoteMicStatus get remoteMicStatus => _remoteMicStatus;

  bool get isIosClient =>
      (!kIsWeb && Platform.isIOS) ||
      _engineState.hostPlatform.toLowerCase() == 'ios';

  bool get isAndroidClient =>
      (!kIsWeb && Platform.isAndroid) ||
      _engineState.hostPlatform.toLowerCase() == 'android';

  bool get isMobileClient => isIosClient || isAndroidClient;

  String? get selectedHostId => _selectedHostId;
  NdDestination get activeDestination => _activeDestination;
  NdHostTab get activeHostTab => _activeHostTab;
  NdSettingsTab get activeSettingsTab =>
      (isMobileClient && _activeSettingsTab == NdSettingsTab.host)
          ? NdSettingsTab.account
          : _activeSettingsTab;
  NdHostFilter get hostFilter => _hostFilter;
  String get searchQuery => _searchQuery;
  Set<String> get busyActions => Set<String>.unmodifiable(_busyActions);
  bool isBusy(String actionKey) => _busyActions.contains(actionKey);

  bool get isConnectingStream => _isConnectingStream;
  StreamConflictInfo? get pendingStreamConflict => _pendingStreamConflict;
  String? get pendingAuthHostId => _pendingAuthHostId;
  String? get pendingRememberAuthHostId => _pendingRememberAuthHostId;
  String? get pendingJoinInvite => _pendingJoinInvite;
  String? get pendingCollabCode => _pendingCollabCode;
  bool get termsAccepted =>
      _termsAcceptedLocal || _engineState.settings.acceptedTermsVersion.isNotEmpty;

  NdLocale get locale => _engineState.settings.locale;
  NdL10n get l10n => NdL10n(locale);

  HostConfig? get selectedHost {
    final id = _selectedHostId;
    if (id == null) return null;
    for (final h in _engineState.hosts) {
      if (h.id == id) return h;
    }
    return null;
  }

  HostProbe? probeFor(String hostId) => _engineState.probes[hostId];

  HostCapabilities capabilitiesFor(HostConfig host) {
    return HostCapabilities.resolve(
      host: host,
      probe: _engineState.probes[host.id],
      localVirtualIp: _engineState.account.virtualIp,
      localHostPlatform: _engineState.hostPlatform,
      isMobileClient: isMobileClient,
    );
  }

  /// Strict host filtering and sorting matching `02_core_nav.js::sortedFilteredHosts`:
  /// `(isSelf || isOnline)` DESC -> `pinned` DESC -> `alias.toLowerCase()` ASC.
  List<HostConfig> get sortedFilteredHosts {
    final query = _searchQuery.trim().toLowerCase();
    final filtered = _engineState.hosts.where((h) {
      final p = _engineState.probes[h.id];
      final caps = capabilitiesFor(h);
      final isOnline = caps.isSelf || (p?.online ?? false);

      switch (_hostFilter) {
        case NdHostFilter.all:
          break;
        case NdHostFilter.online:
          if (!isOnline) return false;
        case NdHostFilter.paired:
          if (!(p?.sunshinePaired ?? false)) return false;
        case NdHostFilter.gpu:
          if ((p?.metrics?.gpus.isEmpty ?? true)) return false;
      }

      if (query.isNotEmpty) {
        final hay = '${h.alias} ${h.hostname} ${h.virtualIp} ${h.lanIp}'.toLowerCase();
        if (!hay.contains(query)) return false;
      }
      return true;
    }).toList();

    filtered.sort((a, b) {
      final ao = (capabilitiesFor(a).isSelf || (_engineState.probes[a.id]?.online ?? false)) ? 1 : 0;
      final bo = (capabilitiesFor(b).isSelf || (_engineState.probes[b.id]?.online ?? false)) ? 1 : 0;
      if (ao != bo) return bo.compareTo(ao);
      if (a.pinned != b.pinned) return a.pinned ? -1 : 1;
      return a.alias.toLowerCase().compareTo(b.alias.toLowerCase());
    });

    return filtered;
  }

  int get onlineHostCount => _engineState.hosts.where((h) {
        final p = _engineState.probes[h.id];
        return capabilitiesFor(h).isSelf || (p?.online ?? false);
      }).length;

  int get pairedHostCount =>
      _engineState.hosts.where((h) => _engineState.probes[h.id]?.sunshinePaired ?? false).length;

  int get gpuHostCount => _engineState.hosts
      .where((h) => (_engineState.probes[h.id]?.metrics?.gpus.isNotEmpty ?? false))
      .length;

  List<PortForwardRule> forwardsForHost(String hostId) =>
      _engineState.portForwards.where((r) => r.hostId == hostId).toList(growable: false);

  bool isForwardActive(String ruleId) => _engineState.activeForwardIds.contains(ruleId);

  List<MountRule> mountsForHost(String hostId) {
    String? hostAlias;
    for (final h in _engineState.hosts) {
      if (h.id == hostId) {
        hostAlias = h.alias.toLowerCase();
        break;
      }
    }
    return _mounts.where((m) {
      if (m.hostId.isNotEmpty && m.hostId == hostId) return true;
      if (hostAlias != null &&
          hostAlias.isNotEmpty &&
          m.hostAlias.isNotEmpty &&
          m.hostAlias.toLowerCase() == hostAlias) {
        return true;
      }
      return false;
    }).toList(growable: false);
  }

  /// Returns a newly observed [StreamExitNotice] once and advances the cursor.
  StreamExitNotice? consumeStreamExitNotice() {
    final notice = _engineState.lastStreamNotice;
    if (notice == null || notice.id <= _lastSeenNoticeId) return null;
    _lastSeenNoticeId = notice.id;
    return notice;
  }

  // ---------------------------------------------------------------------------
  // Lifecycle & Navigation Mutators
  // ---------------------------------------------------------------------------

  Future<void> initialize() async {
    _eventSub ??= transport.events().listen(_handleEngineEvent);
    _heartbeatTimer ??= Timer.periodic(const Duration(seconds: 10), (_) {
      if (_disposed) return;
      unawaited(refreshState(silent: true));
      unawaited(refreshLanPeers(silent: true));
    });
    await refreshState();
    // Seed initial notice cursor so stale pre-boot stream notices never flash as phantom toasts.
    _lastSeenNoticeId = _engineState.lastStreamNotice?.id ?? 0;
    unawaited(refreshLanPeers(silent: true));
    unawaited(refreshRooms(silent: true).catchError((Object _) => _roomsPayload));
  }

  void _scheduleSilentStateRefresh() {
    if (_disposed) return;
    _stateRefreshDebounce?.cancel();
    _stateRefreshDebounce = Timer(const Duration(milliseconds: 120), () {
      if (_disposed) return;
      unawaited(refreshState(silent: true));
    });
  }

  void _handleEngineEvent(EngineEvent event) {
    if (_disposed) return;
    final eventType = event.type == 'message' && event.data['type'] is String
        ? (event.data['type'] as String)
        : event.type;
    switch (eventType) {
      case 'transport_status':
        final nextConn = event.data['connected'] == true;
        if (_engineConnected != nextConn) {
          _engineConnected = nextConn;
          _notify();
        }
      case 'state':
      case 'state_changed':
        if (event.data.containsKey('hosts') || event.data.containsKey('state')) {
          final raw = event.data['state'] is Map<String, dynamic>
              ? event.data['state'] as Map<String, dynamic>
              : event.data;
          _applyStateJson(raw);
        } else {
          _scheduleSilentStateRefresh();
        }
      case 'lan_pair_request':
        _ingestLanPairRequestEvent(event.data);
      case 'stream_stall':
        _activeStreamStall = StreamStallAlert.fromJson(event.data);
        _notify();
      case 'stream_recovered':
        if (_activeStreamStall != null) {
          _activeStreamStall = null;
          _notify();
        }
      case 'stream_notice':
        _scheduleSilentStateRefresh();
      case 'transfer_progress':
        final rawSnap = event.data['data'] is Map
            ? (event.data['data'] as Map<dynamic, dynamic>)
                .map((k, v) => MapEntry(k.toString(), v))
            : event.data;
        if (rawSnap.containsKey('id')) {
          final updated = TransferTask.fromJson(rawSnap);
          final next = List<TransferTask>.from(_transferTasks);
          final idx = next.indexWhere((t) => t.id == updated.id);
          if (idx >= 0) {
            next[idx] = updated;
          } else {
            next.insert(0, updated);
          }
          _transferTasks = next;
          _notify();
        } else {
          unawaited(refreshTransfers());
        }
      case 'transfers':
      case 'transfer':
        if (event.data['tasks'] is List) {
          _transferTasks = (event.data['tasks'] as List<dynamic>)
              .whereType<Map<dynamic, dynamic>>()
              .map((m) => TransferTask.fromJson(m.map((k, v) => MapEntry(k.toString(), v))))
              .toList(growable: false);
          _notify();
        } else {
          unawaited(refreshTransfers());
        }
      case 'rooms':
        if (_activeDestination == NdDestination.rooms || _activeDestination == NdDestination.assist) {
          unawaited(refreshRooms(silent: true));
        }
      case 'update_progress':
        final updRaw = event.data['data'] is Map<String, dynamic>
            ? event.data['data'] as Map<String, dynamic>
            : event.data;
        if (updRaw.containsKey('state') || updRaw.containsKey('bytes_received')) {
          _updateInfo = UpdateInfo.fromJson(updRaw);
          _notify();
        }
      case 'app_quit':
        onAppQuit?.call();
      case 'poll_tick':
        unawaited(refreshState(silent: true));
        unawaited(refreshLanPeers(silent: true));
        if (_activeDestination == NdDestination.rooms || _activeDestination == NdDestination.assist) {
          unawaited(refreshRooms(silent: true));
        }
      default:
        break;
    }
  }

  void _ingestLanPairRequestEvent(Map<String, dynamic> payload) {
    Map<String, dynamic>? reqMap;
    final direct = payload['request'];
    if (direct is Map) {
      reqMap = direct.map((k, v) => MapEntry(k.toString(), v));
    } else {
      final nestedData = payload['data'];
      if (nestedData is Map && nestedData['request'] is Map) {
        reqMap = (nestedData['request'] as Map<dynamic, dynamic>)
            .map((k, v) => MapEntry(k.toString(), v));
      }
    }
    if (reqMap == null) {
      unawaited(refreshLanPeers(silent: true));
      return;
    }
    final req = IncomingLanPairRequest.fromJson(reqMap);
    if (req.requestId.isEmpty) return;
    final next = _pendingLanPairRequests
        .where((existing) => existing.requestId != req.requestId)
        .toList(growable: true)
      ..add(req);
    _pendingLanPairRequests = List<IncomingLanPairRequest>.unmodifiable(next);
    _notify();
  }

  void selectDestination(NdDestination destination, {NdSettingsTab? settingsTab}) {
    _activeDestination = destination;
    if (settingsTab != null) {
      _activeSettingsTab = settingsTab;
    }
    _notify();
  }

  void selectSettingsTab(NdSettingsTab tab) {
    if (_activeSettingsTab == tab) return;
    _activeSettingsTab = tab;
    _notify();
  }

  void selectHost(String? hostId) {
    _activeDestination = NdDestination.hosts;
    _selectedHostId = hostId;
    if (hostId != null) {
      final host = selectedHost;
      if (host != null) {
        final caps = capabilitiesFor(host);
        if (!caps.supportsSsh && _activeHostTab == NdHostTab.ops) {
          _activeHostTab =
              caps.supportsRemoteDesktop ? NdHostTab.remote : NdHostTab.overview;
        } else if (!caps.supportsRemoteDesktop && _activeHostTab == NdHostTab.remote) {
          _activeHostTab = NdHostTab.overview;
        }
      }
    }
    _notify();
  }

  void selectHostTab(NdHostTab tab) {
    if (_activeHostTab == tab) return;
    _activeHostTab = tab;
    _notify();
  }

  void setHostFilter(NdHostFilter filter) {
    if (_hostFilter == filter) return;
    _hostFilter = filter;
    _notify();
  }

  void setSearchQuery(String query) {
    if (_searchQuery == query) return;
    _searchQuery = query;
    _notify();
  }

  void clearPendingStreamConflict() {
    if (_pendingStreamConflict == null) return;
    _pendingStreamConflict = null;
    _notify();
  }

  void clearPendingAuthHost() {
    if (_pendingAuthHostId == null) return;
    _pendingAuthHostId = null;
    _notify();
  }

  void clearPendingRememberAuth() {
    if (_pendingRememberAuthHostId == null) return;
    _pendingRememberAuthHostId = null;
    _notify();
  }

  void setPendingJoinInvite(String? invite) {
    final cleaned = invite?.trim();
    final next = (cleaned != null && cleaned.isNotEmpty) ? cleaned : null;
    if (_pendingJoinInvite == next) return;
    _pendingJoinInvite = next;
    _notify();
  }

  void clearPendingJoinInvite() {
    if (_pendingJoinInvite == null) return;
    _pendingJoinInvite = null;
    _notify();
  }

  void setPendingCollabCode(String? code) {
    final cleaned = code?.trim();
    final next = (cleaned != null && cleaned.isNotEmpty) ? cleaned : null;
    if (_pendingCollabCode == next) return;
    _pendingCollabCode = next;
    _notify();
  }

  void clearPendingCollabCode() {
    if (_pendingCollabCode == null) return;
    _pendingCollabCode = null;
    _notify();
  }

  void dismissStreamStall() {
    if (_activeStreamStall == null) return;
    _activeStreamStall = null;
    _notify();
  }

  // ---------------------------------------------------------------------------
  // Internal Action & State Helpers
  // ---------------------------------------------------------------------------

  Future<T> _runBusy<T>(String key, Future<T> Function() fn) async {
    _busyActions.add(key);
    _notify();
    try {
      return await fn();
    } finally {
      _busyActions.remove(key);
      _notify();
    }
  }

  void _applyStateJson(Map<String, dynamic> json) {
    _engineState = EngineState.fromJson(json);
    _updateInfo = _engineState.update;
    if (_engineState.settings.acceptedTermsVersion.isNotEmpty) {
      _termsAcceptedLocal = true;
    }
    if (_selectedHostId == null || !_engineState.hosts.any((h) => h.id == _selectedHostId)) {
      final items = sortedFilteredHosts;
      _selectedHostId = items.isNotEmpty
          ? items.first.id
          : (_engineState.hosts.isNotEmpty ? _engineState.hosts.first.id : null);
    }
    _notify();
  }

  void _applyStateFromResponse(Map<String, dynamic> res) {
    final st = res['state'];
    if (st is Map) {
      _applyStateJson(st.map((k, v) => MapEntry(k.toString(), v)));
    }
  }

  void _applyTasksFromResponse(Map<String, dynamic> res) {
    final tasks = res['tasks'];
    if (tasks is List) {
      _transferTasks = tasks
          .whereType<Map<dynamic, dynamic>>()
          .map((m) => TransferTask.fromJson(m.map((k, v) => MapEntry(k.toString(), v))))
          .toList(growable: false);
      _notify();
    }
  }

  void _notify() {
    if (!_disposed) {
      notifyListeners();
    }
  }

  // ---------------------------------------------------------------------------
  // Core State & Host Actions
  // ---------------------------------------------------------------------------

  Future<EngineState> refreshState({bool silent = false}) async {
    Future<EngineState> run() async {
      final res = await transport.call('GET', '/api/state');
      _applyStateJson(res);
      return _engineState;
    }

    if (silent) {
      try {
        return await run();
      } catch (_) {
        return _engineState;
      }
    }
    return _runBusy('refreshState', run);
  }

  Future<HostProbe?> probeHost(String hostId) {
    return _runBusy('probe:$hostId', () async {
      final res = await transport.call('POST', '/api/probe', <String, dynamic>{'host_id': hostId});
      _applyStateFromResponse(res);
      final p = res['probe'];
      if (p is Map) {
        return HostProbe.fromJson(p.map((k, v) => MapEntry(k.toString(), v)));
      }
      return _engineState.probes[hostId];
    });
  }

  Future<void> probeAll() {
    return _runBusy('probeAll', () async {
      final res = await transport.call('POST', '/api/probe_all');
      _applyStateFromResponse(res);
    });
  }

  Future<HostConfig> upsertHost(HostConfig host, {bool writeSshConfig = true}) {
    return _runBusy('upsertHost', () async {
      final res = await transport.call('POST', '/api/hosts/upsert', <String, dynamic>{
        'host': host.toJson(),
        'write_ssh_config': writeSshConfig,
      });
      _applyStateFromResponse(res);
      final saved = res['host'] is Map
          ? HostConfig.fromJson(
              (res['host'] as Map<dynamic, dynamic>).map((k, v) => MapEntry(k.toString(), v)),
            )
          : host;
      _selectedHostId = saved.id;
      _notify();
      return saved;
    });
  }

  Future<bool> deleteHost(String hostId) {
    return _runBusy('deleteHost:$hostId', () async {
      final res = await transport.call('POST', '/api/hosts/delete', <String, dynamic>{'host_id': hostId});
      _applyStateFromResponse(res);
      return res['cloud_deleted'] == true;
    });
  }

  Future<void> togglePin(String hostId) {
    return _runBusy('pin:$hostId', () async {
      final res = await transport.call('POST', '/api/hosts/pin', <String, dynamic>{'host_id': hostId});
      _applyStateFromResponse(res);
    });
  }

  Future<void> updateHostPrefs(
    String hostId, {
    String? resolution,
    int? fps,
    String? codec,
    String? hwaccel,
    bool? autoBitrate,
    int? customBitrateKbps,
    bool? clipboardSync,
    bool? privacyScreen,
    bool? virtualDisplay,
    bool? matchClientAspect,
    String? extendPlacement,
  }) {
    return _runBusy('prefs:$hostId', () async {
      final body = <String, dynamic>{
        'host_id': hostId,
        if (resolution != null) 'resolution': resolution,
        if (fps != null) 'fps': fps,
        if (codec != null) 'codec': codec,
        if (hwaccel != null) 'hwaccel': hwaccel,
        if (autoBitrate != null) 'auto_bitrate': autoBitrate,
        if (customBitrateKbps != null) 'custom_bitrate_kbps': customBitrateKbps,
        if (clipboardSync != null) 'clipboard_sync': clipboardSync,
        if (privacyScreen != null) 'privacy_screen': privacyScreen,
        if (virtualDisplay != null) 'virtual_display': virtualDisplay,
        if (matchClientAspect != null) 'match_client_aspect': matchClientAspect,
        if (extendPlacement != null) 'extend_placement': extendPlacement,
      };
      final res = await transport.call('POST', '/api/hosts/prefs', body);
      _applyStateFromResponse(res);
    });
  }

  Future<Map<String, dynamic>> authorizeHost(
    String hostId,
    String password, {
    bool remember = true,
  }) {
    return _runBusy('authorize:$hostId', () async {
      final res = await transport.call('POST', '/api/hosts/authorize', <String, dynamic>{
        'host_id': hostId,
        'password': password,
        'remember': remember,
      });
      if (_pendingAuthHostId == hostId) {
        _pendingAuthHostId = null;
      }
      _notify();
      return res;
    });
  }

  Future<bool> rememberHostAuth(String hostId) {
    return _runBusy('rememberAuth:$hostId', () async {
      final res = await transport.call('POST', '/api/hosts/remember-auth', <String, dynamic>{
        'host_id': hostId,
      });
      if (_pendingRememberAuthHostId == hostId) {
        _pendingRememberAuthHostId = null;
      }
      _notify();
      return res['promoted'] == true;
    });
  }

  Future<void> revokeHostSession(String hostId) {
    return _runBusy('revokeSession:$hostId', () async {
      await transport.call('POST', '/api/hosts/revoke-session', <String, dynamic>{
        'host_id': hostId,
      });
      if (_pendingRememberAuthHostId == hostId) {
        _pendingRememberAuthHostId = null;
        _notify();
      }
    });
  }

  Future<String> wakeHost(String hostId) {
    return _runBusy('wake:$hostId', () async {
      final res = await transport.call('POST', '/api/host/wake', <String, dynamic>{'host_id': hostId});
      _applyStateFromResponse(res);
      return (res['message'] ?? '').toString();
    });
  }

  // ---------------------------------------------------------------------------
  // Remote Desktop Streaming, Pairing & Display Privacy
  // ---------------------------------------------------------------------------

  Future<StreamLaunchResult> startStream(
    String hostId, {
    String? appTitle,
    bool forceTakeover = false,
    bool secondaryDisplay = false,
    String? placement,
  }) async {
    _isConnectingStream = true;
    _notify();
    try {
      final res = await transport.call('POST', '/api/stream/start', <String, dynamic>{
        'host_id': hostId,
        if (appTitle != null) 'app_title': appTitle,
        'force_takeover': forceTakeover,
        'secondary_display': secondaryDisplay,
        if (placement != null) 'placement': placement,
      });
      final result = StreamLaunchResult.fromJson(res);
      _pendingStreamConflict = null;
      if (result.promptRemember) {
        _pendingRememberAuthHostId = hostId;
      }
      _notify();
      return result;
    } on EngineApiException catch (e) {
      if (e.isHostAuthRequired) {
        _pendingAuthHostId = hostId;
        _notify();
      } else if (e.isHostStreamBusy || e.isLocalStreamActive) {
        _pendingStreamConflict = StreamConflictInfo(
          hostId: hostId,
          code: e.code,
          message: e.message,
          appTitle: appTitle,
          secondaryDisplay: secondaryDisplay,
          placement: placement,
        );
        _notify();
      }
      rethrow;
    } finally {
      _isConnectingStream = false;
      _notify();
    }
  }

  Future<StreamLaunchResult> startSecondaryDisplay(
    String hostId, {
    String placement = 'right',
    bool forceTakeover = false,
  }) {
    return startStream(
      hostId,
      secondaryDisplay: true,
      placement: placement,
      forceTakeover: forceTakeover,
    );
  }

  Future<void> stopStream() {
    return _runBusy('stopStream', () async {
      await transport.call('POST', '/api/stream/stop');
      _pendingStreamConflict = null;
      _activeStreamStall = null;
      _remoteMicStatus = const RemoteMicStatus();
      _notify();
    });
  }

  Future<StreamPrepareResult> prepareTextureStream(
    String hostId, {
    String? appTitle,
    bool forceTakeover = false,
    bool secondaryDisplay = false,
    String? placement,
    String? displayMode,
    required int texturePort,
    required String textureToken,
  }) async {
    _isConnectingStream = true;
    _notify();
    try {
      final res = await transport.call('POST', '/api/stream/prepare', <String, dynamic>{
        'host_id': hostId,
        if (appTitle != null) 'app_title': appTitle,
        'force_takeover': forceTakeover,
        'secondary_display': secondaryDisplay,
        if (placement != null) 'placement': placement,
        if (displayMode != null && displayMode.isNotEmpty) 'display_mode': displayMode,
        'texture_port': texturePort,
        'texture_token': textureToken,
      });
      final result = StreamPrepareResult.fromJson(res);
      _pendingStreamConflict = null;
      if (result.promptRemember) {
        _pendingRememberAuthHostId = hostId;
      }
      _notify();
      return result;
    } on EngineApiException catch (e) {
      if (e.isHostAuthRequired) {
        _pendingAuthHostId = hostId;
        _notify();
      } else if (e.isHostStreamBusy || e.isLocalStreamActive) {
        _pendingStreamConflict = StreamConflictInfo(
          hostId: hostId,
          code: e.code,
          message: e.message,
          appTitle: appTitle,
          secondaryDisplay: secondaryDisplay,
          placement: placement,
        );
        _notify();
      }
      rethrow;
    } finally {
      _isConnectingStream = false;
      _notify();
    }
  }

  Future<void> teardownStream({String? hostId}) {
    return _runBusy('teardownStream', () async {
      await transport.call('POST', '/api/stream/teardown', <String, dynamic>{
        if (hostId != null && hostId.isNotEmpty) 'host_id': hostId,
      });
      _pendingStreamConflict = null;
      _activeStreamStall = null;
      _remoteMicStatus = const RemoteMicStatus();
      _notify();
    });
  }

  Future<DisplayPrivacyStatus> fetchHostDisplays(String hostId) async {
    final res = await transport.call(
      'GET',
      '/api/hosts/displays?host_id=${Uri.encodeQueryComponent(hostId)}',
    );
    return DisplayPrivacyStatus.fromJson(res);
  }

  Future<DisplayPrivacyStatus> switchStreamDisplay(
    String hostId, {
    required String mode,
    String? displayId,
    int? width,
    int? height,
    int? fps,
  }) {
    return _runBusy('switchDisplay:$hostId', () async {
      final res = await transport.call('POST', '/api/stream/switch-display', <String, dynamic>{
        'host_id': hostId,
        'mode': mode,
        if (displayId != null && displayId.isNotEmpty) 'display_id': displayId,
        if (width != null) 'width': width,
        if (height != null) 'height': height,
        if (fps != null) 'fps': fps,
      });
      _applyStateFromResponse(res);
      return DisplayPrivacyStatus.fromJson(res);
    });
  }

  Future<RemoteMicStatus> startRemoteMic(String hostId) {
    return _runBusy('remoteMic:$hostId', () async {
      final res = await transport.call('POST', '/api/stream/mic/start', <String, dynamic>{
        'host_id': hostId,
      });
      _remoteMicStatus = RemoteMicStatus.fromJson(res);
      if (!_remoteMicStatus.active && res['ok'] != false && !res.containsKey('active')) {
        _remoteMicStatus = RemoteMicStatus(
          ok: true,
          active: true,
          hostId: hostId,
          message: _remoteMicStatus.message,
        );
      }
      _notify();
      return _remoteMicStatus;
    });
  }

  Future<RemoteMicStatus> stopRemoteMic() {
    return _runBusy('remoteMic:stop', () async {
      final res = await transport.call('POST', '/api/stream/mic/stop');
      final parsed = RemoteMicStatus.fromJson(res);
      _remoteMicStatus = RemoteMicStatus(
        ok: parsed.ok,
        active: false,
        hostId: parsed.hostId,
        hostAlias: parsed.hostAlias,
        message: parsed.message,
      );
      _notify();
      return _remoteMicStatus;
    });
  }

  Future<RemoteMicStatus> refreshRemoteMicStatus() async {
    try {
      final res = await transport.call('GET', '/api/stream/mic/status');
      _remoteMicStatus = RemoteMicStatus.fromJson(res);
      _notify();
      return _remoteMicStatus;
    } catch (_) {
      return _remoteMicStatus;
    }
  }

  Future<StreamLaunchResult> reconnectStream({String? hostId}) {
    final effectiveHostId = (hostId != null && hostId.isNotEmpty)
        ? hostId
        : (_activeStreamStall?.hostId ?? '');
    return _runBusy('reconnectStream', () async {
      final res = await transport.call('POST', '/api/stream/reconnect', <String, dynamic>{
        if (effectiveHostId.isNotEmpty) 'host_id': effectiveHostId,
      });
      _activeStreamStall = null;
      _notify();
      return StreamLaunchResult.fromJson(res);
    });
  }

  Future<String> lockLocalScreen() {
    return _runBusy('lockLocalScreen', () async {
      final res = await transport.call('POST', '/api/local-host/lock-screen');
      final msg = (res['message'] ?? '').toString();
      if (msg.isNotEmpty) return msg;
      final method = (res['method'] ?? '').toString();
      return method.isNotEmpty ? method : '';
    });
  }

  Future<String> lockRemoteScreen(String hostId) {
    return _runBusy('lockRemoteScreen:$hostId', () async {
      final res = await transport.call('POST', '/api/hosts/lock-screen', <String, dynamic>{
        'host_id': hostId,
      });
      final msg = (res['message'] ?? '').toString();
      if (msg.isNotEmpty) return msg;
      final method = (res['method'] ?? '').toString();
      return method.isNotEmpty ? method : '';
    });
  }

  final Set<String> _dismissedRemoteUpdatePromptHostIds = <String>{};

  /// Target version that online desktop hosts are expected to match.
  String get expectedHostVersion {
    final latest = updateInfo?.latestVersion.trim() ?? '';
    if (latest.isNotEmpty && isVersionOlderThan(kNdAppVersion, latest)) {
      return latest;
    }
    return kNdAppVersion;
  }

  bool shouldPromptRemoteUpdateFor(HostConfig host) {
    if (_dismissedRemoteUpdatePromptHostIds.contains(host.id)) return false;
    final caps = capabilitiesFor(host);
    if (caps.isSelf || caps.isMobile) return false;
    final probe = probeFor(host.id);
    if (probe == null || !probe.online || probe.agentVersion.isEmpty) {
      return false;
    }
    return probe.isBehindVersion(expectedHostVersion);
  }

  void dismissRemoteUpdatePrompt(String hostId) {
    _dismissedRemoteUpdatePromptHostIds.add(hostId);
  }

  UpdateInfo _parseHostUpdateResponse(Map<String, dynamic> res) {
    final updRaw = res['update'];
    final map = updRaw is Map
        ? Map<String, dynamic>.from(updRaw)
        : Map<String, dynamic>.from(res);
    return UpdateInfo.fromJson(map);
  }

  Future<UpdateInfo> getHostUpdateStatus(String hostId) async {
    final res = await transport.call(
      'GET',
      '/api/hosts/update/status?host_id=${Uri.encodeQueryComponent(hostId)}',
    );
    return _parseHostUpdateResponse(res);
  }

  Future<UpdateInfo> checkHostUpdate(String hostId) async {
    final res = await transport.call(
      'POST',
      '/api/hosts/update/check',
      <String, dynamic>{'host_id': hostId},
    );
    return _parseHostUpdateResponse(res);
  }

  Future<UpdateInfo> installHostUpdate(String hostId) async {
    final res = await transport.call(
      'POST',
      '/api/hosts/update/install',
      <String, dynamic>{'host_id': hostId},
    );
    return _parseHostUpdateResponse(res);
  }

  Future<UpdateInfo> cancelHostUpdate(String hostId) async {
    final res = await transport.call(
      'POST',
      '/api/hosts/update/cancel',
      <String, dynamic>{'host_id': hostId},
    );
    return _parseHostUpdateResponse(res);
  }

  Future<Map<String, dynamic>> pushHostClipboard(String hostId, String text) {
    return _runBusy('pushClipboard:$hostId', () async {
      final res = await transport.call('POST', '/api/hosts/clipboard', <String, dynamic>{
        'host_id': hostId,
        'text': text,
      });
      return res;
    });
  }

  Future<DiagnosticsExportResult> exportDiagnostics() {
    return _runBusy('exportDiagnostics', () async {
      final res = await transport.call('POST', '/api/diagnostics/export');
      return DiagnosticsExportResult.fromJson(res);
    });
  }

  Future<Map<String, dynamic>> pairWithPin(String hostId, String pin) {
    return _runBusy('pair:$hostId', () async {
      final res = await transport.call('POST', '/api/hosts/pair-pin', <String, dynamic>{
        'host_id': hostId,
        'pin': pin,
      });
      _applyStateFromResponse(res);
      return res;
    });
  }

  Future<DisplayPrivacyStatus> toggleRemotePrivacy(String hostId, bool enabled) {
    return _runBusy('remotePrivacy:$hostId', () async {
      final res = await transport.call('POST', '/api/hosts/privacy', <String, dynamic>{
        'host_id': hostId,
        'enabled': enabled,
      });
      _applyStateFromResponse(res);
      return DisplayPrivacyStatus.fromJson(res);
    });
  }

  Future<DisplayPrivacyStatus> setRemotePrivacy(String hostId, bool enabled) =>
      toggleRemotePrivacy(hostId, enabled);

  Future<DisplayPrivacyStatus> setRemoteVirtualDisplay(
    String hostId, {
    required bool enabled,
    String mode = 'isolated',
    String placement = 'right',
    int width = 1920,
    int height = 1080,
    int fps = 60,
    bool hidpi = true,
  }) {
    return _runBusy('remoteVd:$hostId', () async {
      final res = await transport.call('POST', '/api/hosts/virtual-display', <String, dynamic>{
        'host_id': hostId,
        'enabled': enabled,
        'mode': mode,
        'placement': placement,
        'width': width,
        'height': height,
        'fps': fps,
        'hidpi': hidpi,
      });
      _applyStateFromResponse(res);
      return DisplayPrivacyStatus.fromJson(res);
    });
  }

  Future<DisplayPrivacyStatus?> refreshDisplayPrivacy() async {
    try {
      final res = await transport.call('GET', '/api/local-host/display-privacy');
      _displayPrivacy = DisplayPrivacyStatus.fromJson(res);
      _notify();
      return _displayPrivacy;
    } catch (_) {
      return _displayPrivacy;
    }
  }

  Future<DisplayPrivacyStatus> toggleLocalPrivacy(bool enabled) {
    return _runBusy('localPrivacy', () async {
      final res = await transport.call('POST', '/api/local-host/privacy', <String, dynamic>{
        'enabled': enabled,
      });
      _displayPrivacy = DisplayPrivacyStatus.fromJson(res);
      _notify();
      return _displayPrivacy!;
    });
  }

  Future<DisplayPrivacyStatus> setLocalVirtualDisplay({
    required bool enabled,
    String mode = 'isolated',
    String placement = 'right',
    int width = 1920,
    int height = 1080,
    int fps = 60,
    bool hidpi = true,
  }) {
    return _runBusy('localVd', () async {
      final res = await transport.call('POST', '/api/local-host/virtual-display', <String, dynamic>{
        'enabled': enabled,
        'mode': mode,
        'placement': placement,
        'width': width,
        'height': height,
        'fps': fps,
        'hidpi': hidpi,
      });
      _displayPrivacy = DisplayPrivacyStatus.fromJson(res);
      _notify();
      return _displayPrivacy!;
    });
  }

  // ---------------------------------------------------------------------------
  // Workspace Ops, Port Forwards & Mounts
  // ---------------------------------------------------------------------------

  Future<void> openTerminal(String hostId) {
    return _runBusy('terminal:$hostId', () async {
      await transport.call('POST', '/api/ops/terminal', <String, dynamic>{'host_id': hostId});
    });
  }

  Future<void> openVsCode(String hostId, {String remotePath = '/home'}) {
    return _runBusy('vscode:$hostId', () async {
      final res = await transport.call('POST', '/api/ops/vscode', <String, dynamic>{
        'host_id': hostId,
        'remote_path': remotePath,
      });
      _applyStateFromResponse(res);
    });
  }

  Future<List<VsCodeWorkspace>> refreshVsCodeWorkspaces() async {
    final res = await transport.call('GET', '/api/ops/vscode/workspaces');
    final raw = res['workspaces'];
    if (raw is List) {
      _vscodeWorkspaces = raw
          .whereType<Map<dynamic, dynamic>>()
          .map((m) => VsCodeWorkspace.fromJson(m.map((k, v) => MapEntry(k.toString(), v))))
          .toList(growable: false);
      _notify();
    }
    return _vscodeWorkspaces;
  }

  Future<void> openUrl(String url) async {
    await transport.call('POST', '/api/ops/open_url', <String, dynamic>{'url': url});
  }

  Future<void> openExplorer(String path) async {
    await transport.call('POST', '/api/ops/explorer', <String, dynamic>{'path': path});
  }

  Future<void> openSshConfig() async {
    await transport.call('POST', '/api/ops/open_ssh_config');
  }

  Future<void> upsertForward(PortForwardRule rule) {
    return _runBusy('upsertForward', () async {
      final res = await transport.call('POST', '/api/forwards/upsert', <String, dynamic>{
        'rule': rule.toJson(),
      });
      _applyStateFromResponse(res);
    });
  }

  Future<void> deleteForward(String id) {
    return _runBusy('deleteForward:$id', () async {
      final res = await transport.call('POST', '/api/forwards/delete', <String, dynamic>{'id': id});
      _applyStateFromResponse(res);
    });
  }

  Future<void> toggleForward(String id) {
    return _runBusy('toggleForward:$id', () async {
      final res = await transport.call('POST', '/api/forwards/toggle', <String, dynamic>{'id': id});
      _applyStateFromResponse(res);
    });
  }

  Future<List<MountRule>> refreshMounts() async {
    final res = await transport.call('GET', '/api/mounts');
    _applyMountsFromResponse(res);
    return _mounts;
  }

  void _applyMountsFromResponse(Map<String, dynamic> res) {
    final raw = res['mounts'];
    if (raw is List) {
      _mounts = raw
          .whereType<Map<dynamic, dynamic>>()
          .map((m) => MountRule.fromJson(m.map((k, v) => MapEntry(k.toString(), v))))
          .toList(growable: false);
      _notify();
    }
  }

  Future<void> upsertMount(MountRule rule) {
    return _runBusy('upsertMount', () async {
      final res = await transport.call('POST', '/api/mounts/upsert', <String, dynamic>{
        'mount': rule.toJson(),
      });
      _applyMountsFromResponse(res);
    });
  }

  Future<void> deleteMount(String id) {
    return _runBusy('deleteMount:$id', () async {
      final res = await transport.call('POST', '/api/mounts/delete', <String, dynamic>{'id': id});
      _applyMountsFromResponse(res);
    });
  }

  Future<void> mountRule(String id) {
    return _runBusy('mount:$id', () async {
      final res = await transport.call('POST', '/api/mounts/mount', <String, dynamic>{'id': id});
      _applyMountsFromResponse(res);
    });
  }

  Future<void> unmountRule(String id) {
    return _runBusy('unmount:$id', () async {
      final res = await transport.call('POST', '/api/mounts/unmount', <String, dynamic>{'id': id});
      _applyMountsFromResponse(res);
    });
  }

  // ---------------------------------------------------------------------------
  // Local Host, Permissions & Access Password
  // ---------------------------------------------------------------------------

  Future<LocalHostPermissions?> refreshPermissions() async {
    try {
      final res = await transport.call('GET', '/api/local-host/permissions');
      _localPermissions = LocalHostPermissions.fromJson(res);
      _notify();
      return _localPermissions;
    } catch (_) {
      return _localPermissions;
    }
  }

  Future<AccessPasswordState> refreshAccessPassword() async {
    final res = await transport.call('GET', '/api/local-host/access-password');
    _accessPassword = AccessPasswordState.fromJson(res);
    _notify();
    return _accessPassword!;
  }

  Future<AccessPasswordState> updateAccessPassword({
    String action = 'set',
    String? password,
    bool? requireSameAccountPassword,
  }) {
    return _runBusy('accessPassword', () async {
      final res = await transport.call('POST', '/api/local-host/access-password', <String, dynamic>{
        'action': action,
        if (password != null) 'password': password,
        if (requireSameAccountPassword != null)
          'require_same_account_password': requireSameAccountPassword,
      });
      _accessPassword = AccessPasswordState.fromJson(res);
      _notify();
      return _accessPassword!;
    });
  }

  Future<void> startLocalHost({bool restart = false}) {
    return _runBusy('localHostStart', () async {
      final res = await transport.call('POST', '/api/local_host/start', <String, dynamic>{
        'restart': restart,
      });
      _applyStateFromResponse(res);
    });
  }

  Future<void> stopLocalHost() {
    return _runBusy('localHostStop', () async {
      final res = await transport.call('POST', '/api/local_host/stop');
      _applyStateFromResponse(res);
    });
  }

  Future<void> saveLocalHostConfig({required String encoder, required int port}) {
    return _runBusy('localHostConfig', () async {
      final res = await transport.call('POST', '/api/local_host/config', <String, dynamic>{
        'encoder': encoder,
        'port': port,
      });
      _applyStateFromResponse(res);
    });
  }

  Future<String> activateFullHost({bool includeOpenssh = false}) {
    return _runBusy('localHostActivateFull', () async {
      final res = await transport.call('POST', '/api/local_host/activate_full', <String, dynamic>{
        'include_openssh': includeOpenssh,
      });
      _applyStateFromResponse(res);
      final rawDetail = res['detail'];
      if (rawDetail is String) {
        return rawDetail.trim();
      }
      if (rawDetail is Map) {
        final hostErr = rawDetail['host_error'] is String
            ? (rawDetail['host_error'] as String).trim()
            : '';
        final script = rawDetail['script'] is Map ? rawDetail['script'] as Map : null;
        final localHost = rawDetail['local_host'] is Map ? rawDetail['local_host'] as Map : null;
        final sshRunning = (localHost?['ssh_running'] == true) || (script?['ssh_running'] == true);
        final scriptErrors = <String>[
          if (script?['errors'] is List)
            for (final item in (script!['errors'] as List))
              if (item is String && item.trim().isNotEmpty) item.trim(),
        ];
        final backendSummary = rawDetail['summary'] is String
            ? (rawDetail['summary'] as String).trim()
            : '';

        if (hostErr.isNotEmpty) {
          throw EngineApiException(
            statusCode: 500,
            code: 'LOCAL_HOST_START_FAILED',
            message: l10n.t('本机被控服务启动失败：$hostErr', 'Local host failed to start: $hostErr'),
          );
        }
        if (includeOpenssh && !sshRunning) {
          final reason = scriptErrors.isNotEmpty ? '（${scriptErrors.first}）' : '';
          throw EngineApiException(
            statusCode: 500,
            code: 'OPENSSH_NOT_READY',
            message: l10n.t(
              'OpenSSH 未能就绪$reason；远程桌面与内置终端仍可正常使用。',
              'OpenSSH could not be started${scriptErrors.isNotEmpty ? ' (${scriptErrors.first})' : ''}; remote desktop & built-in terminal still work normally.',
            ),
          );
        }
        if (backendSummary.isNotEmpty) {
          return backendSummary;
        }
        if (includeOpenssh) {
          return l10n.t('OpenSSH 服务已静默配置并启动', 'OpenSSH service configured and running');
        }
        return l10n.t('本机被控服务已就绪，防火墙与网络放行已同步', 'Local host ready and firewall rules synced');
      }
      return '';
    });
  }

  // ---------------------------------------------------------------------------
  // Account & Profile
  // ---------------------------------------------------------------------------

  Future<void> login({
    required String serverUrl,
    required String username,
    required String password,
    String deviceName = '',
  }) {
    return _runBusy('login', () async {
      final res = await transport.call('POST', '/api/account/login', <String, dynamic>{
        'server_url': serverUrl,
        'username': username,
        'password': password,
        'device_name': deviceName,
      });
      _applyStateFromResponse(res);
    });
  }

  Future<void> register({
    required String serverUrl,
    required String username,
    required String password,
    String inviteCode = '',
    String deviceName = '',
  }) {
    return _runBusy('register', () async {
      final res = await transport.call('POST', '/api/account/register', <String, dynamic>{
        'server_url': serverUrl,
        'username': username,
        'password': password,
        'invite_code': inviteCode,
        'device_name': deviceName,
      });
      _applyStateFromResponse(res);
    });
  }

  Future<void> logout() {
    return _runBusy('logout', () async {
      final res = await transport.call('POST', '/api/account/logout');
      _roomsPayload = const CoopRoomsPayload();
      _voiceState = const VoiceState();
      _mounts = const <MountRule>[];
      _vscodeWorkspaces = const <VsCodeWorkspace>[];
      _transferTasks = const <TransferTask>[];
      _pendingAuthHostId = null;
      _pendingAuthAction = null;
      _pendingRememberAuthHostId = null;
      _activeStreamStall = null;
      _remoteMicStatus = const RemoteMicStatus();
      _applyStateFromResponse(res);
      _notify();
    });
  }

  Future<void> syncAccount() {
    return _runBusy('syncAccount', () async {
      final res = await transport.call('POST', '/api/account/sync');
      _applyStateFromResponse(res);
    });
  }

  Future<void> updateProfile({
    required String displayName,
    String avatar = '',
    bool isGuest = false,
  }) {
    return _runBusy('updateProfile', () async {
      final path = isGuest ? '/api/guest/profile' : '/api/account/profile';
      final res = await transport.call('POST', path, <String, dynamic>{
        'display_name': displayName,
        'avatar': avatar,
      });
      _applyStateFromResponse(res);
      if (isGuest) {
        await refreshRooms(silent: true);
      }
    });
  }

  // ---------------------------------------------------------------------------
  // Co-op Rooms, Voice & Remote Collaboration
  // ---------------------------------------------------------------------------

  Future<CoopRoomsPayload> refreshRooms({bool silent = false}) async {
    Future<CoopRoomsPayload> run() async {
      final res = await transport.call('GET', '/api/rooms');
      _roomsPayload = CoopRoomsPayload.fromJson(res);
      _notify();
      return _roomsPayload;
    }

    if (silent) {
      try {
        return await run();
      } catch (_) {
        return _roomsPayload;
      }
    }
    return _runBusy('refreshRooms', run);
  }

  Future<CoopRoom?> createRoom({
    required String name,
    String gameName = 'Minecraft',
    String password = '',
    List<CoopExposedPort> exposedPorts = const <CoopExposedPort>[],
  }) {
    return _runBusy('createRoom', () async {
      final res = await transport.call('POST', '/api/rooms/create', <String, dynamic>{
        'name': name,
        'game_name': gameName,
        'password': password,
        'exposed_ports': exposedPorts.map((p) => p.toJson()).toList(growable: false),
      });
      await refreshRooms(silent: true);
      return res['room'] is Map
          ? CoopRoom.fromJson(
              (res['room'] as Map<dynamic, dynamic>).map((k, v) => MapEntry(k.toString(), v)),
            )
          : null;
    });
  }

  Future<CoopRoom?> joinRoom({required String roomCode, String password = ''}) {
    return _runBusy('joinRoom', () async {
      final res = await transport.call('POST', '/api/rooms/join', <String, dynamic>{
        'room_code': roomCode,
        'password': password,
      });
      await refreshRooms(silent: true);
      return res['room'] is Map
          ? CoopRoom.fromJson(
              (res['room'] as Map<dynamic, dynamic>).map((k, v) => MapEntry(k.toString(), v)),
            )
          : null;
    });
  }

  Future<CoopRoom?> guestJoinRoom({
    required String roomCode,
    String password = '',
    String guestName = '',
    String serverUrl = '',
  }) {
    return _runBusy('guestJoinRoom', () async {
      final res = await transport.call('POST', '/api/rooms/guest-join', <String, dynamic>{
        'room_code': roomCode,
        'password': password,
        if (guestName.isNotEmpty) 'guest_name': guestName,
        if (serverUrl.isNotEmpty) 'server_url': serverUrl,
      });
      await refreshRooms(silent: true);
      return res['room'] is Map
          ? CoopRoom.fromJson(
              (res['room'] as Map<dynamic, dynamic>).map((k, v) => MapEntry(k.toString(), v)),
            )
          : null;
    });
  }

  Future<void> activateRoom(String roomId) {
    return _runBusy('activateRoom:$roomId', () async {
      await transport.call('POST', '/api/rooms/activate', <String, dynamic>{'room_id': roomId});
      await refreshRooms(silent: true);
    });
  }

  Future<void> deactivateRoom(String roomId) {
    return _runBusy('deactivateRoom:$roomId', () async {
      await transport.call('POST', '/api/rooms/deactivate', <String, dynamic>{'room_id': roomId});
      _voiceState = const VoiceState();
      await refreshRooms(silent: true);
    });
  }

  Future<void> updateRoomPorts(
    String roomId, {
    String? gameName,
    required List<CoopExposedPort> exposedPorts,
  }) {
    return _runBusy('updateRoomPorts:$roomId', () async {
      await transport.call('POST', '/api/rooms/ports', <String, dynamic>{
        'room_id': roomId,
        if (gameName != null) 'game_name': gameName,
        'exposed_ports': exposedPorts.map((p) => p.toJson()).toList(growable: false),
      });
      await refreshRooms(silent: true);
    });
  }

  Future<void> transferRoomHost(
    String roomId, {
    required int userId,
    required String deviceId,
  }) {
    return _runBusy('transferRoomHost:$roomId', () async {
      await transport.call('POST', '/api/rooms/transfer-host', <String, dynamic>{
        'room_id': roomId,
        'user_id': userId,
        'device_id': deviceId,
      });
      await refreshRooms(silent: true);
    });
  }

  Future<void> kickRoomMember(
    String roomId, {
    int userId = 0,
    int guestId = 0,
    String deviceId = '',
  }) {
    return _runBusy('kickRoomMember:$roomId', () async {
      await transport.call('POST', '/api/rooms/kick', <String, dynamic>{
        'room_id': roomId,
        'user_id': userId,
        'guest_id': guestId,
        'device_id': deviceId,
      });
      await refreshRooms(silent: true);
    });
  }

  Future<void> leaveRoom(String roomId, {bool isGuest = false}) {
    return _runBusy('leaveRoom:$roomId', () async {
      if (isGuest) {
        await transport.call('POST', '/api/guest/room/leave');
      } else {
        await transport.call('POST', '/api/rooms/leave', <String, dynamic>{'room_id': roomId});
      }
      _voiceState = const VoiceState();
      await refreshRooms(silent: true);
    });
  }

  Future<void> disbandRoom(String roomId) {
    return _runBusy('disbandRoom:$roomId', () async {
      await transport.call('POST', '/api/rooms/delete', <String, dynamic>{'room_id': roomId});
      _voiceState = const VoiceState();
      await refreshRooms(silent: true);
    });
  }

  Future<VoiceState> startVoice({
    List<String> peerIps = const <String>[],
    String displayName = '',
  }) {
    return _runBusy('startVoice', () async {
      final res = await transport.call(
        'POST',
        '/api/rooms/voice/start',
        <String, dynamic>{
          if (peerIps.isNotEmpty) 'peer_ips': peerIps,
          if (displayName.isNotEmpty) 'display_name': displayName,
        },
      );
      _voiceState = VoiceState.fromJson(res);
      _notify();
      return _voiceState;
    });
  }

  Future<VoiceState> setVoiceMuted(bool muted) async {
    final res = await transport.call(
      'POST',
      '/api/rooms/voice/mute',
      <String, dynamic>{'muted': muted},
    );
    _voiceState = VoiceState.fromJson(res);
    _notify();
    return _voiceState;
  }

  Future<VoiceState> stopVoice() {
    return _runBusy('stopVoice', () async {
      final res = await transport.call('POST', '/api/rooms/voice/stop');
      _voiceState = VoiceState.fromJson(res);
      _notify();
      return _voiceState;
    });
  }

  Future<CollabSession> createCollab({String title = ''}) {
    return _runBusy('createCollab', () async {
      final res = await transport.call('POST', '/api/collab/create', <String, dynamic>{
        'title': title,
      });
      await refreshRooms(silent: true);
      return CollabSession.fromJson(res);
    });
  }

  Future<CollabInspectResult> inspectCollab(String input, {String serverUrl = ''}) {
    return _runBusy('inspectCollab', () async {
      final res = await transport.call('POST', '/api/collab/inspect', <String, dynamic>{
        'input': input,
        if (serverUrl.isNotEmpty) 'server_url': serverUrl,
      });
      return CollabInspectResult.fromJson(res);
    });
  }

  Future<CollabSession> acceptCollab(
    String input, {
    String guestName = '',
    String serverUrl = '',
  }) {
    return _runBusy('acceptCollab', () async {
      final res = await transport.call('POST', '/api/collab/accept', <String, dynamic>{
        'input': input,
        if (guestName.isNotEmpty) 'guest_name': guestName,
        if (serverUrl.isNotEmpty) 'server_url': serverUrl,
      });
      await refreshRooms(silent: true);
      return CollabSession.fromJson(res);
    });
  }

  Future<String> launchCollabStream() {
    return _runBusy('launchCollabStream', () async {
      final res = await transport.call('POST', '/api/collab/stream');
      return (res['message'] ?? '').toString();
    });
  }

  Future<void> endCollab({String roomId = ''}) {
    return _runBusy('endCollab', () async {
      await transport.call('POST', '/api/collab/end', <String, dynamic>{
        if (roomId.isNotEmpty) 'room_id': roomId,
      });
      await refreshRooms(silent: true);
    });
  }

  // ---------------------------------------------------------------------------
  // Dual-Pane File Browser & Transfer Queue
  // ---------------------------------------------------------------------------

  Future<FsListResult> listFs({String? hostId, String path = '~'}) async {
    try {
      final res = hostId == null
          ? await transport.call('POST', '/api/fs/list', <String, dynamic>{'path': path})
          : await transport.call('POST', '/api/sftp/list', <String, dynamic>{
              'host_id': hostId,
              'path': path,
            });
      final result = FsListResult.fromJson(res);
      if (hostId != null && result.promptRemember) {
        _pendingRememberAuthHostId = hostId;
        _notify();
      }
      return result;
    } on EngineApiException catch (e) {
      if (hostId != null && e.isHostAuthRequired) {
        _pendingAuthHostId = hostId;
        _notify();
      }
      rethrow;
    }
  }

  Future<void> mkdirFs({String? hostId, required String path}) async {
    if (hostId == null) {
      await transport.call('POST', '/api/fs/mkdir', <String, dynamic>{'path': path});
    } else {
      await transport.call('POST', '/api/sftp/mkdir', <String, dynamic>{
        'host_id': hostId,
        'path': path,
      });
    }
  }

  Future<void> deleteFs({String? hostId, required String path}) async {
    if (hostId == null) {
      await transport.call('POST', '/api/fs/delete', <String, dynamic>{'path': path});
    } else {
      await transport.call('POST', '/api/sftp/delete', <String, dynamic>{
        'host_id': hostId,
        'path': path,
      });
    }
  }

  Future<List<TransferTask>> refreshTransfers() async {
    final res = await transport.call('GET', '/api/transfer/tasks');
    _applyTasksFromResponse(res);
    return _transferTasks;
  }

  Future<String> startTransfer({
    required String hostId,
    required String direction, // 'upload' | 'download'
    required String localPath,
    required String remotePath,
    String targetDir = '~',
    bool isDir = false,
    int size = 0,
    String conflictPolicy = 'overwrite',
  }) {
    return _runBusy('startTransfer', () async {
      final res = await transport.call('POST', '/api/transfer/start', <String, dynamic>{
        'host_id': hostId,
        'direction': direction,
        'local_path': localPath,
        'remote_path': remotePath,
        'target_dir': targetDir,
        'is_dir': isDir,
        'size': size,
        'conflict_policy': conflictPolicy,
      });
      _applyTasksFromResponse(res);
      return (res['task_id'] ?? '').toString();
    });
  }

  Future<void> cancelTransfer(String taskId) {
    return _runBusy('cancelTransfer:$taskId', () async {
      final res = await transport.call('POST', '/api/transfer/cancel', <String, dynamic>{
        'task_id': taskId,
      });
      _applyTasksFromResponse(res);
    });
  }

  Future<void> clearTransfers() {
    return _runBusy('clearTransfers', () async {
      final res = await transport.call('POST', '/api/transfer/clear');
      _applyTasksFromResponse(res);
    });
  }

  // ---------------------------------------------------------------------------
  // Zero-Account LAN Auto-Discovery & 6-Digit Mutual Confirmation Pairing
  // ---------------------------------------------------------------------------

  Future<LanPeersPayload> refreshLanPeers({bool silent = false}) async {
    Future<LanPeersPayload> run() async {
      final res = await transport.call('GET', '/api/lan/peers');
      final payload = LanPeersPayload.fromJson(res);
      _lanPeers = List<LanPeer>.unmodifiable(payload.peers);
      _pendingLanPairRequests = List<IncomingLanPairRequest>.unmodifiable(payload.pendingIncoming);
      if (payload.localIp.isNotEmpty) _lanLocalIp = payload.localIp;
      if (payload.localName.isNotEmpty) _lanLocalName = payload.localName;
      if (payload.localPeerFsPort > 0) _lanLocalPeerFsPort = payload.localPeerFsPort;
      _notify();
      return payload;
    }

    if (silent) {
      try {
        return await run();
      } catch (_) {
        return LanPeersPayload(
          peers: _lanPeers,
          pendingIncoming: _pendingLanPairRequests,
        );
      }
    }
    return _runBusy('refreshLanPeers', run);
  }

  Future<LanPairChallenge> requestLanPair({
    required String lanIp,
    int peerFsPort = 48025,
  }) {
    return _runBusy('lanPairRequest:$lanIp', () async {
      final res = await transport.call('POST', '/api/lan/pair/request', <String, dynamic>{
        'lan_ip': lanIp.trim(),
        'peer_fs_port': peerFsPort,
      });
      return LanPairChallenge.fromJson(res);
    });
  }

  Future<LanPairPollResult> pollLanPair({
    required String lanIp,
    required String requestId,
    int peerFsPort = 48025,
  }) async {
    final res = await transport.call('POST', '/api/lan/pair/poll', <String, dynamic>{
      'lan_ip': lanIp.trim(),
      'request_id': requestId.trim(),
      'peer_fs_port': peerFsPort,
    });
    final result = LanPairPollResult.fromJson(res);
    if (result.isApproved) {
      if (res['state'] is Map) {
        _applyStateFromResponse(res);
      } else {
        await refreshState(silent: true);
      }
      if (result.hostId.isNotEmpty &&
          _engineState.hosts.any((h) => h.id == result.hostId)) {
        _selectedHostId = result.hostId;
        _activeDestination = NdDestination.hosts;
        _notify();
      }
    }
    return result;
  }

  Future<Map<String, dynamic>> respondLanPair({
    required String requestId,
    required bool approve,
  }) {
    return _runBusy('lanPairRespond:$requestId', () async {
      final res = await transport.call('POST', '/api/lan/pair/respond', <String, dynamic>{
        'request_id': requestId.trim(),
        'approve': approve,
      });
      _pendingLanPairRequests = List<IncomingLanPairRequest>.unmodifiable(
        _pendingLanPairRequests.where((r) => r.requestId != requestId),
      );
      _notify();
      return res;
    });
  }

  // ---------------------------------------------------------------------------
  // Zero-SSH Persistent OS PTY Terminal
  // ---------------------------------------------------------------------------

  Future<List<PtySessionInfo>> listPtySessions(String hostId) async {
    final res = await transport.call('POST', '/api/pty/list', <String, dynamic>{
      'host_id': hostId,
    });
    final raw = res['sessions'];
    if (raw is List) {
      return raw
          .whereType<Map<dynamic, dynamic>>()
          .map((m) => PtySessionInfo.fromJson(m.map((k, v) => MapEntry(k.toString(), v))))
          .toList(growable: false);
    }
    return const <PtySessionInfo>[];
  }

  Future<PtyOpenResult> openPtySession({
    required String hostId,
    String? sessionId,
    int cols = 100,
    int rows = 30,
    String? cwd,
  }) async {
    final res = await transport.call('POST', '/api/pty/open', <String, dynamic>{
      'host_id': hostId,
      'session_id': sessionId,
      'cols': cols,
      'rows': rows,
      'cwd': cwd,
    });
    return PtyOpenResult.fromJson(res);
  }

  Future<int> sendPtyInput({
    required String hostId,
    required String sessionId,
    required String dataB64,
  }) async {
    final res = await transport.call('POST', '/api/pty/input', <String, dynamic>{
      'host_id': hostId,
      'session_id': sessionId,
      'data_b64': dataB64,
    });
    final written = res['written'];
    if (written is int) return written;
    if (written is num) return written.toInt();
    return 0;
  }

  Future<int> sendPtyBytes({
    required String hostId,
    required String sessionId,
    required List<int> bytes,
  }) {
    return sendPtyInput(
      hostId: hostId,
      sessionId: sessionId,
      dataB64: base64Encode(bytes),
    );
  }

  Future<int> sendPtyText({
    required String hostId,
    required String sessionId,
    required String text,
  }) {
    return sendPtyBytes(
      hostId: hostId,
      sessionId: sessionId,
      bytes: utf8.encode(text),
    );
  }

  Future<PtyPollResult> pollPtySession({
    required String hostId,
    required String sessionId,
    required int cursor,
  }) async {
    final res = await transport.call('POST', '/api/pty/poll', <String, dynamic>{
      'host_id': hostId,
      'session_id': sessionId,
      'cursor': cursor,
    });
    return PtyPollResult.fromJson(res);
  }

  Future<Map<String, dynamic>> fetchMeshRuntimeConfig() async {
    return transport.call('GET', '/api/mesh/runtime-config');
  }

  Future<void> resizePtySession({
    required String hostId,
    required String sessionId,
    required int cols,
    required int rows,
  }) async {
    await transport.call('POST', '/api/pty/resize', <String, dynamic>{
      'host_id': hostId,
      'session_id': sessionId,
      'cols': cols,
      'rows': rows,
    });
  }

  Future<bool> closePtySession({
    required String hostId,
    required String sessionId,
  }) async {
    final res = await transport.call('POST', '/api/pty/close', <String, dynamic>{
      'host_id': hostId,
      'session_id': sessionId,
    });
    return res['closed'] == true;
  }

  // ---------------------------------------------------------------------------
  // Updates, Settings & App Lifecycle
  // ---------------------------------------------------------------------------

  Future<UpdateInfo> checkUpdate() {
    return _runBusy('checkUpdate', () async {
      final res = await transport.call('POST', '/api/update/check');
      _applyStateFromResponse(res);
      if (res['update'] is Map) {
        _updateInfo = UpdateInfo.fromJson(
          (res['update'] as Map<dynamic, dynamic>).map((k, v) => MapEntry(k.toString(), v)),
        );
        _notify();
      }
      return updateInfo ?? const UpdateInfo();
    });
  }

  Future<UpdateInfo> installUpdate() {
    return _runBusy('installUpdate', () async {
      final res = await transport.call('POST', '/api/update/install');
      _applyStateFromResponse(res);
      if (res['update'] is Map) {
        _updateInfo = UpdateInfo.fromJson(
          (res['update'] as Map<dynamic, dynamic>).map((k, v) => MapEntry(k.toString(), v)),
        );
        _notify();
      }
      return updateInfo ?? const UpdateInfo();
    });
  }

  Future<UpdateInfo> cancelUpdate() {
    return _runBusy('cancelUpdate', () async {
      final res = await transport.call('POST', '/api/update/cancel');
      _applyStateFromResponse(res);
      if (res['update'] is Map) {
        _updateInfo = UpdateInfo.fromJson(
          (res['update'] as Map<dynamic, dynamic>).map((k, v) => MapEntry(k.toString(), v)),
        );
        _notify();
      }
      return updateInfo ?? const UpdateInfo();
    });
  }

  Future<void> updateSettings({
    String? language,
    String? meshRoutingMode,
    String? theme,
    bool? launchAtLogin,
    bool? silentStart,
    bool? autoStartHost,
    bool? autoLockOnDisconnect,
    String? acceptedTermsVersion,
  }) {
    return _runBusy('updateSettings', () async {
      final body = <String, dynamic>{
        if (language != null) 'language': language,
        if (meshRoutingMode != null) 'mesh_routing_mode': meshRoutingMode,
        if (theme != null) 'theme': theme,
        if (launchAtLogin != null) 'launch_at_login': launchAtLogin,
        if (silentStart != null) 'silent_start': silentStart,
        if (autoStartHost != null) 'auto_start_host': autoStartHost,
        if (autoLockOnDisconnect != null) 'auto_lock_on_disconnect': autoLockOnDisconnect,
        if (acceptedTermsVersion != null) 'accepted_terms_version': acceptedTermsVersion,
      };
      final res = await transport.call('POST', '/api/settings', body);
      if (acceptedTermsVersion != null && acceptedTermsVersion.isNotEmpty) {
        _termsAcceptedLocal = true;
      }
      _applyStateFromResponse(res);
    });
  }

  Future<void> acceptTerms({String version = currentTermsVersion}) {
    return updateSettings(acceptedTermsVersion: version);
  }

  /// Polls `GET /api/deeplink/pending` for any queued `nodedeck://` deep-links
  /// forwarded to the local engine (e.g., Windows/Linux single-instance handoff).
  Future<List<String>> pollPendingDeepLinks() async {
    try {
      final res = await transport.call('GET', '/api/deeplink/pending');
      final links = <String>[];
      final seen = <String>{};

      void addLink(String raw) {
        final trimmed = raw.trim();
        if (trimmed.isNotEmpty && seen.add(trimmed)) {
          links.add(trimmed);
        }
      }

      for (final listKey in const <String>['links', 'pending', 'urls']) {
        final rawList = res[listKey];
        if (rawList is List) {
          for (final item in rawList) {
            if (item is String) {
              addLink(item);
            } else if (item is Map) {
              final url = (item['url'] ?? item['uri'] ?? item['raw'] ?? '').toString();
              if (url.trim().isNotEmpty) {
                addLink(url);
              }
            }
          }
        }
      }

      final directUrl = res['url'];
      if (directUrl is String && directUrl.trim().isNotEmpty) {
        addLink(directUrl);
      }

      final inviteRaw = res['invite'];
      if (inviteRaw is Map) {
        final inv = inviteRaw.map((k, v) => MapEntry(k.toString(), v));
        final rawUrl = (inv['url'] ?? inv['uri'] ?? inv['raw'] ?? '').toString().trim();
        if (rawUrl.toLowerCase().startsWith('nodedeck://')) {
          addLink(rawUrl);
        } else {
          final kind = (inv['kind'] ?? '').toString().trim().toLowerCase();
          final code = (inv['code'] ?? '').toString().trim();
          final serverUrl = (inv['server_url'] ?? inv['server'] ?? '').toString().trim();
          if (kind == 'lan-pair' || kind == 'lan_pair') {
            if (code.toLowerCase().startsWith('nodedeck://')) {
              addLink(code);
            } else {
              final ip = (inv['ip'] ?? inv['lan_ip'] ?? '').toString().trim();
              if (ip.isNotEmpty) {
                final rawPort = inv['port'] ?? inv['peer_fs_port'];
                final port = rawPort is int
                    ? rawPort
                    : (rawPort is num
                        ? rawPort.toInt()
                        : int.tryParse((rawPort ?? '').toString()) ?? 48025);
                final name = (inv['name'] ?? '').toString().trim();
                addLink(buildLanPairDeepLink(ip: ip, port: port, name: name));
              }
            }
          } else if (code.isNotEmpty) {
            final host = (kind == 'collab' || kind == 'assist') ? 'collab' : 'room';
            final params = <String, String>{
              'code': code,
              if (serverUrl.isNotEmpty) 'server': serverUrl,
            };
            addLink(Uri(scheme: 'nodedeck', host: host, queryParameters: params).toString());
          }
        }
      }

      return List<String>.unmodifiable(links);
    } catch (_) {
      return const <String>[];
    }
  }

  Future<void> quitApp() async {
    await transport.call('POST', '/api/app/quit');
  }

  @override
  void dispose() {
    _disposed = true;
    jankMonitor.dispose();
    _stateRefreshDebounce?.cancel();
    _stateRefreshDebounce = null;
    _heartbeatTimer?.cancel();
    _heartbeatTimer = null;
    unawaited(_eventSub?.cancel());
    _eventSub = null;
    super.dispose();
  }
}
