import 'dart:async';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:nodedeck_client/nodedeck_client.dart';
import 'package:nodedeck_ui/nodedeck_ui.dart';

/// Calm, ToDesk/RustDesk-inspired Remote Assistance inline workspace.
///
/// Card 1 hosts temporary remote assistance for this device with revocable
/// single-session permissions; Card 2 inspects and connects to a partner's
/// device (supporting both signed-in and zero-account guest collaborators).
class RemoteAssistView extends StatefulWidget {
  const RemoteAssistView({
    super.key,
    required this.store,
    required this.toasts,
  });

  final NdAppStore store;
  final NdToastController toasts;

  @override
  State<RemoteAssistView> createState() => _RemoteAssistViewState();
}

class _RemoteAssistViewState extends State<RemoteAssistView> {
  Timer? _pollTimer;

  bool _codeVisible = true;
  bool _togglingHost = false;
  CollabSession? _lastHostedSession;

  late final TextEditingController _partnerInputCtrl;
  late final TextEditingController _guestNameCtrl;
  CollabInspectResult? _inspected;
  String _inspectedRawInput = '';

  @override
  void initState() {
    super.initState();
    _partnerInputCtrl = TextEditingController();
    _guestNameCtrl = TextEditingController();

    _consumePendingCollabCode(fromInitState: true);
    widget.store.addListener(_onStoreChanged);
    unawaited(widget.store.refreshRooms(silent: true));
    _pollTimer = Timer.periodic(const Duration(seconds: 4), (_) {
      if (mounted) {
        unawaited(widget.store.refreshRooms(silent: true));
      }
    });
  }

