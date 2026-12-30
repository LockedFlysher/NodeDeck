import 'dart:async';
import 'dart:io' show Platform;

import 'package:flutter/foundation.dart' show kIsWeb;
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:nodedeck_client/nodedeck_client.dart';
import 'package:nodedeck_ui/nodedeck_ui.dart';

const MethodChannel _mobileMeshChannel = MethodChannel('com.nodedeck.app/mobile_mesh');

enum _AuthMode { login, register }

/// Settings sub-tab 2: Account Sign-In/Register, Mesh status, Routing Mode,
/// and Active Mesh Peers table.
class AccountMeshTab extends StatefulWidget {
  const AccountMeshTab({
    super.key,
    required this.store,
    required this.toasts,
  });

  final NdAppStore store;
  final NdToastController toasts;

  @override
  State<AccountMeshTab> createState() => _AccountMeshTabState();
}

class _AccountMeshTabState extends State<AccountMeshTab> {
  _AuthMode _mode = _AuthMode.login;
  bool _showPassword = false;
  bool _showServerUrl = false;
  bool _androidVpnActive = false;
  String? _authError;

  final TextEditingController _usernameCtrl = TextEditingController();
  final TextEditingController _passwordCtrl = TextEditingController();
  final TextEditingController _inviteCtrl = TextEditingController();
  final TextEditingController _deviceCtrl = TextEditingController();
  final TextEditingController _serverCtrl = TextEditingController();

  bool get _isAndroid => !kIsWeb && Platform.isAndroid;
  bool get _isIos =>
      (!kIsWeb && Platform.isIOS) ||
      widget.store.engineState.hostPlatform.toLowerCase() == 'ios';

  String _deviceNameHint(NdL10n l10n) {
    if (_isIos) return l10n.t('例如 iPad-Pro', 'e.g. iPad-Pro');
    if (_isAndroid) return l10n.t('例如 Pixel-Phone', 'e.g. Pixel-Phone');
    if (!kIsWeb && Platform.isWindows) return l10n.t('例如 Workstation-PC', 'e.g. Workstation-PC');
    if (!kIsWeb && Platform.isLinux) return l10n.t('例如 Linux-Server', 'e.g. Linux-Server');
    return l10n.t('例如 MacBook-Pro', 'e.g. MacBook-Pro');
  }

  @override
  void initState() {
    super.initState();
    final acc = widget.store.engineState.account;
    _deviceCtrl.text = acc.deviceName;
    _serverCtrl.text = acc.serverUrl;
    if (_isAndroid) {
      unawaited(_refreshAndroidMeshStatus());
    }
  }

  Future<void> _refreshAndroidMeshStatus() async {
    if (!_isAndroid) return;
    try {
      final raw = await _mobileMeshChannel.invokeMethod<dynamic>('getStatus');
      if (raw is Map && mounted) {
        setState(() {
          _androidVpnActive = raw['tunnelActive'] == true;
        });
      }
    } catch (_) {}
  }

  Future<void> _startAndroidMeshVpn() async {
    final l10n = widget.store.l10n;
    if (!_isAndroid) return;
    try {
      final cfg = await widget.store.fetchMeshRuntimeConfig();
      if (cfg['configured'] != true) {
        widget.toasts.err(l10n.t('当前账号尚未分配组网配置，请先同步账号', 'Mesh config not available yet'));
        return;
      }
      final res = await _mobileMeshChannel.invokeMethod<dynamic>(
        'startMesh',
        <String, Object>{
          'instanceName': (cfg['instance_name'] ?? 'nodedeck-mesh').toString(),
          'ipv4': (cfg['ipv4'] ?? '').toString(),
          'hostname': (cfg['hostname'] ?? '').toString(),
          'toml': (cfg['toml'] ?? '').toString(),
        },
      );
      if (res is Map && res['ok'] == true) {
        if (mounted) setState(() => _androidVpnActive = true);
        await Future<void>.delayed(const Duration(milliseconds: 1800));
        final stRaw = await _mobileMeshChannel.invokeMethod<dynamic>('getStatus');
        final active = stRaw is Map && stRaw['tunnelActive'] == true;
        final lastErr = stRaw is Map ? (stRaw['lastError'] ?? '').toString().trim() : '';
        if (mounted) {
          setState(() => _androidVpnActive = active);
        }
        if (active) {
          widget.toasts.ok(l10n.t('组网 VPN 已连接，正在发现组网设备…', 'Mesh VPN connected — discovering peers…'));
          unawaited(widget.store.refreshState(silent: true));
          unawaited(widget.store.probeAll());
        } else if (lastErr.isNotEmpty) {
          widget.toasts.err(l10n.t('组网 VPN 启动失败：$lastErr', 'Mesh VPN failed: $lastErr'));
        } else {
          widget.toasts.info(l10n.t('组网 VPN 正在初始化，请稍候…', 'Mesh VPN initializing…'));
        }
        unawaited(widget.store.refreshState(silent: true));
      } else {
        widget.toasts.info(l10n.t('未授予 Android VPN 权限，组网未启动', 'VPN permission was not granted'));
      }
    } catch (e) {
      widget.toasts.err(_friendlyError(e));
    }
  }

