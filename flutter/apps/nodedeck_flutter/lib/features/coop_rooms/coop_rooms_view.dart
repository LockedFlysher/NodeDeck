import 'dart:async';
import 'dart:io' show Platform;

import 'package:flutter/foundation.dart' show kIsWeb;
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:nodedeck_client/nodedeck_client.dart';
import 'package:nodedeck_ui/nodedeck_ui.dart';

enum _CoopSubTab { rooms, create, join }

@immutable
class _VectorBadgePreset {
  const _VectorBadgePreset({
    required this.key,
    required this.icon,
    required this.hex,
    required this.color,
    required this.labelZh,
    required this.labelEn,
  });

  final String key;
  final NdIconData icon;
  final String hex;
  final Color color;
  final String labelZh;
  final String labelEn;

  String get avatarValue => 'badge:$key:$hex';
}

const List<_VectorBadgePreset> _kAvatarPresets = <_VectorBadgePreset>[
  _VectorBadgePreset(
    key: 'gamepad',
    icon: NdIconData.gamepad,
    hex: '#148575',
    color: Color(0xFF148575),
    labelZh: '手柄',
    labelEn: 'Gamepad',
  ),
  _VectorBadgePreset(
    key: 'cpu',
    icon: NdIconData.cpu,
    hex: '#0EA5E9',
    color: Color(0xFF0EA5E9),
    labelZh: '芯片',
    labelEn: 'CPU',
  ),
  _VectorBadgePreset(
    key: 'terminal',
    icon: NdIconData.terminal,
    hex: '#33619E',
    color: Color(0xFF33619E),
    labelZh: '终端',
    labelEn: 'Terminal',
  ),
  _VectorBadgePreset(
    key: 'shield',
    icon: NdIconData.shield,
    hex: '#299E5E',
    color: Color(0xFF299E5E),
    labelZh: '护盾',
    labelEn: 'Shield',
  ),
  _VectorBadgePreset(
    key: 'bolt',
    icon: NdIconData.bolt,
    hex: '#D6851F',
    color: Color(0xFFD6851F),
    labelZh: '闪电',
    labelEn: 'Bolt',
  ),
  _VectorBadgePreset(
    key: 'crown',
    icon: NdIconData.crown,
    hex: '#B45309',
    color: Color(0xFFB45309),
    labelZh: '皇冠',
    labelEn: 'Crown',
  ),
  _VectorBadgePreset(
    key: 'cluster',
    icon: NdIconData.cluster,
    hex: '#70578C',
    color: Color(0xFF70578C),
    labelZh: '节点',
    labelEn: 'Cluster',
  ),
  _VectorBadgePreset(
    key: 'server',
    icon: NdIconData.server,
    hex: '#C73B40',
    color: Color(0xFFC73B40),
    labelZh: '主机',
    labelEn: 'Server',
  ),
];

@immutable
class _GamePreset {
  const _GamePreset({
    required this.id,
    required this.gameName,
    required this.chipLabel,
    required this.portsSpec,
  });

  final String id;
  final String gameName;
  final String chipLabel;
  final String portsSpec;
}

const List<_GamePreset> _kGamePresets = <_GamePreset>[
  _GamePreset(
    id: 'minecraft',
    gameName: 'Minecraft',
    chipLabel: 'Minecraft :25565',
    portsSpec: '25565/tcp:Minecraft',
  ),
  _GamePreset(
    id: 'zomboid',
    gameName: 'Project Zomboid',
    chipLabel: 'Project Zomboid :16261-16262',
    portsSpec: '16261/udp:Game, 16262/udp:Steam',
  ),
  _GamePreset(
    id: 'palworld',
    gameName: 'Palworld',
    chipLabel: 'Palworld :8211',
    portsSpec: '8211/udp:Palworld',
  ),
  _GamePreset(
    id: 'terraria',
    gameName: 'Terraria',
    chipLabel: 'Terraria :7777',
    portsSpec: '7777/tcp:Terraria',
  ),
  _GamePreset(
    id: 'custom',
    gameName: 'Custom',
    chipLabel: 'Custom',
    portsSpec: '',
  ),
];

/// Co-op Rooms view supporting room creation, guest/account join, host port
/// exposure, member controls, inline vector profile editor, and room voice chat.
class CoopRoomsView extends StatefulWidget {
  const CoopRoomsView({
    super.key,
    required this.store,
    required this.toasts,
  });

  final NdAppStore store;
  final NdToastController toasts;

  @override
  State<CoopRoomsView> createState() => _CoopRoomsViewState();
}

class _CoopRoomsViewState extends State<CoopRoomsView> {
  _CoopSubTab _tab = _CoopSubTab.rooms;
  Timer? _pollTimer;
  Timer? _voiceTimer;

  // Profile editor state
  bool _profileEditorOpen = false;
  late final TextEditingController _profileNameCtrl;
  String _selectedAvatar = _kAvatarPresets.first.avatarValue;

  // Voice bar local state
  bool _voiceMuted = false;
  VoiceState? _polledVoiceState;

  // Create room form state
  late final TextEditingController _createNameCtrl;
  late final TextEditingController _createPortsCtrl;
  late final TextEditingController _createPasswordCtrl;
  String _selectedPresetId = _kGamePresets.first.id;
  bool _createPasswordObscured = true;

  // Join by code form state
  late final TextEditingController _joinCodeCtrl;
  late final TextEditingController _joinGuestNameCtrl;
  late final TextEditingController _joinPasswordCtrl;
  bool _joinPasswordObscured = true;

  // Per-room inline add-port controllers
  final Map<String, TextEditingController> _addPortCtrls = <String, TextEditingController>{};
  final Map<String, TextEditingController> _addLabelCtrls = <String, TextEditingController>{};
  final Map<String, String> _addProtoByRoom = <String, String>{};