  @override
  void didUpdateWidget(covariant RemoteAssistView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.store != widget.store) {
      oldWidget.store.removeListener(_onStoreChanged);
      widget.store.addListener(_onStoreChanged);
      _consumePendingCollabCode();
    }
  }

  void _onStoreChanged() {
    if (!mounted) return;
    _consumePendingCollabCode();
  }

  void _consumePendingCollabCode({bool fromInitState = false}) {
    final pending = widget.store.pendingCollabCode?.trim() ?? '';
    if (pending.isEmpty) return;

    _partnerInputCtrl.text = pending;
    _partnerInputCtrl.selection = TextSelection.collapsed(offset: pending.length);
    if (_inspected != null || _inspectedRawInput.isNotEmpty) {
      if (fromInitState) {
        _inspected = null;
        _inspectedRawInput = '';
      } else if (mounted) {
        setState(() {
          _inspected = null;
          _inspectedRawInput = '';
        });
      }
    }

    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (widget.store.pendingCollabCode?.trim() == pending) {
        widget.store.clearPendingCollabCode();
      }
    });
  }

  @override
  void dispose() {
    widget.store.removeListener(_onStoreChanged);
    _pollTimer?.cancel();
    _partnerInputCtrl.dispose();
    _guestNameCtrl.dispose();
    super.dispose();
  }

  String _friendlyError(Object e, NdL10n l10n) {
    if (e is EngineApiException) return e.message;
    return l10n.t('操作失败：$e', 'Operation failed: $e');
  }

  String _formatAssistCode(String raw) {
    final cleaned = raw.trim().toUpperCase().replaceAll(RegExp(r'\s+'), '');
    if (cleaned.isEmpty) return '';
    if (cleaned.startsWith('C-')) {
      final body = cleaned.substring(2).replaceAll('-', '');
      if (body.length > 4) {
        return 'C-${body.substring(0, 4)} ${body.substring(4)}';
      }
      return 'C-$body';
    }
    if (cleaned.length == 8) {
      return 'C-${cleaned.substring(0, 4)} ${cleaned.substring(4)}';
    }
    return cleaned;
  }

  String _localDeviceName(NdAppStore store) {
    final acctName = store.engineState.account.deviceName.trim();
    if (acctName.isNotEmpty) return acctName;
    for (final h in store.engineState.hosts) {
      if (store.capabilitiesFor(h).isSelf && h.alias.isNotEmpty) {
        return h.alias;
      }
    }
    return store.l10n.thisDevice;
  }

  bool _isHostingRoom(CoopRoom? room) {
    if (room == null) return false;
    return !room.isGuestViewer &&
        (room.isHost || room.myRole.toLowerCase() == 'host' || room.isOwner);
  }

  String _buildFriendlyShareText({
    required NdL10n l10n,
    required String deviceName,
    required String rawCode,
    required String shareUrl,
  }) {
    final formatted = _formatAssistCode(rawCode);
    final link = shareUrl.isNotEmpty
        ? shareUrl
        : 'nodedeck://collab?code=${rawCode.trim()}';
    if (l10n.isZh) {
      return '我邀请你通过 NodeDeck 远程协助「$deviceName」，打开链接或输入邀请码 $formatted 即可临时连接（断开即收回权限）：$link';
    }
    return 'I\'m inviting you to remotely assist "$deviceName" via NodeDeck. Open the link or enter code $formatted for temporary access (revoked on disconnect): $link';
  }

  Future<void> _setHostingEnabled(bool enabled, CoopRoom? currentCollab, NdL10n l10n) async {
    if (_togglingHost) return;
    setState(() => _togglingHost = true);
    try {
      if (enabled) {
        final session = await widget.store.createCollab(
          title: _localDeviceName(widget.store),
        );
        if (!mounted) return;
        setState(() {
          _lastHostedSession = session;
          _codeVisible = true;
        });
        widget.toasts.ok(
          l10n.t('本机远程协助已开启，可复制协助码分享给对方', 'Remote assistance enabled'),
        );
      } else {
        await widget.store.endCollab(roomId: currentCollab?.id ?? '');
        if (!mounted) return;
        setState(() => _lastHostedSession = null);
        widget.toasts.info(
          l10n.t('已断开并收回远程协助权限', 'Disconnected and revoked remote access'),
        );
      }
    } catch (e) {
      widget.toasts.err(_friendlyError(e, l10n));
    } finally {
      if (mounted) {
        setState(() => _togglingHost = false);
      }
    }
  }

  Future<void> _regenerateCode(CoopRoom? currentCollab, NdL10n l10n) async {
    if (_togglingHost) return;
    setState(() => _togglingHost = true);
    try {
      if (currentCollab != null) {
        await widget.store.endCollab(roomId: currentCollab.id);
        if (mounted) setState(() => _lastHostedSession = null);
      }
      final session = await widget.store.createCollab(
        title: _localDeviceName(widget.store),
      );
      if (!mounted) return;
      setState(() {
        _lastHostedSession = session;
        _codeVisible = true;
      });
      widget.toasts.ok(l10n.t('已重新生成临时协助码', 'Generated a new temporary code'));
    } catch (e) {
      widget.toasts.err(_friendlyError(e, l10n));
    } finally {
      if (mounted) setState(() => _togglingHost = false);
    }
  }

  Future<void> _inspectPartnerInput(NdL10n l10n) async {
    final raw = _partnerInputCtrl.text.trim();
    if (raw.isEmpty) {
      widget.toasts.err(
        l10n.t('请输入对方协助码或粘贴邀请链接', 'Enter a temporary code or paste an invite link'),
      );
      return;
    }
    try {
      final result = await widget.store.inspectCollab(raw);
      if (!mounted) return;
      setState(() {
        _inspected = result;
        _inspectedRawInput = raw;
      });
    } catch (e) {
      widget.toasts.err(_friendlyError(e, l10n));
    }
  }

  Future<void> _connectToInspectedPartner(NdL10n l10n) async {
    final info = _inspected;
    if (info == null) return;
    final input = info.inviteCode.isNotEmpty ? info.inviteCode : _inspectedRawInput;
    try {
      await widget.store.acceptCollab(
        input,
        guestName: _guestNameCtrl.text.trim(),
        serverUrl: info.serverUrl,
      );
      final msg = await widget.store.launchCollabStream();
      if (!mounted) return;
      setState(() {
        _inspected = null;
        _inspectedRawInput = '';
        _partnerInputCtrl.clear();
      });
      widget.toasts.ok(
        msg.isNotEmpty
            ? msg
            : l10n.t('正在打开对方远程桌面…', 'Opening partner remote desktop…'),
      );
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
        final account = widget.store.engineState.account;
        final isMobileClient = widget.store.isMobileClient;
        final collab = widget.store.roomsPayload.activeCollabRoom;
        final isHosting = _isHostingRoom(collab);
        final isAssisting = collab != null && !isHosting;

        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _buildHeader(context, p, l10n),
            Divider(height: 1, thickness: 1, color: p.divider),
            Expanded(
              child: SingleChildScrollView(
                padding: const EdgeInsets.all(20),
                child: Align(
                  alignment: Alignment.topCenter,
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 880),
                    child: isMobileClient
                        ? NdCard(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Row(
                                  children: [
                                    NdIcon(NdIconData.assist, size: 18, color: p.accent),
                                    const SizedBox(width: 8),
                                    Expanded(
                                      child: Text(
                                        l10n.t(
                                          '远程协助暂仅支持桌面端',
                                          'Remote Assist Requires Desktop',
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
                                    '远程协助依赖桌面端隔离隧道与被控串流服务，当前请在 macOS / Windows / Linux 桌面版中使用。',
                                    'Remote Assist requires desktop isolated tunneling and host streaming. Please use NodeDeck Desktop on macOS, Windows, or Linux.',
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
                              _buildThisDeviceCard(
                                context,
                                p,
                                l10n,
                                account: account,
                                collab: isHosting ? collab : null,
                                isHosting: isHosting,
                              ),
                              const SizedBox(height: 16),
                              if (!isHosting)
                                _buildPartnerCard(
                                  context,
                                  p,
                                  l10n,
                                  account: account,
                                  collab: isAssisting ? collab : null,
                                  isAssisting: isAssisting,
                                )
                              else
                                NdCard(
                                  child: Text(
                                    l10n.t(
                                      '本机正在共享屏幕供他人协助。如需连接他人设备，请先停止当前协助会话。',
                                      'This device is currently hosting an assist session. Stop hosting before connecting to another device.',
                                    ),
                                    style: NdTextStyles.ui(
                                      fontSize: 12.5,
                                      color: p.textSecondary,
                                    ),
                                  ),
                                ),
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

  Widget _buildHeader(BuildContext context, NdPalette p, NdL10n l10n) {
    return Container(
      padding: const EdgeInsets.fromLTRB(20, 14, 20, 12),
      color: p.windowBg,
      child: Row(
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
            child: NdIcon(NdIconData.assist, size: 17, color: p.accent),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  l10n.t('远程协助', 'Remote Assistance'),
                  style: NdTextStyles.ui(
                    fontSize: 16,
                    fontWeight: FontWeight.w600,
                    color: p.textPrimary,
                  ),
                ),
                Text(
                  l10n.t(
                    '一次性临时授权，隔离通道直连，断开后立即收回访问权限',
                    'One-time temporary access over an isolated tunnel — revoked immediately on disconnect',
                  ),
                  style: NdTextStyles.ui(
                    fontSize: 11.5,
                    color: p.textSecondary,
                  ),
                ),
              ],
            ),
          ),
          NdAsyncButton(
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
          ),
        ],
      ),
    );
  }

  Widget _buildThisDeviceCard(
    BuildContext context,
    NdPalette p,
    NdL10n l10n, {
    required AccountState account,
    required CoopRoom? collab,
    required bool isHosting,
  }) {
    final deviceName = _localDeviceName(widget.store);
    final deviceAddress = (collab?.host?.virtualIp.isNotEmpty ?? false)
        ? collab!.host!.virtualIp
        : account.virtualIp;

    final rawCode = isHosting
        ? (collab!.inviteCode.isNotEmpty
            ? collab.inviteCode
            : (collab.roomCode.isNotEmpty
                ? collab.roomCode
                : (_lastHostedSession?.inviteCode ?? '')))
        : '';
    final shareUrl = isHosting
        ? (collab!.shareUrl.isNotEmpty
            ? collab.shareUrl
            : (_lastHostedSession?.shareUrl ?? ''))
        : '';
    final formattedCode = _formatAssistCode(rawCode);

    // Determine connected partner if any
    final connectedPeer = collab?.collabPeer;
    CoopMember? remoteMember;
    if (collab != null) {
      for (final m in collab.members) {
        if (!m.isSelf && m.online) {
          remoteMember = m;
          break;
        }
      }
    }
    final hasConnectedPartner = (connectedPeer != null &&
            (connectedPeer.username.isNotEmpty || connectedPeer.deviceName.isNotEmpty)) ||
        remoteMember != null;

    final partnerName = connectedPeer != null && connectedPeer.username.isNotEmpty
        ? connectedPeer.username
        : (remoteMember?.effectiveName ?? '');
    final partnerDevice = connectedPeer != null && connectedPeer.deviceName.isNotEmpty
        ? connectedPeer.deviceName
        : (remoteMember?.deviceName ?? '');
    final partnerPlatform = connectedPeer != null && connectedPeer.platform.isNotEmpty
        ? connectedPeer.platform
        : (remoteMember?.platform ?? '');

    return NdCard(
      padding: const EdgeInsets.all(18),
      borderColor: isHosting
          ? p.accent.withValues(alpha: p.isDark ? 0.50 : 0.38)
          : p.border,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // Top row: Device name + Allow Remote Assistance switch (or Sign in to Host)
          Wrap(
            spacing: 12,
            runSpacing: 10,
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Container(
                    width: 34,
                    height: 34,
                    alignment: Alignment.center,
                    decoration: BoxDecoration(
                      color: p.segmentedBg,
                      borderRadius: NdRadii.cardBorder,
                      border: Border.all(color: p.border),
                    ),
                    child: NdIcon(NdIconData.desktop, size: 17, color: p.textPrimary),
                  ),
                  const SizedBox(width: 10),
                  Flexible(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Wrap(
                          spacing: 8,
                          runSpacing: 4,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          children: [
                            Text(
                              l10n.t('本机协助', 'This Device'),
                              style: NdTextStyles.ui(
                                fontSize: 14,
                                fontWeight: FontWeight.w600,
                                color: p.textPrimary,
                              ),
                            ),
                            NdBadge(
                              label: deviceName,
                              tone: NdBadgeTone.neutral,
                              compact: true,
                            ),
                          ],
                        ),
                        const SizedBox(height: 2),
                        Text(
                          account.loggedIn
                              ? l10n.t(
                                  '开启后生成临时协助码，邀请他人远程协助本机',
                                  'Enable to generate a temporary code for someone to assist this device',
                                )
                              : l10n.t(
                                  '登录账号后即可作为被协助端发起临时远程协助',
                                  'Sign in to host temporary remote assistance on this device',
                                ),
                          style: NdTextStyles.ui(fontSize: 11.5, color: p.textSecondary),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              if (account.loggedIn)
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      l10n.t('允许远程协助', 'Allow Remote Assistance'),
                      style: NdTextStyles.ui(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w500,
                        color: isHosting ? p.accent : p.textSecondary,
                      ),
                    ),
                    const SizedBox(width: 8),
                    if (_togglingHost)
                      SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(
                          strokeWidth: 2,
                          valueColor: AlwaysStoppedAnimation<Color>(p.accent),
                        ),
                      )
                    else
                      Switch(
                        value: isHosting,
                        onChanged: (next) => unawaited(_setHostingEnabled(next, collab, l10n)),
                      ),
                  ],
                )
              else
                NdButton(
                  label: l10n.t('登录以发起协助', 'Sign in to Host'),
                  icon: NdIconData.user,
                  variant: NdButtonVariant.primary,
                  onPressed: () => widget.store.selectDestination(
                    NdDestination.settings,
                    settingsTab: NdSettingsTab.account,
                  ),
                ),
            ],
          ),
          const SizedBox(height: 16),
          // 2-col layout: Device Address | Temporary Code
          LayoutBuilder(
            builder: (context, constraints) {
              final stackVertically = constraints.maxWidth < 560;
              final addressBox = Container(
                padding: const EdgeInsets.all(14),
                decoration: BoxDecoration(
                  color: p.windowBg,
                  borderRadius: NdRadii.controlBorder,
                  border: Border.all(color: p.divider),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      l10n.t('本机设备地址', 'Device Address'),
                      style: NdTextStyles.ui(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w500,
                        color: p.textTertiary,
                      ),
                    ),
                    const SizedBox(height: 8),
                    Row(
                      children: [
                        Expanded(
                          child: SelectableText(
                            deviceAddress.isNotEmpty ? deviceAddress : '—',
                            style: NdTextStyles.mono(
                              fontSize: 20,
                              fontWeight: FontWeight.w600,
                              color: deviceAddress.isNotEmpty
                                  ? p.textPrimary
                                  : p.textTertiary,
                              letterSpacing: 0.4,
                            ),
                          ),
                        ),
                        if (deviceAddress.isNotEmpty)
                          NdBriefBusyButton(
                            icon: NdIconData.copy,
                            variant: NdButtonVariant.iconOnly,
                            size: NdButtonSize.small,
                            tooltip: l10n.copy,
                            onPressed: () {
                              unawaited(Clipboard.setData(ClipboardData(text: deviceAddress)));
                              widget.toasts.ok(l10n.t('已复制设备地址', 'Device address copied'));
                            },
                          ),
                      ],
                    ),
                    const SizedBox(height: 6),
                    Text(
                      deviceAddress.isNotEmpty
                          ? l10n.t('组网虚拟地址 · 自动加密隧道', 'Virtual mesh address · Encrypted tunnel')
                          : l10n.t('登录组网后自动分配', 'Assigned automatically when signed in'),
                      style: NdTextStyles.ui(fontSize: 11, color: p.textTertiary),
                    ),
                  ],
                ),
              );

              final codeBox = Container(
                padding: const EdgeInsets.all(14),
                decoration: BoxDecoration(
                  color: p.windowBg,
                  borderRadius: NdRadii.controlBorder,
                  border: Border.all(
                    color: isHosting
                        ? p.accent.withValues(alpha: p.isDark ? 0.42 : 0.30)
                        : p.divider,
                  ),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Text(
                          l10n.t('临时协助码', 'Temporary Code'),
                          style: NdTextStyles.ui(
                            fontSize: 11.5,
                            fontWeight: FontWeight.w500,
                            color: p.textTertiary,
                          ),
                        ),
                        const Spacer(),
                        if (isHosting) ...[
                          NdButton(
                            icon: _codeVisible ? NdIconData.eyeOff : NdIconData.eye,
                            variant: NdButtonVariant.iconOnly,
                            size: NdButtonSize.small,
                            tooltip: _codeVisible
                                ? l10n.t('隐藏协助码', 'Hide code')
                                : l10n.t('显示协助码', 'Show code'),
                            onPressed: () => setState(() => _codeVisible = !_codeVisible),
                          ),
                          const SizedBox(width: 2),
                          NdAsyncButton(
                            icon: NdIconData.refresh,
                            variant: NdButtonVariant.iconOnly,
                            size: NdButtonSize.small,
                            tooltip: l10n.t('重新生成临时码', 'Regenerate code'),
                            onPressed: () => _regenerateCode(collab, l10n),
                          ),
                        ],
                      ],
                    ),
                    const SizedBox(height: 6),
                    SelectableText(
                      isHosting && formattedCode.isNotEmpty
                          ? (_codeVisible ? formattedCode : 'C-•••• ••••')
                          : '— — — —',
                      style: NdTextStyles.mono(
                        fontSize: 22,
                        fontWeight: FontWeight.w700,
                        color: isHosting ? p.accent : p.textTertiary,
                        letterSpacing: 1.0,
                      ),
                    ),
                    const SizedBox(height: 10),
                    NdBriefBusyButton(
                      label: l10n.t('复制并分享邀请', 'Copy & Share'),
                      feedbackLabel: l10n.t('已复制邀请文案', 'Invite Copied'),
                      icon: NdIconData.copy,
                      variant: NdButtonVariant.primary,
                      expand: true,
                      onPressed: isHosting && rawCode.isNotEmpty
                          ? () {
                              final text = _buildFriendlyShareText(
                                l10n: l10n,
                                deviceName: deviceName,
                                rawCode: rawCode,
                                shareUrl: shareUrl,
                              );
                              unawaited(Clipboard.setData(ClipboardData(text: text)));
                              widget.toasts.ok(
                                l10n.t('已复制远程协助邀请信息，可直接发送给对方', 'Invite copied — ready to share'),
                              );
                            }
                          : null,
                    ),
                  ],
                ),
              );

              if (stackVertically) {
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    addressBox,
                    const SizedBox(height: 12),
                    codeBox,
                  ],
                );
              }

              return IntrinsicHeight(
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Expanded(child: addressBox),
                    const SizedBox(width: 12),
                    Expanded(child: codeBox),
                  ],
                ),
              );
            },
          ),
          // Active Hosting Strip
          if (isHosting && collab != null) ...[
            const SizedBox(height: 14),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
              decoration: BoxDecoration(
                color: (hasConnectedPartner ? p.online : p.accent)
                    .withValues(alpha: p.isDark ? 0.14 : 0.08),
                borderRadius: NdRadii.controlBorder,
                border: Border.all(
                  color: (hasConnectedPartner ? p.online : p.accent)
                      .withValues(alpha: p.isDark ? 0.36 : 0.26),
                ),
              ),
              child: Row(
                children: [
                  NdStatusDot(
                    status: hasConnectedPartner ? NdStatusKind.online : NdStatusKind.warning,
                    glow: hasConnectedPartner,
                    size: 8,
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          hasConnectedPartner
                              ? l10n.t(
                                  '协作者已连接：$partnerName',
                                  'Partner Connected: $partnerName',
                                )
                              : l10n.t(
                                  '等待协作者输入临时码连接…',
                                  'Waiting for partner to connect…',
                                ),
                          style: NdTextStyles.ui(
                            fontSize: 12.5,
                            fontWeight: FontWeight.w600,
                            color: p.textPrimary,
                          ),
                        ),
                        if (hasConnectedPartner && (partnerDevice.isNotEmpty || partnerPlatform.isNotEmpty))
                          Text(
                            [partnerDevice, partnerPlatform]
                                .where((s) => s.isNotEmpty)
                                .join(' · '),
                            style: NdTextStyles.mono(fontSize: 11, color: p.textSecondary),
                          )
                        else
                          Text(
                            l10n.t(
                              '对方无需登录账号，输入协助码后即可接入本机桌面',
                              'Partner does not need an account — entering the code connects directly',
                            ),
                            style: NdTextStyles.ui(fontSize: 11, color: p.textSecondary),
                          ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 10),
                  NdAsyncButton(
                    label: l10n.t('断开并收回权限', 'Disconnect & Revoke'),
                    icon: NdIconData.shield,
                    variant: NdButtonVariant.danger,
                    size: NdButtonSize.small,
                    onPressed: () => _setHostingEnabled(false, collab, l10n),
                  ),
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildPartnerCard(
    BuildContext context,
    NdPalette p,
    NdL10n l10n, {
    required AccountState account,
    required CoopRoom? collab,
    required bool isAssisting,
  }) {
    final hostInfo = collab?.host;
    return NdCard(
      padding: const EdgeInsets.all(18),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          NdSectionHeader(
            title: l10n.t('连接对方设备', 'Connect to Partner'),
            detail: l10n.t(
              '输入临时协助码或直接粘贴整段分享文案',
              'Enter a temporary code or paste the shared invite text/link',
            ),
            leading: NdIcon(NdIconData.link, size: 15, color: p.accent),
          ),
          // Active Assistant Strip when connected
          if (isAssisting && collab != null) ...[
            Container(
              padding: const EdgeInsets.all(12),
              margin: const EdgeInsets.only(bottom: 14),
              decoration: BoxDecoration(
                color: p.online.withValues(alpha: p.isDark ? 0.14 : 0.08),
                borderRadius: NdRadii.controlBorder,
                border: Border.all(
                  color: p.online.withValues(alpha: p.isDark ? 0.40 : 0.30),
                ),
              ),
              child: Row(
                children: [
                  NdStatusDot(status: NdStatusKind.online, glow: true, size: 8),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          hostInfo != null && hostInfo.deviceName.isNotEmpty
                              ? '${hostInfo.deviceName} (${hostInfo.effectiveName})'
                              : (collab.name.isNotEmpty
                                  ? collab.name
                                  : l10n.t('已连接到远程协助主机', 'Connected to Partner Device')),
                          style: NdTextStyles.ui(
                            fontSize: 13,
                            fontWeight: FontWeight.w600,
                            color: p.textPrimary,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          [
                            if (hostInfo?.platform.isNotEmpty ?? false) hostInfo!.platform,
                            if (hostInfo?.virtualIp.isNotEmpty ?? false) hostInfo!.virtualIp,
                          ].join(' · '),
                          style: NdTextStyles.mono(fontSize: 11.5, color: p.textSecondary),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 10),
                  NdAsyncButton(
                    label: l10n.t('打开桌面', 'Open Desktop'),
                    icon: NdIconData.playDisplay,
                    variant: NdButtonVariant.primary,
                    onPressed: () async {
                      try {
                        final msg = await widget.store.launchCollabStream();
                        widget.toasts.ok(
                          msg.isNotEmpty
                              ? msg
                              : l10n.t('正在打开协作桌面…', 'Launching partner desktop…'),
                        );
                      } catch (e) {
                        widget.toasts.err(_friendlyError(e, l10n));
                      }
                    },
                  ),
                  const SizedBox(width: 8),
                  NdAsyncButton(
                    label: l10n.t('断开', 'Disconnect'),
                    icon: NdIconData.close,
                    variant: NdButtonVariant.danger,
                    onPressed: () async {
                      try {
                        await widget.store.endCollab(roomId: collab.id);
                        widget.toasts.info(l10n.t('已断开远程协助连接', 'Disconnected from partner'));
                      } catch (e) {
                        widget.toasts.err(_friendlyError(e, l10n));
                      }
                    },
                  ),
                ],
              ),
            ),
          ],
          // Single-line input + Inspect / Connect button
          Row(
            children: [
              Expanded(
                child: TextField(
                  controller: _partnerInputCtrl,
                  style: NdTextStyles.mono(fontSize: 13, color: p.textPrimary),
                  decoration: InputDecoration(
                    hintText: l10n.t(
                      '输入 C-XXXX XXXX 或直接粘贴好友分享的链接/文本',
                      'Enter C-XXXX XXXX or paste shared invite link / text',
                    ),
                  ),
                  onChanged: (_) {
                    if (_inspected != null) {
                      setState(() => _inspected = null);
                    }
                  },
                  onSubmitted: (_) => unawaited(_inspectPartnerInput(l10n)),
                ),
              ),
              const SizedBox(width: 10),
              NdAsyncButton(
                label: l10n.t('识别 / 连接', 'Inspect / Connect'),
                icon: NdIconData.search,
                variant: NdButtonVariant.primary,
                onPressed: () => _inspectPartnerInput(l10n),
              ),
            ],
          ),
          // Inline Inspect Preview Card
          if (_inspected != null) ...[
            const SizedBox(height: 14),
            _buildInspectPreviewCard(context, p, l10n, _inspected!, account),
          ],
        ],
      ),
    );
  }

  Widget _buildInspectPreviewCard(
    BuildContext context,
    NdPalette p,
    NdL10n l10n,
    CollabInspectResult info,
    AccountState account,
  ) {
    final codeDisplay = _formatAssistCode(info.inviteCode);
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: p.windowBg,
        borderRadius: NdRadii.cardBorder,
        border: Border.all(
          color: p.accent.withValues(alpha: p.isDark ? 0.45 : 0.34),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Container(
                width: 32,
                height: 32,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: p.accent.withValues(alpha: p.isDark ? 0.18 : 0.12),
                  borderRadius: NdRadii.controlBorder,
                ),
                child: NdIcon(NdIconData.desktop, size: 16, color: p.accent),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      info.hostDeviceName.isNotEmpty
                          ? info.hostDeviceName
                          : (info.roomName.isNotEmpty
                              ? info.roomName
                              : l10n.t('远程协助设备', 'Remote Assist Host')),
                      style: NdTextStyles.ui(
                        fontSize: 13.5,
                        fontWeight: FontWeight.w600,
                        color: p.textPrimary,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      [
                        if (info.inviterUsername.isNotEmpty)
                          l10n.t('发起人：${info.inviterUsername}', 'Inviter: ${info.inviterUsername}'),
                        if (info.hostPlatform.isNotEmpty) info.hostPlatform,
                      ].join(' · '),
                      style: NdTextStyles.ui(fontSize: 11.5, color: p.textSecondary),
                    ),
                  ],
                ),
              ),
              if (codeDisplay.isNotEmpty)
                NdBadge(
                  label: codeDisplay,
                  tone: NdBadgeTone.accent,
                  mono: true,
                  compact: true,
                ),
            ],
          ),
          if (!account.loggedIn) ...[
            const SizedBox(height: 12),
            Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  l10n.t('你的昵称（可选，无需登录）', 'Your Name (Optional, No Account Needed)'),
                  style: NdTextStyles.ui(fontSize: 11.5, color: p.textSecondary),
                ),
                const SizedBox(height: 5),
                TextField(
                  controller: _guestNameCtrl,
                  style: NdTextStyles.ui(fontSize: 12.5, color: p.textPrimary),
                  decoration: InputDecoration(
                    hintText: l10n.t('例如：技术支持 / 协作者', 'e.g. Support / Helper'),
                  ),
                ),
              ],
            ),
          ],
          const SizedBox(height: 14),
          Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: [
              NdButton(
                label: l10n.cancel,
                variant: NdButtonVariant.secondary,
                onPressed: () => setState(() {
                  _inspected = null;
                  _inspectedRawInput = '';
                }),
              ),
              const SizedBox(width: 8),
              NdAsyncButton(
                label: l10n.t('立即连接', 'Connect Now'),
                icon: NdIconData.playDisplay,
                variant: NdButtonVariant.primary,
                onPressed: () => _connectToInspectedPartner(l10n),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