  Future<void> _stopAndroidMeshVpn() async {
    final l10n = widget.store.l10n;
    if (!_isAndroid) return;
    try {
      await _mobileMeshChannel.invokeMethod<dynamic>('stopMesh');
      if (mounted) setState(() => _androidVpnActive = false);
      widget.toasts.info(l10n.t('已断开组网 VPN', 'Mesh VPN disconnected'));
      unawaited(widget.store.refreshState(silent: true));
    } catch (e) {
      widget.toasts.err(_friendlyError(e));
    }
  }

  @override
  void dispose() {
    _usernameCtrl.dispose();
    _passwordCtrl.dispose();
    _inviteCtrl.dispose();
    _deviceCtrl.dispose();
    _serverCtrl.dispose();
    super.dispose();
  }

  String _friendlyError(Object e) {
    if (e is EngineApiException) return e.message;
    return e.toString();
  }

  Future<void> _submitAuth() async {
    final l10n = widget.store.l10n;
    final username = _usernameCtrl.text.trim();
    final password = _passwordCtrl.text;
    final deviceName = _deviceCtrl.text.trim();
    final serverUrl = _serverCtrl.text.trim();
    final inviteCode = _inviteCtrl.text.trim();

    if (username.isEmpty || password.isEmpty) {
      setState(() {
        _authError = l10n.t('请输入用户名和密码', 'Username and password are required');
      });
      return;
    }

    setState(() => _authError = null);
    try {
      if (_mode == _AuthMode.register) {
        await widget.store.register(
          serverUrl: serverUrl,
          username: username,
          password: password,
          inviteCode: inviteCode,
          deviceName: deviceName,
        );
        widget.toasts.ok(l10n.t('注册并登录成功', 'Registered and signed in'));
      } else {
        await widget.store.login(
          serverUrl: serverUrl,
          username: username,
          password: password,
          deviceName: deviceName,
        );
        widget.toasts.ok(l10n.t('登录成功，正在同步组网节点', 'Signed in — syncing mesh nodes'));
      }
      _passwordCtrl.clear();
      if (_isAndroid) {
        unawaited(_startAndroidMeshVpn());
      }
    } catch (e) {
      final msg = _friendlyError(e);
      if (mounted) {
        setState(() => _authError = msg);
      }
      widget.toasts.err(msg);
    }
  }

  @override
  Widget build(BuildContext context) {
    final store = widget.store;
    final l10n = store.l10n;
    final account = store.engineState.account;

    if (!account.loggedIn) {
      return _buildSignedOutForm(context, l10n);
    }
    return _buildSignedInView(context, l10n, account);
  }