  @override
  void initState() {
    super.initState();
    _profileNameCtrl = TextEditingController();
    _createNameCtrl = TextEditingController();
    _createPortsCtrl = TextEditingController(text: _kGamePresets.first.portsSpec);
    _createPasswordCtrl = TextEditingController();
    _joinCodeCtrl = TextEditingController();
    _joinGuestNameCtrl = TextEditingController();
    _joinPasswordCtrl = TextEditingController();

    _syncProfileDraftFromStore();
    _consumePendingJoinInvite(fromInitState: true);
    widget.store.addListener(_onStoreChanged);
    unawaited(widget.store.refreshRooms(silent: true));

    _pollTimer = Timer.periodic(const Duration(seconds: 4), (_) {
      if (mounted) {
        unawaited(widget.store.refreshRooms(silent: true));
      }
    });

    _voiceTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted && widget.store.voiceState.active) {
        unawaited(_pollVoiceStatus());
      }
    });
  }

  @override
  void didUpdateWidget(covariant CoopRoomsView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.store != widget.store) {
      oldWidget.store.removeListener(_onStoreChanged);
      widget.store.addListener(_onStoreChanged);
      _consumePendingJoinInvite();
    }
  }

  void _onStoreChanged() {
    if (!mounted) return;
    _consumePendingJoinInvite();
  }

  void _consumePendingJoinInvite({bool fromInitState = false}) {
    final pending = widget.store.pendingJoinInvite?.trim() ?? '';
    if (pending.isEmpty) return;

    _joinCodeCtrl.text = pending;
    _joinCodeCtrl.selection = TextSelection.collapsed(offset: pending.length);
    if (_tab != _CoopSubTab.join) {
      if (fromInitState) {
        _tab = _CoopSubTab.join;
      } else if (mounted) {
        setState(() => _tab = _CoopSubTab.join);
      }
    }

    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (widget.store.pendingJoinInvite?.trim() == pending) {
        widget.store.clearPendingJoinInvite();
      }
    });
  }

  @override
  void dispose() {
    widget.store.removeListener(_onStoreChanged);
    _pollTimer?.cancel();
    _voiceTimer?.cancel();
    _profileNameCtrl.dispose();
    _createNameCtrl.dispose();
    _createPortsCtrl.dispose();
    _createPasswordCtrl.dispose();
    _joinCodeCtrl.dispose();
    _joinGuestNameCtrl.dispose();
    _joinPasswordCtrl.dispose();
    for (final c in _addPortCtrls.values) {
      c.dispose();
    }
    for (final c in _addLabelCtrls.values) {
      c.dispose();
    }
    super.dispose();
  }

  TextEditingController _portCtrlFor(String roomId) =>
      _addPortCtrls.putIfAbsent(roomId, TextEditingController.new);

  TextEditingController _labelCtrlFor(String roomId) =>
      _addLabelCtrls.putIfAbsent(roomId, TextEditingController.new);

  String _protoFor(String roomId) => _addProtoByRoom[roomId] ?? 'tcp';

  void _syncProfileDraftFromStore() {
    final account = widget.store.engineState.account;
    final guestRoom = widget.store.roomsPayload.guestRoom;
    CoopMember? selfGuest;
    if (!account.loggedIn && guestRoom != null) {
      for (final m in guestRoom.members) {
        if (m.isSelf) {
          selfGuest = m;
          break;
        }
      }
    }

    final currentName = account.loggedIn
        ? account.effectiveName
        : (selfGuest?.effectiveName ?? '');
    final currentAvatar = account.loggedIn
        ? account.avatar
        : (selfGuest?.avatar ?? '');

    _profileNameCtrl.text = currentName;
    if (currentAvatar.isNotEmpty) {
      _selectedAvatar = currentAvatar;
    }
  }

  List<CoopRoom> _visibleGameRooms(CoopRoomsPayload payload) {
    final out = <CoopRoom>[];
    final seen = <String>{};
    final guest = payload.guestRoom;
    if (guest != null && guest.isGame) {
      out.add(guest);
      seen.add(guest.id);
    }
    for (final room in payload.gameRooms) {
      if (seen.add(room.id)) {
        out.add(room);
      }
    }
    return out;
  }

  VoiceState get _effectiveVoiceState {
    if (!widget.store.voiceState.active) return widget.store.voiceState;
    return _polledVoiceState ?? widget.store.voiceState;
  }

  Future<void> _pollVoiceStatus() async {
    final activeRoom = widget.store.roomsPayload.activeGameRoom;
    if (activeRoom == null || !widget.store.voiceState.active) return;

    final peerIps = activeRoom.members
        .where((m) => !m.isSelf && m.online && m.virtualIp.isNotEmpty)
        .map((m) => m.virtualIp)
        .toList(growable: false);
    final displayName = _currentDisplayName(widget.store);

    try {
      final res = await widget.store.transport.call(
        'POST',
        '/api/rooms/voice/tx',
        <String, dynamic>{
          'peer_ips': peerIps,
          'display_name': displayName,
          'speaking': false,
          'level': 0,
          'codec': 2,
          'frames_b64': const <String>[],
        },
      );
      if (!mounted) return;
      final parsed = VoiceState.fromJson(res);
      setState(() => _polledVoiceState = parsed);
    } catch (_) {
      // Silent best-effort poll.
    }
  }

  String _currentDisplayName(NdAppStore store) {
    final account = store.engineState.account;
    if (account.loggedIn && account.effectiveName.isNotEmpty) {
      return account.effectiveName;
    }
    final guest = store.roomsPayload.guestRoom;
    if (guest != null) {
      for (final m in guest.members) {
        if (m.isSelf && m.effectiveName.isNotEmpty) {
          return m.effectiveName;
        }
      }
    }
    return store.l10n.t('访客玩家', 'Guest Player');
  }

  String _currentAvatar(NdAppStore store) {
    final account = store.engineState.account;
    if (account.loggedIn && account.avatar.isNotEmpty) {
      return account.avatar;
    }
    final guest = store.roomsPayload.guestRoom;
    if (guest != null) {
      for (final m in guest.members) {
        if (m.isSelf && m.avatar.isNotEmpty) {
          return m.avatar;
        }
      }
    }
    return _selectedAvatar;
  }

  String _friendlyError(Object e, NdL10n l10n) {
    if (e is EngineApiException) return e.message;
    return l10n.t('操作失败：$e', 'Operation failed: $e');
  }

  Future<void> _copyRoomInvite(CoopRoom room, NdL10n l10n) async {
    final code = room.roomCode.isNotEmpty ? room.roomCode : room.inviteCode;
    final url = room.shareUrl.isNotEmpty
        ? room.shareUrl
        : 'nodedeck://room?code=$code';
    final text = room.shareText.isNotEmpty
        ? room.shareText
        : l10n.t(
            '来一起联机「${room.name}」（${room.gameName}）！打开 NodeDeck 或输入房间码 $code 即可免登录加入：$url',
            'Join my NodeDeck co-op room "${room.name}" (${room.gameName}). Open the link or enter code $code to join (no account needed): $url',
          );
    await Clipboard.setData(ClipboardData(text: text));
    widget.toasts.ok(
      l10n.t('已复制房间邀请信息（$code）', 'Copied room invite ($code)'),
    );
  }

  Future<void> _saveProfile(NdL10n l10n) async {
    final name = _profileNameCtrl.text.trim();
    if (name.isEmpty) {
      widget.toasts.err(l10n.t('请输入显示昵称', 'Please enter a display name'));
      return;
    }
    final account = widget.store.engineState.account;
    final hasGuest = widget.store.roomsPayload.guestRoom != null;
    if (!account.loggedIn && !hasGuest) {
      widget.toasts.info(
        l10n.t(
          '请先登录账号，或以访客加入房间后再保存资料',
          'Sign in or join a room as guest to save your profile',
        ),
      );
      return;
    }

    try {
      await widget.store.updateProfile(
        displayName: name,
        avatar: _selectedAvatar,
        isGuest: !account.loggedIn,
      );
      if (!mounted) return;
      setState(() => _profileEditorOpen = false);
      widget.toasts.ok(l10n.t('个人资料已更新', 'Profile updated'));
    } catch (e) {
      widget.toasts.err(_friendlyError(e, l10n));
    }
  }

  List<CoopExposedPort> _parsePortsSpec(String raw, String defaultLabel) {
    final out = <CoopExposedPort>[];
    final seen = <String>{};
    final tokens = raw.split(RegExp(r'[,;\n]+'));
    for (final rawToken in tokens) {
      final token = rawToken.trim();
      if (token.isEmpty) continue;

      String proto = 'tcp';
      String label = '';
      String portPart = token;

      // Support formats:
      // 25565/tcp:Minecraft
      // tcp:25565:Minecraft
      // 16261-16262/udp
      // 25565
      final colonParts = token.split(':');
      if (colonParts.length >= 2) {
        final firstLower = colonParts[0].trim().toLowerCase();
        if (firstLower == 'tcp' || firstLower == 'udp' || firstLower == 'tcp+udp' || firstLower == 'both') {
          proto = (firstLower == 'tcp+udp' || firstLower == 'both') ? 'both' : firstLower;
          portPart = colonParts[1].trim();
          if (colonParts.length >= 3) {
            label = colonParts.sublist(2).join(':').trim();
          }
        } else {
          portPart = colonParts[0].trim();
          label = colonParts.sublist(1).join(':').trim();
        }
      }

      if (portPart.contains('/')) {
        final slashParts = portPart.split('/');
        portPart = slashParts[0].trim();
        final pLower = slashParts[1].trim().toLowerCase();
        if (pLower == 'tcp' || pLower == 'udp') {
          proto = pLower;
        } else if (pLower == 'tcp+udp' || pLower == 'both') {
          proto = 'both';
        }
      }

      final rangeMatch = RegExp(r'^(\d+)\s*-\s*(\d+)$').firstMatch(portPart);
      if (rangeMatch != null) {
        final start = int.tryParse(rangeMatch.group(1)!) ?? 0;
        final end = int.tryParse(rangeMatch.group(2)!) ?? 0;
        if (start >= 1 && end >= start && end <= 65535 && (end - start) <= 16) {
          for (var p = start; p <= end; p++) {
            final key = '$proto:$p';
            if (seen.add(key)) {
              out.add(CoopExposedPort(
                port: p,
                protocol: proto,
                label: label.isNotEmpty ? label : defaultLabel,
              ));
            }
          }
        }
      } else {
        final port = int.tryParse(portPart);
        if (port != null && port >= 1 && port <= 65535) {
          final key = '$proto:$port';
          if (seen.add(key)) {
            out.add(CoopExposedPort(
              port: port,
              protocol: proto,
              label: label.isNotEmpty ? label : defaultLabel,
            ));
          }
        }
      }
    }
    return out;
  }

  Future<void> _submitCreateRoom(NdL10n l10n) async {
    final name = _createNameCtrl.text.trim();
    if (name.isEmpty) {
      widget.toasts.err(l10n.t('请输入房间名称', 'Please enter a room name'));
      return;
    }
    final preset = _kGamePresets.firstWhere(
      (p) => p.id == _selectedPresetId,
      orElse: () => _kGamePresets.first,
    );
    final ports = _parsePortsSpec(_createPortsCtrl.text, preset.gameName);
    try {
      final created = await widget.store.createRoom(
        name: name,
        gameName: preset.gameName,
        password: _createPasswordCtrl.text.trim(),
        exposedPorts: ports,
      );
      if (!mounted) return;
      _createNameCtrl.clear();
      _createPasswordCtrl.clear();
      setState(() => _tab = _CoopSubTab.rooms);
      final code = created?.roomCode ?? '';
      widget.toasts.ok(
        code.isNotEmpty
            ? l10n.t('房间已创建，房间码：$code', 'Room created (Code: $code)')
            : l10n.t('房间已创建', 'Room created'),
      );
    } catch (e) {
      widget.toasts.err(_friendlyError(e, l10n));
    }
  }

  (String code, String serverUrl) _parseRoomInviteInput(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return ('', '');

    final uriMatch = RegExp(r'nodedeck://[^\s]+', caseSensitive: false).firstMatch(trimmed);
    if (uriMatch != null) {
      final uri = Uri.tryParse(uriMatch.group(0)!);
      if (uri != null) {
        final s = (uri.queryParameters['server'] ?? uri.queryParameters['server_url'] ?? '').trim();
        final c = (uri.queryParameters['code'] ?? uri.queryParameters['room_code'] ?? '').trim();
        if (c.isNotEmpty) return (c.toUpperCase(), s);
        final segments = uri.pathSegments.where((seg) => seg.trim().isNotEmpty).toList(growable: false);
        if (segments.isNotEmpty) {
          final host = uri.host.toLowerCase();
          final pathCode = (host == 'join' || host == 'room')
              ? segments.first.trim()
              : (segments.length > 1 ? segments[1].trim() : segments.first.trim());
          if (pathCode.isNotEmpty) return (pathCode.toUpperCase(), s);
        }
      }
    }

    // 2. HTTPS landing URL like https://host/nodedeck-api/room/<CODE>
    final httpsMatch = RegExp(
      r'(https?://[^\s\)\],;）」，。]+)/room/([A-Za-z0-9]{4,16})',
      caseSensitive: false,
    ).firstMatch(trimmed);
    if (httpsMatch != null) {
      return (httpsMatch.group(2)!.toUpperCase(), httpsMatch.group(1)!.trim());
    }

    // 3. Explicit labeled room code like "房间码：MDC7ER" or "Code: MDC7ER"
    final labelMatch = RegExp(
      r'(?:房间码|邀请码|Room\s*Code|Code)\s*[:：]\s*([A-Za-z0-9]{4,16})',
      caseSensitive: false,
    ).firstMatch(trimmed);
    if (labelMatch != null) {
      return (labelMatch.group(1)!.toUpperCase(), '');
    }

    final codeMatch = RegExp(r'\b([A-Za-z0-9]{6,10})\b').firstMatch(trimmed);
    if (codeMatch != null) {
      return (codeMatch.group(1)!.toUpperCase(), '');
    }
    return (trimmed.toUpperCase(), '');
  }

  Future<void> _submitJoinRoom(NdL10n l10n) async {
    final (code, serverUrl) = _parseRoomInviteInput(_joinCodeCtrl.text);
    if (code.isEmpty) {
      widget.toasts.err(
        l10n.t('请输入房间码或粘贴邀请链接', 'Enter a room code or paste an invite link'),
      );
      return;
    }
    final password = _joinPasswordCtrl.text.trim();
    final loggedIn = widget.store.engineState.account.loggedIn;

    try {
      if (loggedIn) {
        await widget.store.joinRoom(roomCode: code, password: password);
      } else {
        await widget.store.guestJoinRoom(
          roomCode: code,
          password: password,
          guestName: _joinGuestNameCtrl.text.trim(),
          serverUrl: serverUrl,
        );
      }
      if (!mounted) return;
      _joinCodeCtrl.clear();
      _joinPasswordCtrl.clear();
      setState(() => _tab = _CoopSubTab.rooms);
      widget.toasts.ok(l10n.t('已加入房间 $code', 'Joined room $code'));
    } catch (e) {
      widget.toasts.err(_friendlyError(e, l10n));
    }
  }

  Future<void> _confirmAndDisbandRoom(CoopRoom room, NdL10n l10n) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogCtx) {
        return NdDialog(
          title: l10n.t('解散房间', 'Disband Room'),
          subtitle: room.name,
          icon: NdIconData.warning,
          maxWidth: 420,
          body: Text(
            l10n.t(
              '解散后将立即断开所有成员的房间联机通道并删除房间「${room.name}」，此操作无法撤销。',
              'Disbanding "${room.name}" immediately disconnects all members and removes the room. This cannot be undone.',
            ),
            style: NdTextStyles.ui(
              fontSize: 13,
              color: dialogCtx.nd.textSecondary,
              height: 1.5,
            ),
          ),
          actions: [
            NdButton(
              label: l10n.cancel,
              variant: NdButtonVariant.secondary,
              onPressed: () => Navigator.of(dialogCtx).pop(false),
            ),
            NdButton(
              label: l10n.disbandRoom,
              icon: NdIconData.trash,
              variant: NdButtonVariant.danger,
              onPressed: () => Navigator.of(dialogCtx).pop(true),
            ),
          ],
        );
      },
    );

    if (confirmed != true || !mounted) return;
    try {
      await widget.store.disbandRoom(room.id);
      widget.toasts.ok(l10n.t('已解散房间「${room.name}」', 'Disbanded "${room.name}"'));
    } catch (e) {
      widget.toasts.err(_friendlyError(e, l10n));
    }
  }

  Future<void> _addPortToRoom(CoopRoom room, NdL10n l10n) async {
    final portCtrl = _portCtrlFor(room.id);
    final labelCtrl = _labelCtrlFor(room.id);
    final proto = _protoFor(room.id);

    final port = int.tryParse(portCtrl.text.trim());
    if (port == null || port < 1 || port > 65535) {
      widget.toasts.err(l10n.t('请输入有效端口（1-65535）', 'Enter a valid port (1-65535)'));
      return;
    }

    final updated = List<CoopExposedPort>.from(room.exposedPorts);
    final exists = updated.any((p) => p.port == port && p.protocol.toLowerCase() == proto);
    if (exists) {
      widget.toasts.info(l10n.t('该端口规则已存在', 'Port rule already exists'));
      return;
    }
    updated.add(
      CoopExposedPort(
        port: port,
        protocol: proto,
        label: labelCtrl.text.trim(),
      ),
    );

    try {
      await widget.store.updateRoomPorts(
        room.id,
        gameName: room.gameName,
        exposedPorts: updated,
      );
      if (!mounted) return;
      portCtrl.clear();
      labelCtrl.clear();
      widget.toasts.ok(l10n.t('已添加端口 :$port', 'Added port :$port'));
    } catch (e) {
      widget.toasts.err(_friendlyError(e, l10n));
    }
  }

  Future<void> _removePortFromRoom(CoopRoom room, CoopExposedPort target, NdL10n l10n) async {
    final updated = room.exposedPorts
        .where((p) => !(p.port == target.port && p.protocol == target.protocol))
        .toList(growable: false);
    try {
      await widget.store.updateRoomPorts(
        room.id,
        gameName: room.gameName,
        exposedPorts: updated,
      );
      widget.toasts.ok(l10n.t('已移除端口 :${target.port}', 'Removed port :${target.port}'));
    } catch (e) {
      widget.toasts.err(_friendlyError(e, l10n));
    }
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: widget.store,
      builder: (context, _) {
        final p = context.nd;
        final l10n = widget.store.l10n;
        final payload = widget.store.roomsPayload;
        final rooms = _visibleGameRooms(payload);
        final activeRoom = payload.activeGameRoom;
        final isMobileClient = widget.store.isMobileClient;

        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _buildHeader(context, p, l10n, rooms.length),
            Divider(height: 1, thickness: 1, color: p.divider),
            Expanded(
              child: SingleChildScrollView(
                padding: const EdgeInsets.all(20),
                child: Align(
                  alignment: Alignment.topCenter,
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 960),
                    child: isMobileClient
                        ? NdCard(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Row(
                                  children: [
                                    NdIcon(NdIconData.gamepad, size: 18, color: p.accent),
                                    const SizedBox(width: 8),
                                    Expanded(
                                      child: Text(
                                        l10n.t(
                                          '联机虚拟局域网暂仅支持桌面端',
                                          'Co-op Virtual LAN Requires Desktop',
                                        ),
                                        style: NdTextStyles.ui(
                                          fontSize: 14,
                                          fontWeight: FontWeight.w600,
                                          color: p.textPrimary,
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                                const SizedBox(height: 8),
                                Text(
                                  l10n.t(
                                    '游戏联机房间需要独立的 10.100.x.0/24 虚拟网卡通道，当前仅 macOS / Windows / Linux 桌面版支持创建与连接联机房间。移动端仍可正常远程桌面与文件传输。',
                                    'Co-op rooms require an isolated 10.100.x.0/24 virtual LAN tunnel, currently supported on macOS, Windows, and Linux desktop clients.',
                                  ),
                                  style: NdTextStyles.ui(
                                    fontSize: 12.5,
                                    color: p.textSecondary,
                                    height: 1.5,
                                  ),
                                ),
                              ],
                            ),
                          )
                        : Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              _buildProfileBar(context, p, l10n),
                              if (activeRoom != null) ...[
                                const SizedBox(height: 12),
                                _buildVoiceBar(context, p, l10n, activeRoom),
                              ],
                              const SizedBox(height: 16),
                              if (_tab == _CoopSubTab.rooms)
                                _buildRoomsList(context, p, l10n, rooms, payload.roomPeers)
                              else if (_tab == _CoopSubTab.create)
                                _buildCreateRoomForm(context, p, l10n)
                              else
                                _buildJoinRoomForm(context, p, l10n),
                            ],
                          ),
                  ),
                ),
              ),
            ),
          ],
        );
      },
    );
  }

  Widget _buildHeader(
    BuildContext context,
    NdPalette p,
    NdL10n l10n,
    int roomCount,
  ) {
    final titleRow = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          width: 32,
          height: 32,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: p.accent.withValues(alpha: p.isDark ? 0.18 : 0.12),
            borderRadius: NdRadii.cardBorder,
            border: Border.all(
              color: p.accent.withValues(alpha: p.isDark ? 0.36 : 0.28),
            ),
          ),
          child: NdIcon(NdIconData.gamepad, size: 17, color: p.accent),
        ),
        const SizedBox(width: 10),
        Flexible(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                l10n.coopRooms,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: NdTextStyles.ui(
                  fontSize: 16,
                  fontWeight: FontWeight.w600,
                  color: p.textPrimary,
                ),
              ),
              Text(
                l10n.t(
                  '低延迟 P2P 虚拟局域网联机与房间语音',
                  'Low-latency P2P virtual LAN rooms & voice chat',
                ),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: NdTextStyles.ui(
                  fontSize: 11.5,
                  color: p.textSecondary,
                ),
              ),
            ],
          ),
        ),
      ],
    );

    final tabsBar = NdSegmentedBar<_CoopSubTab>(
      selected: _tab,
      onChanged: (next) => setState(() => _tab = next),
      items: <NdSegmentItem<_CoopSubTab>>[
        NdSegmentItem<_CoopSubTab>(
          value: _CoopSubTab.rooms,
          label: l10n.t('房间', 'Rooms'),
          count: roomCount,
        ),
        NdSegmentItem<_CoopSubTab>(
          value: _CoopSubTab.create,
          label: l10n.createRoom,
          icon: NdIconData.plus,
        ),
        NdSegmentItem<_CoopSubTab>(
          value: _CoopSubTab.join,
          label: l10n.t('房间码加入', 'Join by Code'),
          icon: NdIconData.link,
        ),
      ],
    );

    final refreshBtn = NdAsyncButton(
      label: l10n.refresh,
      icon: NdIconData.refresh,
      variant: NdButtonVariant.secondary,
      onPressed: () async {
        try {
          await widget.store.refreshRooms();
        } catch (e) {
          widget.toasts.err(_friendlyError(e, l10n));
        }
      },
    );

    return Container(
      padding: const EdgeInsets.fromLTRB(20, 14, 20, 12),
      color: p.windowBg,
      child: LayoutBuilder(
        builder: (context, constraints) {
          if (constraints.maxWidth < 640) {
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Expanded(child: titleRow),
                    const SizedBox(width: 8),
                    refreshBtn,
                  ],
                ),
                const SizedBox(height: 10),
                SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: tabsBar,
                ),
              ],
            );
          }
          return Row(
            children: [
              Expanded(child: titleRow),
              tabsBar,
              const SizedBox(width: 10),
              refreshBtn,
            ],
          );
        },
      ),
    );
  }

  Widget _buildProfileBar(BuildContext context, NdPalette p, NdL10n l10n) {
    final account = widget.store.engineState.account;
    final hasGuest = widget.store.roomsPayload.guestRoom != null;
    final displayName = _currentDisplayName(widget.store);
    final avatarData = _currentAvatar(widget.store);

    return NdCard(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              _CoopAvatar(
                name: displayName,
                avatarData: avatarData,
                size: 34,
                speaking: _effectiveVoiceState.active &&
                    !_effectiveVoiceState.muted &&
                    _effectiveVoiceState.selfSpeaking,
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Flexible(
                          child: Text(
                            displayName,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: NdTextStyles.ui(
                              fontSize: 13.5,
                              fontWeight: FontWeight.w600,
                              color: p.textPrimary,
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        if (account.loggedIn)
                          NdBadge(
                            label: account.username,
                            tone: NdBadgeTone.cloud,
                            compact: true,
                          )
                        else if (hasGuest)
                          NdBadge(
                            label: l10n.t('访客模式', 'Guest'),
                            tone: NdBadgeTone.ssh,
                            compact: true,
                          )
                        else
                          NdBadge(
                            label: l10n.t('未登录 · 可访客加入', 'Not Signed In · Guest Ready'),
                            tone: NdBadgeTone.neutral,
                            compact: true,
                          ),
                      ],
                    ),
                    const SizedBox(height: 2),
                    Text(
                      account.deviceName.isNotEmpty
                          ? '${account.deviceName}${account.virtualIp.isNotEmpty ? ' · ${account.virtualIp}' : ''}'
                          : l10n.t('自定义联机昵称与矢量徽章头像', 'Customize co-op nickname and vector badge'),
                      style: NdTextStyles.mono(
                        fontSize: 11,
                        color: p.textTertiary,
                      ),
                    ),
                  ],
                ),
              ),
              if (!account.loggedIn) ...[
                NdButton(
                  label: l10n.signInAccount,
                  icon: NdIconData.user,
                  variant: NdButtonVariant.ghost,
                  size: NdButtonSize.small,
                  onPressed: () => widget.store.selectDestination(
                    NdDestination.settings,
                    settingsTab: NdSettingsTab.account,
                  ),
                ),
                const SizedBox(width: 6),
              ],
              NdButton(
                label: _profileEditorOpen ? l10n.close : l10n.editProfile,
                icon: _profileEditorOpen ? NdIconData.close : NdIconData.edit,
                variant: NdButtonVariant.secondary,
                size: NdButtonSize.small,
                onPressed: () {
                  setState(() {
                    _profileEditorOpen = !_profileEditorOpen;
                    if (_profileEditorOpen) {
                      _syncProfileDraftFromStore();
                    }
                  });
                },
              ),
            ],
          ),
          if (_profileEditorOpen) ...[
            const SizedBox(height: 12),
            Divider(height: 1, thickness: 1, color: p.divider),
            const SizedBox(height: 12),
            Row(
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        l10n.t('联机昵称', 'Display Name'),
                        style: NdTextStyles.ui(
                          fontSize: 11.5,
                          fontWeight: FontWeight.w500,
                          color: p.textSecondary,
                        ),
                      ),
                      const SizedBox(height: 5),
                      TextField(
                        controller: _profileNameCtrl,
                        style: NdTextStyles.ui(fontSize: 13, color: p.textPrimary),
                        decoration: InputDecoration(
                          hintText: l10n.t('输入好友可见的昵称', 'Nickname visible to room members'),
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 12),
                NdAsyncButton(
                  label: l10n.save,
                  icon: NdIconData.check,
                  variant: NdButtonVariant.primary,
                  onPressed: () => _saveProfile(l10n),
                ),
              ],
            ),
            const SizedBox(height: 12),
            Text(
              l10n.t('矢量徽章头像', 'Vector Badge Avatar'),
              style: NdTextStyles.ui(
                fontSize: 11.5,
                fontWeight: FontWeight.w500,
                color: p.textSecondary,
              ),
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: _kAvatarPresets.map((preset) {
                final selected = _selectedAvatar == preset.avatarValue;
                return MouseRegion(
                  cursor: SystemMouseCursors.click,
                  child: GestureDetector(
                    onTap: () => setState(() => _selectedAvatar = preset.avatarValue),
                    child: AnimatedContainer(
                      duration: const Duration(milliseconds: 110),
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                      decoration: BoxDecoration(
                        color: selected
                            ? preset.color.withValues(alpha: p.isDark ? 0.22 : 0.14)
                            : p.segmentedBg,
                        borderRadius: NdRadii.controlBorder,
                        border: Border.all(
                          color: selected ? preset.color : p.border,
                          width: selected ? 1.5 : 1,
                        ),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Container(
                            width: 22,
                            height: 22,
                            alignment: Alignment.center,
                            decoration: BoxDecoration(
                              color: preset.color.withValues(alpha: 0.20),
                              shape: BoxShape.circle,
                            ),
                            child: NdIcon(preset.icon, size: 12, color: preset.color),
                          ),
                          const SizedBox(width: 6),
                          Text(
                            l10n.isZh ? preset.labelZh : preset.labelEn,
                            style: NdTextStyles.ui(
                              fontSize: 11.5,
                              fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                              color: selected ? p.textPrimary : p.textSecondary,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                );
              }).toList(growable: false),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildVoiceBar(
    BuildContext context,
    NdPalette p,
    NdL10n l10n,
    CoopRoom activeRoom,
  ) {
    final voice = _effectiveVoiceState;
    final speakingNames = <String>[];
    for (final ip in voice.speakingIps) {
      String? found;
      for (final m in activeRoom.members) {
        if (m.virtualIp == ip) {
          found = m.effectiveName;
          break;
        }
      }
      speakingNames.add(found ?? ip);
    }

    return NdCard(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      backgroundColor: voice.active
          ? p.speaking.withValues(alpha: p.isDark ? 0.10 : 0.07)
          : p.cardBg,
      borderColor: voice.active
          ? p.speaking.withValues(alpha: p.isDark ? 0.42 : 0.34)
          : p.border,
      child: Wrap(
        spacing: 10,
        runSpacing: 8,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              NdIcon(
                voice.active
                    ? (_voiceMuted ? NdIconData.micOff : NdIconData.mic)
                    : NdIconData.wave,
                size: 16,
                color: voice.active
                    ? (_voiceMuted ? p.warning : p.speaking)
                    : p.textSecondary,
              ),
              const SizedBox(width: 8),
              Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    '${l10n.voiceChat} · ${activeRoom.name}',
                    style: NdTextStyles.ui(
                      fontSize: 12.5,
                      fontWeight: FontWeight.w600,
                      color: p.textPrimary,
                    ),
                  ),
                  Text(
                    voice.active
                        ? (voice.micError.isNotEmpty
                            ? l10n.t(
                                '仅收听模式（${voice.micError}）',
                                'Listen-only (${voice.micError})',
                              )
                            : l10n.t(
                                '点对点 24kHz HD 加密语音已开启',
                                '24kHz HD P2P encrypted voice active',
                              ))
                        : l10n.t('点对点 UDP 24kHz 加密语音通道', 'Direct UDP 24kHz voice channel'),
                    style: NdTextStyles.ui(
                      fontSize: 11,
                      color: voice.micError.isNotEmpty ? p.warning : p.textSecondary,
                    ),
                  ),
                ],
              ),
            ],
          ),
          if (voice.active) ...[
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
              decoration: BoxDecoration(
                color: p.speaking.withValues(alpha: p.isDark ? 0.18 : 0.12),
                borderRadius: NdRadii.pillBorder,
                border: Border.all(color: p.speaking.withValues(alpha: 0.35)),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  SpeakingWaveBars(
                    active: speakingNames.isNotEmpty,
                    level: speakingNames.isNotEmpty ? 0.9 : 0.0,
                    height: 12,
                    barWidth: 2,
                    gap: 1.5,
                  ),
                  const SizedBox(width: 6),
                  Text(
                    speakingNames.isNotEmpty
                        ? l10n.t(
                            '正在发言：${speakingNames.join(', ')}',
                            'Speaking: ${speakingNames.join(', ')}',
                          )
                        : l10n.t('监听就绪', 'Listen Ready'),
                    style: NdTextStyles.ui(
                      fontSize: 11,
                      fontWeight: FontWeight.w600,
                      color: p.speaking,
                    ),
                  ),
                ],
              ),
            ),
            NdAsyncButton(
              label: _voiceMuted
                  ? l10n.t('取消静音', 'Unmute')
                  : l10n.t('静音', 'Mute'),
              icon: _voiceMuted ? NdIconData.micOff : NdIconData.mic,
              variant: _voiceMuted ? NdButtonVariant.secondary : NdButtonVariant.ghost,
              size: NdButtonSize.small,
              onPressed: () async {
                final next = !_voiceMuted;
                try {
                  final st = await widget.store.setVoiceMuted(next);
                  if (!mounted) return;
                  setState(() {
                    _voiceMuted = st.muted;
                    _polledVoiceState = st;
                  });
                } catch (e) {
                  widget.toasts.err(_friendlyError(e, l10n));
                }
              },
            ),
            NdAsyncButton(
              label: l10n.t('离开语音', 'Leave'),
              icon: NdIconData.logOut,
              variant: NdButtonVariant.danger,
              size: NdButtonSize.small,
              onPressed: () async {
                try {
                  await widget.store.stopVoice();
                  if (!mounted) return;
                  setState(() {
                    _voiceMuted = false;
                    _polledVoiceState = null;
                  });
                  widget.toasts.info(l10n.t('已离开房间语音', 'Left room voice'));
                } catch (e) {
                  widget.toasts.err(_friendlyError(e, l10n));
                }
              },
            ),
          ] else
            NdAsyncButton(
              label: l10n.startVoice,
              icon: NdIconData.mic,
              variant: NdButtonVariant.primary,
              size: NdButtonSize.small,
              onPressed: () async {
                try {
                  final peerIps = activeRoom.members
                      .where((m) => !m.isSelf && m.online && m.virtualIp.isNotEmpty)
                      .map((m) => m.virtualIp)
                      .toList(growable: false);
                  final st = await widget.store.startVoice(
                    peerIps: peerIps,
                    displayName: _currentDisplayName(widget.store),
                  );
                  if (!mounted) return;
                  setState(() {
                    _voiceMuted = st.muted;
                    _polledVoiceState = st;
                  });
                  widget.toasts.ok(l10n.t('已加入房间语音', 'Joined room voice'));
                } catch (e) {
                  widget.toasts.err(_friendlyError(e, l10n));
                }
              },
            ),
        ],
      ),
    );
  }

  Widget _buildRoomsList(
    BuildContext context,
    NdPalette p,
    NdL10n l10n,
    List<CoopRoom> rooms,
    List<MeshPeer> roomPeers,
  ) {
    if (rooms.isEmpty) {
      return NdCard(
        padding: const EdgeInsets.symmetric(vertical: 28, horizontal: 16),
        child: NdEmptyState(
          icon: NdIconData.gamepad,
          title: l10n.t('暂无游戏联机房间', 'No Co-op Rooms Yet'),
          subtitle: l10n.t(
            '创建一个专属联机房间并暴露游戏端口，或直接输入好友的房间码免登录加入。',
            'Create a private virtual LAN room with exposed game ports, or join a friend\'s room code without signing in.',
          ),
          actions: [
            NdButton(
              label: l10n.createRoom,
              icon: NdIconData.plus,
              variant: NdButtonVariant.primary,
              onPressed: () => setState(() => _tab = _CoopSubTab.create),
            ),
            NdButton(
              label: l10n.t('通过房间码加入', 'Join by Code'),
              icon: NdIconData.link,
              variant: NdButtonVariant.secondary,
              onPressed: () => setState(() => _tab = _CoopSubTab.join),
            ),
          ],
        ),
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: rooms
          .map(
            (room) => Padding(
              padding: const EdgeInsets.only(bottom: 14),
              child: _buildRoomCard(context, p, l10n, room, roomPeers),
            ),
          )
          .toList(growable: false),
    );
  }

  Widget _buildRoomCard(
    BuildContext context,
    NdPalette p,
    NdL10n l10n,
    CoopRoom room,
    List<MeshPeer> roomPeers,
  ) {
    final code = room.roomCode.isNotEmpty ? room.roomCode : room.inviteCode;
    final canManageHost = (room.isHost || room.isOwner) && !room.isGuestViewer;
    final voice = _effectiveVoiceState;

    return NdCard(
      padding: const EdgeInsets.all(16),
      borderColor: room.isActiveOnThisDevice
          ? p.accent.withValues(alpha: p.isDark ? 0.55 : 0.42)
          : p.border,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // Top room header row
          Wrap(
            spacing: 8,
            runSpacing: 8,
            crossAxisAlignment: WrapCrossAlignment.center,
            alignment: WrapAlignment.spaceBetween,
            children: [
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  NdStatusDot(
                    status: room.isActiveOnThisDevice
                        ? NdStatusKind.online
                        : NdStatusKind.checking,
                    glow: room.isActiveOnThisDevice,
                    size: 8,
                  ),
                  const SizedBox(width: 8),
                  Text(
                    room.name.isNotEmpty ? room.name : code,
                    style: NdTextStyles.ui(
                      fontSize: 15,
                      fontWeight: FontWeight.w600,
                      color: p.textPrimary,
                    ),
                  ),
                  if (room.gameName.isNotEmpty) ...[
                    const SizedBox(width: 8),
                    NdBadge(
                      label: room.gameName,
                      icon: NdIconData.gamepad,
                      tone: NdBadgeTone.accent,
                      compact: true,
                    ),
                  ],
                  if (room.isGuestViewer) ...[
                    const SizedBox(width: 6),
                    NdBadge(
                      label: l10n.t('访客', 'Guest'),
                      tone: NdBadgeTone.ssh,
                      compact: true,
                    ),
                  ],
                  if (room.hasPassword) ...[
                    const SizedBox(width: 6),
                    Tooltip(
                      message: l10n.t('房间已设密码保护', 'Password protected'),
                      child: NdIcon(NdIconData.lock, size: 13, color: p.textTertiary),
                    ),
                  ],
                ],
              ),
              Wrap(
                spacing: 6,
                runSpacing: 6,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  if (code.isNotEmpty)
                    NdBriefBusyButton(
                      label: 'Code: $code',
                      feedbackLabel: l10n.copied,
                      icon: NdIconData.copy,
                      variant: NdButtonVariant.secondary,
                      size: NdButtonSize.small,
                      tooltip: l10n.t('复制友好邀请文案', 'Copy invite text'),
                      onPressed: () => unawaited(_copyRoomInvite(room, l10n)),
                    ),
                  if (room.myVirtualIp.isNotEmpty)
                    NdBadge(
                      label: room.myVirtualIp,
                      tone: NdBadgeTone.neutral,
                      mono: true,
                      compact: true,
                    ),
                  if (!room.isGuestViewer)
                    NdAsyncButton(
                      label: room.isActiveOnThisDevice
                          ? l10n.t('断开', 'Disconnect')
                          : l10n.t('连接', 'Connect'),
                      icon: room.isActiveOnThisDevice
                          ? NdIconData.close
                          : NdIconData.network,
                      variant: room.isActiveOnThisDevice
                          ? NdButtonVariant.secondary
                          : NdButtonVariant.primary,
                      size: NdButtonSize.small,
                      onPressed: () async {
                        try {
                          if (room.isActiveOnThisDevice) {
                            await widget.store.deactivateRoom(room.id);
                            widget.toasts.info(l10n.t('已断开房间连接', 'Disconnected from room'));
                          } else {
                            await widget.store.activateRoom(room.id);
                            widget.toasts.ok(l10n.t('已连接到房间「${room.name}」', 'Connected to "${room.name}"'));
                          }
                        } catch (e) {
                          widget.toasts.err(_friendlyError(e, l10n));
                        }
                      },
                    ),
                  if (!room.isOwner || room.isGuestViewer)
                    NdAsyncButton(
                      label: l10n.leaveRoom,
                      icon: NdIconData.logOut,
                      variant: NdButtonVariant.ghost,
                      size: NdButtonSize.small,
                      onPressed: () async {
                        try {
                          await widget.store.leaveRoom(room.id, isGuest: room.isGuestViewer);
                          widget.toasts.info(l10n.t('已退出房间', 'Left room'));
                        } catch (e) {
                          widget.toasts.err(_friendlyError(e, l10n));
                        }
                      },
                    ),
                  if (room.isOwner && !room.isGuestViewer)
                    NdButton(
                      label: l10n.disbandRoom,
                      icon: NdIconData.trash,
                      variant: NdButtonVariant.danger,
                      size: NdButtonSize.small,
                      onPressed: () => unawaited(_confirmAndDisbandRoom(room, l10n)),
                    ),
                ],
              ),
            ],
          ),
          const SizedBox(height: 14),
          if (room.isActiveOnThisDevice &&
              !room.isGuestViewer &&
              roomPeers.isEmpty &&
              !kIsWeb &&
              !Platform.isAndroid &&
              !Platform.isIOS &&
              !widget.store.engineState.localHost.meshRunning) ...[
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
              decoration: BoxDecoration(
                color: p.warning.withValues(alpha: 0.12),
                borderRadius: NdRadii.buttonBorder,
                border: Border.all(color: p.warning.withValues(alpha: 0.35)),
              ),
              child: Row(
                children: [
                  NdIcon(NdIconData.warning, size: 15, color: p.warning),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      !kIsWeb && Platform.isWindows
                          ? l10n.t(
                              '本机联机网络通道尚未启动，可能无法直连房主；点击右侧重试（需允许管理员授权）。',
                              'Local room tunnel is not running yet; click Retry to start it (approve UAC prompt on Windows).',
                            )
                          : l10n.t(
                              '本机联机网络通道尚未启动，可能无法直连房主；点击右侧重试。',
                              'Local room tunnel is not running yet; click Retry to start it.',
                            ),
                      style: NdTextStyles.ui(fontSize: 12, color: p.textPrimary),
                    ),
                  ),
                  const SizedBox(width: 8),
                  NdAsyncButton(
                    label: l10n.t('启动通道', 'Start Tunnel'),
                    size: NdButtonSize.small,
                    variant: NdButtonVariant.primary,
                    onPressed: () async {
                      try {
                        await widget.store.activateRoom(room.id);
                        await widget.store.refreshRooms();
                      } catch (e) {
                        widget.toasts.err(_friendlyError(e, l10n));
                      }
                    },
                  ),
                ],
              ),
            ),
            const SizedBox(height: 12),
          ],
          // Host & Exposed Ports sub-panel
          _buildHostAndPortsPanel(context, p, l10n, room, canManageHost),
          const SizedBox(height: 14),
          // Members list
          _buildMembersPanel(context, p, l10n, room, roomPeers, voice, canManageHost),
        ],
      ),
    );
  }

  Widget _buildHostAndPortsPanel(
    BuildContext context,
    NdPalette p,
    NdL10n l10n,
    CoopRoom room,
    bool canManageHost,
  ) {
    final host = room.host;
    final hostIp = host?.virtualIp ?? '';

    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: p.windowBg,
        borderRadius: NdRadii.controlBorder,
        border: Border.all(color: p.divider),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              NdIcon(NdIconData.crown, size: 14, color: p.warning),
              const SizedBox(width: 6),
              Text(
                l10n.t('联机房主与暴露端口', 'Host & Exposed Ports'),
                style: NdTextStyles.ui(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  color: p.textPrimary,
                ),
              ),
              const SizedBox(width: 8),
              if (host != null) ...[
                Expanded(
                  child: Text(
                    '${host.effectiveName}${host.deviceName.isNotEmpty ? ' · ${host.deviceName}' : ''}${hostIp.isNotEmpty ? ' ($hostIp)' : ''}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: NdTextStyles.mono(
                      fontSize: 11.5,
                      color: p.textSecondary,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                NdBadge(
                  label: host.online ? l10n.online : l10n.offline,
                  tone: host.online ? NdBadgeTone.online : NdBadgeTone.neutral,
                  compact: true,
                ),
              ] else
                const Spacer(),
            ],
          ),
          const SizedBox(height: 10),
          if (room.exposedPorts.isEmpty)
            Text(
              l10n.t(
                '暂未配置暴露端口。房主添加端口后，队友可直接复制地址进入游戏。',
                'No exposed ports yet. Once the host adds a port, teammates can copy the address directly.',
              ),
              style: NdTextStyles.ui(fontSize: 11.5, color: p.textTertiary),
            )
          else
            Column(
              children: room.exposedPorts.map((portItem) {
                final addr = portItem.connectAddress.isNotEmpty
                    ? portItem.connectAddress
                    : (hostIp.isNotEmpty ? '$hostIp:${portItem.port}' : ':${portItem.port}');
                return Padding(
                  padding: const EdgeInsets.only(bottom: 6),
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                    decoration: BoxDecoration(
                      color: p.cardBg,
                      borderRadius: NdRadii.buttonBorder,
                      border: Border.all(color: p.border),
                    ),
                    child: Row(
                      children: [
                        NdBadge(
                          label:
                              '${portItem.protocol.toLowerCase() == 'both' ? 'TCP+UDP' : portItem.protocol.toUpperCase()} :${portItem.port}',
                          tone: NdBadgeTone.cloud,
                          mono: true,
                          compact: true,
                        ),
                        if (portItem.label.isNotEmpty) ...[
                          const SizedBox(width: 8),
                          Text(
                            portItem.label,
                            style: NdTextStyles.ui(
                              fontSize: 12,
                              fontWeight: FontWeight.w500,
                              color: p.textSecondary,
                            ),
                          ),
                        ],
                        const SizedBox(width: 10),
                        Expanded(
                          child: SelectableText(
                            addr,
                            style: NdTextStyles.mono(
                              fontSize: 12,
                              fontWeight: FontWeight.w600,
                              color: p.textPrimary,
                            ),
                          ),
                        ),
                        NdBriefBusyButton(
                          label: l10n.copy,
                          feedbackLabel: l10n.copied,
                          icon: NdIconData.copy,
                          variant: NdButtonVariant.ghost,
                          size: NdButtonSize.small,
                          onPressed: () {
                            unawaited(Clipboard.setData(ClipboardData(text: addr)));
                            widget.toasts.ok(l10n.t('已复制连接地址 $addr', 'Copied $addr'));
                          },
                        ),
                        if (canManageHost) ...[
                          const SizedBox(width: 4),
                          NdButton(
                            icon: NdIconData.close,
                            variant: NdButtonVariant.iconOnly,
                            size: NdButtonSize.small,
                            tooltip: l10n.t('移除端口', 'Remove port'),
                            onPressed: () => unawaited(_removePortFromRoom(room, portItem, l10n)),
                          ),
                        ],
                      ],
                    ),
                  ),
                );
              }).toList(growable: false),
            ),
          if (canManageHost) ...[
            const SizedBox(height: 8),
            Row(
              children: [
                SizedBox(
                  width: 92,
                  child: TextField(
                    controller: _portCtrlFor(room.id),
                    keyboardType: TextInputType.number,
                    style: NdTextStyles.mono(fontSize: 12, color: p.textPrimary),
                    decoration: InputDecoration(
                      hintText: l10n.t('端口', 'Port'),
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Container(
                  height: 32,
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                  decoration: BoxDecoration(
                    color: p.inputBg,
                    borderRadius: NdRadii.controlBorder,
                    border: Border.all(color: p.border),
                  ),
                  child: DropdownButtonHideUnderline(
                    child: DropdownButton<String>(
                      value: _protoFor(room.id),
                      isDense: true,
                      dropdownColor: p.modalBg,
                      style: NdTextStyles.mono(fontSize: 11.5, color: p.textPrimary),
                      items: const <DropdownMenuItem<String>>[
                        DropdownMenuItem<String>(value: 'tcp', child: Text('TCP')),
                        DropdownMenuItem<String>(value: 'udp', child: Text('UDP')),
                        DropdownMenuItem<String>(value: 'both', child: Text('TCP+UDP')),
                      ],
                      onChanged: (v) {
                        if (v != null) {
                          setState(() => _addProtoByRoom[room.id] = v);
                        }
                      },
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: TextField(
                    controller: _labelCtrlFor(room.id),
                    style: NdTextStyles.ui(fontSize: 12, color: p.textPrimary),
                    decoration: InputDecoration(
                      hintText: l10n.t('标签（如 Minecraft）', 'Label (e.g. Minecraft)'),
                    ),
                    onSubmitted: (_) => unawaited(_addPortToRoom(room, l10n)),
                  ),
                ),
                const SizedBox(width: 8),
                NdAsyncButton(
                  label: l10n.t('添加', 'Add'),
                  icon: NdIconData.plus,
                  variant: NdButtonVariant.secondary,
                  onPressed: () => _addPortToRoom(room, l10n),
                ),
              ],
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildMembersPanel(
    BuildContext context,
    NdPalette p,
    NdL10n l10n,
    CoopRoom room,
    List<MeshPeer> roomPeers,
    VoiceState voice,
    bool canManageHost,
  ) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            NdIcon(NdIconData.users, size: 13.5, color: p.textSecondary),
            const SizedBox(width: 6),
            Text(
              l10n.t(
                '成员 (${room.members.length}/${room.maxMembers})',
                'Members (${room.members.length}/${room.maxMembers})',
              ),
              style: NdTextStyles.ui(
                fontSize: 12,
                fontWeight: FontWeight.w600,
                color: p.textSecondary,
              ),
            ),
          ],
        ),
        const SizedBox(height: 8),
        ...room.members.map((member) {
          final isHostMember = member.role.toLowerCase() == 'host' ||
              (room.host != null &&
                  room.host!.deviceId.isNotEmpty &&
                  room.host!.deviceId == member.deviceId);
          final isSpeaking = voice.active &&
              member.virtualIp.isNotEmpty &&
              voice.isSpeaking(member.virtualIp);

          MeshPeer? peer;
          if (member.virtualIp.isNotEmpty) {
            for (final rp in roomPeers) {
              if (rp.ipv4 == member.virtualIp) {
                peer = rp;
                break;
              }
            }
          }

          return Padding(
            padding: const EdgeInsets.only(bottom: 6),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
              decoration: BoxDecoration(
                color: p.windowBg,
                borderRadius: NdRadii.controlBorder,
                border: Border.all(
                  color: isSpeaking ? p.speaking.withValues(alpha: 0.5) : p.divider,
                ),
              ),
              child: Row(
                children: [
                  _CoopAvatar(
                    name: member.effectiveName,
                    avatarData: member.avatar,
                    size: 30,
                    speaking: isSpeaking,
                    isHost: isHostMember,
                  ),
                  const SizedBox(width: 10),
                  NdStatusDot(
                    status: member.online ? NdStatusKind.online : NdStatusKind.offline,
                    glow: member.online,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Wrap(
                          spacing: 6,
                          runSpacing: 4,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          children: [
                            Text(
                              member.effectiveName,
                              style: NdTextStyles.ui(
                                fontSize: 13,
                                fontWeight: FontWeight.w600,
                                color: p.textPrimary,
                              ),
                            ),
                            if (isSpeaking)
                              Container(
                                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                                decoration: BoxDecoration(
                                  color: p.speaking.withValues(alpha: 0.16),
                                  borderRadius: NdRadii.pillBorder,
                                ),
                                child: SpeakingWaveBars(
                                  active: true,
                                  level: voice.levelFor(member.virtualIp).clamp(0.45, 1.0),
                                  height: 10,
                                  barWidth: 2,
                                  gap: 1.5,
                                ),
                              ),
                            if (isHostMember)
                              NdBadge(
                                label: l10n.t('房主', 'Host'),
                                icon: NdIconData.crown,
                                tone: NdBadgeTone.warning,
                                compact: true,
                              ),
                            if (member.isGuest)
                              NdBadge(
                                label: l10n.t('访客', 'Guest'),
                                tone: NdBadgeTone.ssh,
                                compact: true,
                              ),
                          ],
                        ),
                        const SizedBox(height: 2),
                        Text(
                          '${member.deviceName.isNotEmpty ? member.deviceName : member.platform}'
                          '${member.virtualIp.isNotEmpty ? ' · ${member.virtualIp}' : ''}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: NdTextStyles.mono(
                            fontSize: 11,
                            color: p.textTertiary,
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 8),
                  if (member.isSelf)
                    NdBadge(
                      label: l10n.thisDevice,
                      tone: NdBadgeTone.accent,
                      compact: true,
                    )
                  else if (peer != null)
                    NdBadge(
                      label: peer.latencyMs != null
                          ? '${peer.routeBadge} · ${peer.latencyMs!.round()}ms'
                          : peer.routeBadge,
                      tone: peer.isP2p ? NdBadgeTone.online : NdBadgeTone.warning,
                      mono: true,
                      compact: true,
                    )
                  else
                    NdBadge(
                      label: member.online ? l10n.online : l10n.offline,
                      tone: member.online ? NdBadgeTone.online : NdBadgeTone.neutral,
                      compact: true,
                    ),
                  if (canManageHost && !member.isSelf) ...[
                    const SizedBox(width: 6),
                    if (!member.isGuest &&
                        !isHostMember &&
                        member.userId > 0 &&
                        member.deviceId.isNotEmpty &&
                        !const <String>{'ios', 'android'}
                            .contains(member.platform.toLowerCase()))
                      NdAsyncButton(
                        label: l10n.t('设为房主', 'Make Host'),
                        icon: NdIconData.crown,
                        variant: NdButtonVariant.ghost,
                        size: NdButtonSize.small,
                        onPressed: () async {
                          try {
                            await widget.store.transferRoomHost(
                              room.id,
                              userId: member.userId,
                              deviceId: member.deviceId,
                            );
                            widget.toasts.ok(
                              l10n.t('已将房主移交给 ${member.effectiveName}', 'Transferred host to ${member.effectiveName}'),
                            );
                          } catch (e) {
                            widget.toasts.err(_friendlyError(e, l10n));
                          }
                        },
                      ),
                    const SizedBox(width: 4),
                    NdAsyncButton(
                      label: l10n.t('移出', 'Kick'),
                      variant: NdButtonVariant.danger,
                      size: NdButtonSize.small,
                      onPressed: () async {
                        try {
                          await widget.store.kickRoomMember(
                            room.id,
                            userId: member.userId,
                            guestId: member.guestId,
                            deviceId: member.deviceId,
                          );
                          widget.toasts.info(
                            l10n.t('已将 ${member.effectiveName} 移出房间', 'Removed ${member.effectiveName}'),
                          );
                        } catch (e) {
                          widget.toasts.err(_friendlyError(e, l10n));
                        }
                      },
                    ),
                  ],
                ],
              ),
            ),
          );
        }),
      ],
    );
  }

  Widget _buildCreateRoomForm(BuildContext context, NdPalette p, NdL10n l10n) {
    final loggedIn = widget.store.engineState.account.loggedIn;

    return NdCard(
      padding: const EdgeInsets.all(18),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          NdSectionHeader(
            title: l10n.createRoom,
            detail: l10n.t(
              '创建隔离虚拟局域网，支持跨网 P2P 直连联机',
              'Create an isolated P2P virtual LAN for multiplayer games',
            ),
            leading: NdIcon(NdIconData.plus, size: 15, color: p.accent),
          ),
          if (!loggedIn) ...[
            Container(
              padding: const EdgeInsets.all(12),
              margin: const EdgeInsets.only(bottom: 14),
              decoration: BoxDecoration(
                color: p.warning.withValues(alpha: p.isDark ? 0.14 : 0.10),
                borderRadius: NdRadii.controlBorder,
                border: Border.all(color: p.warning.withValues(alpha: 0.36)),
              ),
              child: Row(
                children: [
                  NdIcon(NdIconData.info, size: 15, color: p.warning),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      l10n.t(
                        '创建房间需要登录 NodeDeck 账号（好友加入无需登录）。',
                        'Sign in to create a room (friends can join as guests without signing in).',
                      ),
                      style: NdTextStyles.ui(fontSize: 12, color: p.textPrimary),
                    ),
                  ),
                  const SizedBox(width: 8),
                  NdButton(
                    label: l10n.signInAccount,
                    variant: NdButtonVariant.primary,
                    size: NdButtonSize.small,
                    onPressed: () => widget.store.selectDestination(
                      NdDestination.settings,
                      settingsTab: NdSettingsTab.account,
                    ),
                  ),
                ],
              ),
            ),
          ],
          Text(
            l10n.t('房间名称', 'Room Name'),
            style: NdTextStyles.ui(fontSize: 12, fontWeight: FontWeight.w500, color: p.textSecondary),
          ),
          const SizedBox(height: 6),
          TextField(
            controller: _createNameCtrl,
            style: NdTextStyles.ui(fontSize: 13, color: p.textPrimary),
            decoration: InputDecoration(
              hintText: l10n.t('例如：周末我的世界生存服', 'e.g. Weekend Survival Server'),
            ),
          ),
          const SizedBox(height: 14),
          Text(
            l10n.t('游戏预设', 'Game Preset'),
            style: NdTextStyles.ui(fontSize: 12, fontWeight: FontWeight.w500, color: p.textSecondary),
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: _kGamePresets.map((preset) {
              final selected = _selectedPresetId == preset.id;
              return MouseRegion(
                cursor: SystemMouseCursors.click,
                child: GestureDetector(
                  onTap: () {
                    setState(() {
                      _selectedPresetId = preset.id;
                      _createPortsCtrl.text = preset.portsSpec;
                    });
                  },
                  child: AnimatedContainer(
                    duration: const Duration(milliseconds: 110),
                    padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 6),
                    decoration: BoxDecoration(
                      color: selected
                          ? p.accent.withValues(alpha: p.isDark ? 0.22 : 0.13)
                          : p.segmentedBg,
                      borderRadius: NdRadii.pillBorder,
                      border: Border.all(
                        color: selected ? p.accent : p.border,
                        width: selected ? 1.4 : 1,
                      ),
                    ),
                    child: Text(
                      preset.chipLabel,
                      style: NdTextStyles.mono(
                        fontSize: 11.5,
                        fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                        color: selected ? p.accent : p.textSecondary,
                      ),
                    ),
                  ),
                ),
              );
            }).toList(growable: false),
          ),
          const SizedBox(height: 14),
          Text(
            l10n.t('暴露游戏端口', 'Exposed Ports'),
            style: NdTextStyles.ui(fontSize: 12, fontWeight: FontWeight.w500, color: p.textSecondary),
          ),
          const SizedBox(height: 6),
          TextField(
            controller: _createPortsCtrl,
            style: NdTextStyles.mono(fontSize: 12.5, color: p.textPrimary),
            decoration: InputDecoration(
              hintText: l10n.t(
                '逗号分隔，如 25565/tcp:Minecraft, 8211/udp',
                'Comma-separated, e.g. 25565/tcp:Minecraft, 8211/udp',
              ),
            ),
          ),
          const SizedBox(height: 14),
          Text(
            l10n.t('房间密码（可选）', 'Room Password (Optional)'),
            style: NdTextStyles.ui(fontSize: 12, fontWeight: FontWeight.w500, color: p.textSecondary),
          ),
          const SizedBox(height: 6),
          Row(
            children: [
              Expanded(
                child: TextField(
                  controller: _createPasswordCtrl,
                  obscureText: _createPasswordObscured,
                  style: NdTextStyles.mono(fontSize: 12.5, color: p.textPrimary),
                  decoration: InputDecoration(
                    hintText: l10n.t('留空表示无需密码', 'Leave empty for no password'),
                  ),
                ),
              ),
              const SizedBox(width: 6),
              NdButton(
                icon: _createPasswordObscured ? NdIconData.eye : NdIconData.eyeOff,
                variant: NdButtonVariant.iconOnly,
                onPressed: () => setState(() => _createPasswordObscured = !_createPasswordObscured),
              ),
            ],
          ),
          const SizedBox(height: 18),
          Align(
            alignment: Alignment.centerRight,
            child: NdAsyncButton(
              label: l10n.t('创建房间', 'Create'),
              icon: NdIconData.plus,
              variant: NdButtonVariant.primary,
              enabled: loggedIn,
              onPressed: () => _submitCreateRoom(l10n),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildJoinRoomForm(BuildContext context, NdPalette p, NdL10n l10n) {
    final loggedIn = widget.store.engineState.account.loggedIn;

    return NdCard(
      padding: const EdgeInsets.all(18),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          NdSectionHeader(
            title: l10n.t('通过房间码加入', 'Join by Code'),
            detail: loggedIn
                ? l10n.t('将使用当前登录账号加入房间', 'Joining with your signed-in account')
                : l10n.t('支持免登录访客直连，输入房间码或粘贴邀请链接即可', 'No account required — enter a room code or paste an invite link'),
            leading: NdIcon(NdIconData.link, size: 15, color: p.accent),
          ),
          Text(
            l10n.t('房间码或邀请链接', 'Room Code or Invite Link'),
            style: NdTextStyles.ui(fontSize: 12, fontWeight: FontWeight.w500, color: p.textSecondary),
          ),
          const SizedBox(height: 6),
          TextField(
            controller: _joinCodeCtrl,
            style: NdTextStyles.mono(fontSize: 13, color: p.textPrimary),
            decoration: InputDecoration(
              hintText: l10n.t(
                '输入 6 位房间码或粘贴 nodedeck://room?code=...',
                'Enter room code or paste nodedeck://room?code=...',
              ),
            ),
            onSubmitted: (_) => unawaited(_submitJoinRoom(l10n)),
          ),
          if (!loggedIn) ...[
            const SizedBox(height: 14),
            Text(
              l10n.t('访客昵称', 'Guest Nickname'),
              style: NdTextStyles.ui(fontSize: 12, fontWeight: FontWeight.w500, color: p.textSecondary),
            ),
            const SizedBox(height: 6),
            TextField(
              controller: _joinGuestNameCtrl,
              style: NdTextStyles.ui(fontSize: 13, color: p.textPrimary),
              decoration: InputDecoration(
                hintText: l10n.t('例如：Alex（留空将使用设备名）', 'e.g. Alex (defaults to device name)'),
              ),
            ),
          ],
          const SizedBox(height: 14),
          Text(
            l10n.t('房间密码（如房主已设置）', 'Room Password (Optional)'),
            style: NdTextStyles.ui(fontSize: 12, fontWeight: FontWeight.w500, color: p.textSecondary),
          ),
          const SizedBox(height: 6),
          Row(
            children: [
              Expanded(
                child: TextField(
                  controller: _joinPasswordCtrl,
                  obscureText: _joinPasswordObscured,
                  style: NdTextStyles.mono(fontSize: 12.5, color: p.textPrimary),
                  decoration: InputDecoration(
                    hintText: l10n.t('无密码可留空', 'Leave blank if none'),
                  ),
                  onSubmitted: (_) => unawaited(_submitJoinRoom(l10n)),
                ),
              ),
              const SizedBox(width: 6),
              NdButton(
                icon: _joinPasswordObscured ? NdIconData.eye : NdIconData.eyeOff,
                variant: NdButtonVariant.iconOnly,
                onPressed: () => setState(() => _joinPasswordObscured = !_joinPasswordObscured),
              ),
            ],
          ),
          const SizedBox(height: 18),
          Align(
            alignment: Alignment.centerRight,
            child: NdAsyncButton(
              label: loggedIn ? l10n.joinRoom : l10n.guestJoin,
              icon: NdIconData.network,
              variant: NdButtonVariant.primary,
              onPressed: () => _submitJoinRoom(l10n),
            ),
          ),
        ],
      ),
    );
  }
}

/// Renders either a vector `badge:<icon>:<hex>` avatar with speaking ring or
/// delegates to [SpeakingAvatarPulse] for base64/default avatars.
class _CoopAvatar extends StatelessWidget {
  const _CoopAvatar({
    required this.name,
    this.avatarData,
    this.speaking = false,
    this.size = 34.0,
    this.isHost = false,
  });

  final String name;
  final String? avatarData;
  final bool speaking;
  final double size;
  final bool isHost;

  static (NdIconData, Color)? _parseVectorBadge(String? raw) {
    final s = (raw ?? '').trim();
    if (!s.startsWith('badge:')) return null;
    final parts = s.split(':');
    if (parts.length < 3) return null;
    final iconKey = parts[1].trim().toLowerCase();
    final hexRaw = parts[2].trim().replaceFirst('#', '');
    final parsedInt = hexRaw.length == 6 ? int.tryParse('FF$hexRaw', radix: 16) : null;
    final parsedColor = parsedInt != null ? Color(parsedInt) : null;
    for (final preset in _kAvatarPresets) {
      if (preset.key == iconKey) {
        return (preset.icon, parsedColor ?? preset.color);
      }
    }
    return null;
  }

  @override
  Widget build(BuildContext context) {
    final parsed = _parseVectorBadge(avatarData);
    if (parsed == null) {
      return SpeakingAvatarPulse(
        name: name,
        avatarData: avatarData,
        speaking: speaking,
        size: size,
        isHost: isHost,
      );
    }

    final (icon, color) = parsed;
    final p = context.nd;
    return SizedBox(
      width: size,
      height: size,
      child: Stack(
        alignment: Alignment.center,
        children: [
          SpeakingAvatarPulse(
            name: name,
            speaking: speaking,
            size: size,
            isHost: isHost,
          ),
          Container(
            width: size - (speaking ? 4 : 2),
            height: size - (speaking ? 4 : 2),
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: Color.alphaBlend(
                color.withValues(alpha: p.isDark ? 0.28 : 0.16),
                p.cardBg,
              ),
              shape: BoxShape.circle,
            ),
            child: NdIcon(
              icon,
              size: size * 0.48,
              color: color,
            ),
          ),
        ],
      ),
    );
  }
}