  Widget _buildSignedOutForm(BuildContext context, NdL10n l10n) {
    final p = context.nd;
    return Align(
      alignment: Alignment.topLeft,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 480),
        child: NdCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  NdIcon(NdIconData.user, size: 16, color: p.accent),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      l10n.t('账号与内置 P2P 组网', 'Account & Built-in Mesh'),
                      style: NdTextStyles.ui(
                        fontSize: 14,
                        fontWeight: FontWeight.w600,
                        color: p.textPrimary,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              Text(
                l10n.t(
                  '登录账号后自动跨网打洞并同步名下全部设备。',
                  'Sign in to automatically connect and sync all your mesh devices.',
                ),
                style: NdTextStyles.ui(fontSize: 12, color: p.textSecondary),
              ),
              const SizedBox(height: 14),
              NdSegmentedBar<_AuthMode>(
                expand: true,
                selected: _mode,
                items: <NdSegmentItem<_AuthMode>>[
                  NdSegmentItem<_AuthMode>(value: _AuthMode.login, label: l10n.login),
                  NdSegmentItem<_AuthMode>(value: _AuthMode.register, label: l10n.register),
                ],
                onChanged: (m) => setState(() {
                  _mode = m;
                  _authError = null;
                }),
              ),
              const SizedBox(height: 14),
              _FormLabel(l10n.t('用户名', 'Username')),
              TextField(
                controller: _usernameCtrl,
                textInputAction: TextInputAction.next,
                style: NdTextStyles.ui(fontSize: 13, color: p.textPrimary),
                decoration: InputDecoration(
                  hintText: l10n.t('输入用户名', 'Enter username'),
                ),
              ),
              const SizedBox(height: 10),
              _FormLabel(l10n.t('密码', 'Password')),
              TextField(
                controller: _passwordCtrl,
                obscureText: !_showPassword,
                textInputAction: _mode == _AuthMode.register
                    ? TextInputAction.next
                    : TextInputAction.done,
                style: NdTextStyles.ui(fontSize: 13, color: p.textPrimary),
                decoration: InputDecoration(
                  hintText: l10n.t('输入密码', 'Enter password'),
                  suffixIcon: Padding(
                    padding: const EdgeInsets.only(right: 4),
                    child: NdButton(
                      icon: _showPassword ? NdIconData.eyeOff : NdIconData.eye,
                      variant: NdButtonVariant.iconOnly,
                      size: NdButtonSize.small,
                      onPressed: () => setState(() => _showPassword = !_showPassword),
                    ),
                  ),
                  suffixIconConstraints: const BoxConstraints(maxHeight: 28, maxWidth: 32),
                ),
                onSubmitted: (_) => _submitAuth(),
              ),
              if (_mode == _AuthMode.register) ...[
                const SizedBox(height: 10),
                _FormLabel(l10n.t('邀请码（如有）', 'Invite Code (optional)')),
                TextField(
                  controller: _inviteCtrl,
                  style: NdTextStyles.mono(fontSize: 12.5, color: p.textPrimary),
                  decoration: InputDecoration(
                    hintText: l10n.t('可选邀请码', 'Optional invite code'),
                  ),
                ),
              ],
              const SizedBox(height: 10),
              _FormLabel(l10n.t('本机设备名', 'Device Name')),
              TextField(
                controller: _deviceCtrl,
                style: NdTextStyles.ui(fontSize: 13, color: p.textPrimary),
                decoration: InputDecoration(
                  hintText: _deviceNameHint(l10n),
                ),
              ),
              const SizedBox(height: 10),
              InkWell(
                borderRadius: NdRadii.buttonBorder,
                onTap: () => setState(() => _showServerUrl = !_showServerUrl),
                child: Padding(
                  padding: const EdgeInsets.symmetric(vertical: 4),
                  child: Row(
                    children: [
                      NdIcon(
                        _showServerUrl ? NdIconData.sliders : NdIconData.chevronRight,
                        size: 13,
                        color: p.textSecondary,
                      ),
                      const SizedBox(width: 6),
                      Text(
                        l10n.t('高级：自定义服务器地址', 'Advanced: Custom Server URL'),
                        style: NdTextStyles.ui(
                          fontSize: 12,
                          fontWeight: FontWeight.w500,
                          color: p.textSecondary,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              if (_showServerUrl) ...[
                const SizedBox(height: 6),
                TextField(
                  controller: _serverCtrl,
                  style: NdTextStyles.mono(fontSize: 12, color: p.textPrimary),
                  decoration: const InputDecoration(
                    hintText: 'https://nodedeck.example.com',
                  ),
                ),
              ],
              if (_authError != null && _authError!.isNotEmpty) ...[
                const SizedBox(height: 10),
                Text(
                  _authError!,
                  style: NdTextStyles.ui(fontSize: 12, color: p.critical),
                ),
              ],
              const SizedBox(height: 14),
              Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  NdAsyncButton(
                    label: _mode == _AuthMode.register ? l10n.register : l10n.login,
                    variant: NdButtonVariant.primary,
                    onPressed: _submitAuth,
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildSignedInView(
    BuildContext context,
    NdL10n l10n,
    AccountState account,
  ) {
    final p = context.nd;
    final cidrOrIp =
        account.virtualCidr.isNotEmpty ? account.virtualCidr : account.virtualIp;
    final routingMode = account.routingMode.isNotEmpty
        ? account.routingMode
        : widget.store.engineState.settings.meshRoutingMode;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        NdCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              NdSectionHeader(
                leading: NdIcon(NdIconData.userCheck, size: 15, color: p.accent),
                title: l10n.t('当前账号与组网', 'Account & Mesh'),
                trailing: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    NdAsyncButton(
                      icon: NdIconData.refresh,
                      label: l10n.syncAccount,
                      size: NdButtonSize.small,
                      onPressed: () async {
                        try {
                          await widget.store.syncAccount();
                          widget.toasts.ok(l10n.t('节点已同步', 'Mesh nodes synced'));
                        } catch (e) {
                          widget.toasts.err(_friendlyError(e));
                        }
                      },
                    ),
                    const SizedBox(width: 8),
                    NdAsyncButton(
                      icon: NdIconData.logOut,
                      label: l10n.logout,
                      variant: NdButtonVariant.danger,
                      size: NdButtonSize.small,
                      onPressed: () async {
                        try {
                          if (_isAndroid) {
                            await _stopAndroidMeshVpn();
                          }
                          await widget.store.logout();
                          widget.toasts.info(l10n.t('已退出登录', 'Signed out'));
                        } catch (e) {
                          widget.toasts.err(_friendlyError(e));
                        }
                      },
                    ),
                  ],
                ),
              ),
              _InfoRow(
                label: l10n.t('账号', 'Account'),
                value: Text(
                  account.effectiveName,
                  style: NdTextStyles.ui(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    color: p.textPrimary,
                  ),
                ),
              ),
              const SizedBox(height: 8),
              _InfoRow(
                label: l10n.t('本机名称', 'Device Name'),
                value: Text(
                  account.deviceName.isNotEmpty ? account.deviceName : '—',
                  style: NdTextStyles.mono(fontSize: 12.5, color: p.textPrimary),
                ),
              ),
              const SizedBox(height: 8),
              _InfoRow(
                label: l10n.t('虚拟网段 / IP', 'Virtual CIDR / IP'),
                value: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    SelectableText(
                      cidrOrIp.isNotEmpty ? cidrOrIp : '—',
                      style: NdTextStyles.mono(fontSize: 12.5, color: p.textPrimary),
                    ),
                    if (cidrOrIp.isNotEmpty) ...[
                      const SizedBox(width: 6),
                      NdBriefBusyButton(
                        icon: NdIconData.copy,
                        size: NdButtonSize.small,
                        variant: NdButtonVariant.iconOnly,
                        tooltip: l10n.copy,
                        onPressed: () {
                          Clipboard.setData(ClipboardData(text: cidrOrIp));
                          widget.toasts.ok(l10n.t('已复制组网地址', 'Copied mesh address'));
                        },
                      ),
                    ],
                  ],
                ),
              ),
              if (_isAndroid) ...[
                Divider(height: 20, color: p.divider),
                LayoutBuilder(
                  builder: (context, constraints) {
                    final vpnConnected = _androidVpnActive || account.daemonRunning;
                    final labelBlock = Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          l10n.t('Android 组网隧道 (EasyTier VPN)', 'Android Mesh Tunnel (EasyTier VPN)'),
                          style: NdTextStyles.ui(
                            fontSize: 13,
                            fontWeight: FontWeight.w500,
                            color: p.textPrimary,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          vpnConnected
                              ? l10n.t('分流隧道已开启，仅加密转发 10.99.x.x 组网流量', 'Split-tunnel active for 10.99.x.x mesh traffic')
                              : l10n.t('开启后可在 5G / 跨网环境下直连所有个人设备', 'Enable to reach your devices over 5G / WAN'),
                          style: NdTextStyles.ui(fontSize: 11.5, color: p.textSecondary),
                        ),
                      ],
                    );
                    final btn = NdAsyncButton(
                      icon: vpnConnected ? NdIconData.close : NdIconData.network,
                      label: vpnConnected
                          ? l10n.t('断开组网 VPN', 'Disconnect VPN')
                          : l10n.t('开启组网 VPN', 'Connect Mesh VPN'),
                      variant: vpnConnected ? NdButtonVariant.secondary : NdButtonVariant.primary,
                      size: NdButtonSize.small,
                      onPressed: vpnConnected ? _stopAndroidMeshVpn : _startAndroidMeshVpn,
                    );
                    if (constraints.maxWidth < 420) {
                      return Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          labelBlock,
                          const SizedBox(height: 10),
                          btn,
                        ],
                      );
                    }
                    return Row(
                      children: [
                        Expanded(child: labelBlock),
                        const SizedBox(width: 12),
                        btn,
                      ],
                    );
                  },
                ),
              ],
              if (_isIos) ...[
                Divider(height: 20, color: p.divider),
                Text(
                  l10n.t(
                    'iPadOS / iOS 通过局域网或云端直连，无需本地 EasyTier 虚拟网卡。',
                    'iPadOS / iOS connects over LAN or cloud relay without a local EasyTier VPN tunnel.',
                  ),
                  style: NdTextStyles.ui(fontSize: 12, color: p.textSecondary),
                ),
              ] else ...[
                Divider(height: 20, color: p.divider),
                LayoutBuilder(
                  builder: (context, constraints) {
                    final titleBlock = Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          l10n.routingMode,
                          style: NdTextStyles.ui(
                            fontSize: 13,
                            fontWeight: FontWeight.w500,
                            color: p.textPrimary,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          l10n.t(
                            '平衡最低延迟打洞或更稳定的高码率中继链路',
                            'Choose lowest-latency P2P preference or high-throughput stability.',
                          ),
                          style: NdTextStyles.ui(fontSize: 11.5, color: p.textSecondary),
                        ),
                      ],
                    );
                    final segmented = NdSegmentedBar<String>(
                      compact: true,
                      selected: routingMode == 'quality' ? 'quality' : 'latency',
                      items: <NdSegmentItem<String>>[
                        NdSegmentItem<String>(value: 'latency', label: l10n.latencyFirst),
                        NdSegmentItem<String>(value: 'quality', label: l10n.qualityFirst),
                      ],
                      onChanged: (mode) async {
                        try {
                          await widget.store.updateSettings(meshRoutingMode: mode);
                          widget.toasts.ok(
                            l10n.t('路由策略已更新', 'Mesh routing policy updated'),
                          );
                          if (_isAndroid && _androidVpnActive) {
                            unawaited(_startAndroidMeshVpn());
                          }
                        } catch (e) {
                          widget.toasts.err(_friendlyError(e));
                        }
                      },
                    );
                    if (constraints.maxWidth < 420) {
                      return Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          titleBlock,
                          const SizedBox(height: 10),
                          segmented,
                        ],
                      );
                    }
                    return Row(
                      children: [
                        Expanded(child: titleBlock),
                        const SizedBox(width: 12),
                        segmented,
                      ],
                    );
                  },
                ),
              ],
            ],
          ),
        ),
        if (!_isIos) ...[
        const SizedBox(height: NdSpacing.md),
        NdCard(
          padding: EdgeInsets.zero,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(14, 12, 14, 10),
                child: Row(
                  children: [
                    NdIcon(NdIconData.network, size: 15, color: p.accent),
                    const SizedBox(width: 8),
                    Text(
                      l10n.t(
                        '活跃组网节点 (${account.peers.length})',
                        'Active Mesh Peers (${account.peers.length})',
                      ),
                      style: NdTextStyles.ui(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                        color: p.textPrimary,
                      ),
                    ),
                    const Spacer(),
                    NdBadge(
                      label: account.daemonRunning ? l10n.running : l10n.stopped,
                      tone: account.daemonRunning ? NdBadgeTone.online : NdBadgeTone.warning,
                      compact: true,
                    ),
                  ],
                ),
              ),
              Divider(height: 1, color: p.divider),
              if (account.peers.isEmpty)
                Padding(
                  padding: const EdgeInsets.all(16),
                  child: Text(
                    l10n.t('正在发现同账号组网节点…', 'Discovering active mesh peers…'),
                    style: NdTextStyles.ui(fontSize: 12.5, color: p.textSecondary),
                  ),
                )
              else
                LayoutBuilder(
                  builder: (context, constraints) {
                    final compactPeers = constraints.maxWidth < 460;
                    return Column(
                      children: [
                        if (!compactPeers)
                          Container(
                            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
                            color: p.segmentedBg,
                            child: Row(
                              children: [
                                Expanded(
                                  flex: 3,
                                  child: Text(
                                    l10n.t('节点名称', 'Hostname'),
                                    style: NdTextStyles.ui(
                                      fontSize: 11,
                                      fontWeight: FontWeight.w600,
                                      color: p.textTertiary,
                                    ),
                                  ),
                                ),
                                Expanded(
                                  flex: 2,
                                  child: Text(
                                    'IPv4',
                                    style: NdTextStyles.ui(
                                      fontSize: 11,
                                      fontWeight: FontWeight.w600,
                                      color: p.textTertiary,
                                    ),
                                  ),
                                ),
                                Expanded(
                                  flex: 3,
                                  child: Align(
                                    alignment: Alignment.centerRight,
                                    child: Text(
                                      l10n.t('链路状态', 'Route & RTT'),
                                      style: NdTextStyles.ui(
                                        fontSize: 11,
                                        fontWeight: FontWeight.w600,
                                        color: p.textTertiary,
                                      ),
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        for (var i = 0; i < account.peers.length; i++) ...[
                          if (i > 0) Divider(height: 1, color: p.divider),
                          _PeerRow(peer: account.peers[i], compact: compactPeers),
                        ],
                      ],
                    );
                  },
                ),
            ],
          ),
        ),
        ],
      ],
    );
  }
}

class _PeerRow extends StatelessWidget {
  const _PeerRow({required this.peer, this.compact = false});

  final MeshPeer peer;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    final proto = peer.tunnelProto.isNotEmpty ? peer.tunnelProto.toLowerCase() : 'udp';
    final rtt = peer.latencyMs != null ? ' · ${peer.latencyMs!.round()}ms' : '';
    final badgeLabel = '${peer.isP2p ? 'P2P' : 'Relay'} · $proto$rtt';

    if (compact) {
      return Padding(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    peer.hostname.isNotEmpty ? peer.hostname : '—',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: NdTextStyles.ui(
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                      color: p.textPrimary,
                    ),
                  ),
                  const SizedBox(height: 2),
                  SelectableText(
                    peer.ipv4,
                    style: NdTextStyles.mono(fontSize: 11.5, color: p.textSecondary),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 10),
            NdBadge(
              label: badgeLabel,
              tone: peer.isP2p ? NdBadgeTone.online : NdBadgeTone.warning,
              compact: true,
              mono: true,
            ),
          ],
        ),
      );
    }

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
      child: Row(
        children: [
          Expanded(
            flex: 3,
            child: Text(
              peer.hostname.isNotEmpty ? peer.hostname : '—',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: NdTextStyles.ui(
                fontSize: 12.5,
                fontWeight: FontWeight.w600,
                color: p.textPrimary,
              ),
            ),
          ),
          Expanded(
            flex: 2,
            child: SelectableText(
              peer.ipv4,
              style: NdTextStyles.mono(fontSize: 12, color: p.textSecondary),
            ),
          ),
          Expanded(
            flex: 3,
            child: Align(
              alignment: Alignment.centerRight,
              child: NdBadge(
                label: badgeLabel,
                tone: peer.isP2p ? NdBadgeTone.online : NdBadgeTone.warning,
                compact: true,
                mono: true,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _InfoRow extends StatelessWidget {
  const _InfoRow({required this.label, required this.value});

  final String label;
  final Widget value;

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    return Row(
      children: [
        Expanded(
          child: Text(
            label,
            style: NdTextStyles.ui(fontSize: 12.5, color: p.textSecondary),
          ),
        ),
        value,
      ],
    );
  }
}

class _FormLabel extends StatelessWidget {
  const _FormLabel(this.text);

  final String text;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 5),
      child: Text(
        text,
        style: NdTextStyles.ui(
          fontSize: 12,
          fontWeight: FontWeight.w500,
          color: context.nd.textSecondary,
        ),
      ),
    );
  }
}
