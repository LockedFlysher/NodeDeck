import 'dart:async';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:nodedeck_client/nodedeck_client.dart';
import 'package:nodedeck_ui/nodedeck_ui.dart';

/// Settings sub-tab 1: Local Host service control, Display & Privacy,
/// OS Permissions, Local Access Password, and Encoder/Port configuration.
class LocalHostTab extends StatefulWidget {
  const LocalHostTab({
    super.key,
    required this.store,
    required this.toasts,
  });

  final NdAppStore store;
  final NdToastController toasts;

  @override
  State<LocalHostTab> createState() => _LocalHostTabState();
}

class _LocalHostTabState extends State<LocalHostTab> {
  bool _revealPassword = false;
  bool _editingPassword = false;
  bool _showAdvancedServices = false;
  final TextEditingController _pwdEditController = TextEditingController();
  final TextEditingController _portController = TextEditingController();
  String _selectedEncoder = 'auto';
  bool _encoderDirty = false;
  String? _portError;

  @override
  void initState() {
    super.initState();
    _syncFromLocalHost(widget.store.engineState.localHost);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(_refreshAllLocalHostData());
    });
  }

  @override
  void dispose() {
    _pwdEditController.dispose();
    _portController.dispose();
    super.dispose();
  }

  Future<void> _refreshAllLocalHostData() async {
    final isMacHost = widget.store.engineState.hostPlatform.toLowerCase().contains('mac');
    await Future.wait<void>([
      widget.store.refreshDisplayPrivacy().then((_) {}),
      if (isMacHost) widget.store.refreshPermissions().then((_) {}),
      widget.store.refreshAccessPassword().then((_) {}).catchError((_) {}),
    ]);
  }

  void _syncFromLocalHost(LocalHostState lh) {
    if (!_encoderDirty) {
      _selectedEncoder = lh.encoder.isEmpty ? 'auto' : lh.encoder;
      final nextPort = '${lh.port > 0 ? lh.port : 47989}';
      if (_portController.text != nextPort) {
        _portController.text = nextPort;
      }
    }
  }

  List<(String, String)> _encoderOptionsForPlatform(NdL10n l10n, String current) {
    final plat = widget.store.engineState.hostPlatform.toLowerCase();
    final List<(String, String)> base;
    if (plat.contains('mac') || plat.contains('darwin')) {
      base = <(String, String)>[
        ('auto', l10n.t('自动 (auto)', 'Auto')),
        ('videotoolbox', 'Apple VideoToolbox'),
        ('software', l10n.t('CPU 软编 (libx264)', 'Software (libx264)')),
      ];
    } else if (plat.contains('linux')) {
      base = <(String, String)>[
        ('auto', l10n.t('自动 (auto)', 'Auto')),
        ('nvenc', 'NVIDIA NVENC'),
        ('vaapi', 'VA-API (Intel / AMD)'),
        ('software', l10n.t('CPU 软编 (libx264)', 'Software (libx264)')),
      ];
    } else if (plat.contains('win')) {
      base = <(String, String)>[
        ('auto', l10n.t('自动 (auto)', 'Auto')),
        ('nvenc', 'NVIDIA NVENC'),
        ('amdvce', 'AMD AMF / VCE'),
        ('quicksync', 'Intel QuickSync'),
        ('software', l10n.t('CPU 软编 (libx264)', 'Software (libx264)')),
      ];
    } else {
      base = <(String, String)>[
        ('auto', l10n.t('自动 (auto)', 'Auto')),
        ('nvenc', 'NVIDIA NVENC'),
        ('amdvce', 'AMD AMF / VCE'),
        ('quicksync', 'Intel QuickSync'),
        ('vaapi', 'VA-API'),
        ('videotoolbox', 'VideoToolbox'),
        ('software', l10n.t('CPU 软编 (libx264)', 'Software (libx264)')),
      ];
    }
    if (current.isNotEmpty && !base.any((e) => e.$1 == current)) {
      return <(String, String)>[...base, (current, current)];
    }
    return base;
  }

  Future<void> _requestPermission(String permission) async {
    final l10n = widget.store.l10n;
    try {
      await widget.store.transport.call(
        'POST',
        '/api/local-host/permissions/request',
        <String, dynamic>{'permission': permission},
      );
      await widget.store.refreshPermissions();
      widget.toasts.info(
        l10n.t('已打开系统权限设置，授权后请点击刷新。', 'Opened system permission settings. Refresh after granting.'),
      );
    } catch (e) {
      widget.toasts.err(_friendlyError(e));
    }
  }

  Future<void> _saveAccessPassword() async {
    final l10n = widget.store.l10n;
    final next = _pwdEditController.text.trim();
    if (next.length < 4) {
      widget.toasts.err(
        l10n.t('访问密码至少需要 4 位字符', 'Access password must be at least 4 characters'),
      );
      return;
    }
    try {
      await widget.store.updateAccessPassword(action: 'set', password: next);
      if (mounted) {
        setState(() => _editingPassword = false);
      }
      widget.toasts.ok(l10n.t('访问密码已更新', 'Access password updated'));
    } catch (e) {
      widget.toasts.err(_friendlyError(e));
    }
  }

  Future<void> _saveEncoderConfig() async {
    final l10n = widget.store.l10n;
    final parsedPort = int.tryParse(_portController.text.trim());
    if (parsedPort == null || parsedPort < 1024 || parsedPort > 65500) {
      setState(() {
        _portError = l10n.t('端口必须在 1024 - 65500 之间', 'Port must be between 1024 and 65500');
      });
      return;
    }
    setState(() => _portError = null);
    try {
      await widget.store.saveLocalHostConfig(encoder: _selectedEncoder, port: parsedPort);
      _encoderDirty = false;
      widget.toasts.ok(l10n.t('编码器与端口配置已保存并生效', 'Encoder & port configuration applied'));
    } catch (e) {
      widget.toasts.err(_friendlyError(e));
    }
  }

  String _friendlyError(Object e) {
    if (e is EngineApiException) return e.message;
    return e.toString();
  }

  @override
  Widget build(BuildContext context) {
    final store = widget.store;
    final l10n = store.l10n;
    final lh = store.engineState.localHost;
    _syncFromLocalHost(lh);

    final hostPlat = store.engineState.hostPlatform.toLowerCase();
    final permPlat = (store.localPermissions?.platform ?? '').toLowerCase();
    final isMacHost = hostPlat == 'macos' || hostPlat == 'darwin' || permPlat == 'macos';

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _buildServiceStatusCard(context, l10n, lh),
        const SizedBox(height: NdSpacing.md),
        _buildDisplayPrivacyCard(context, l10n, store.displayPrivacy),
        if (isMacHost) ...[
          const SizedBox(height: NdSpacing.md),
          _buildPermissionsCard(context, l10n, store.localPermissions, lh),
        ],
        const SizedBox(height: NdSpacing.md),
        _buildSecurityPasswordCard(context, l10n, store.accessPassword),
        if (_showAdvancedServices) ...[
          const SizedBox(height: NdSpacing.md),
          _buildEncoderPortCard(context, l10n, lh),
        ],
      ],
    );
  }

  Widget _buildServiceStatusCard(
    BuildContext context,
    NdL10n l10n,
    LocalHostState lh,
  ) {
    final p = context.nd;
    final isWin = widget.store.engineState.hostPlatform.toLowerCase().contains('win');
    final isMacHost = widget.store.engineState.hostPlatform.toLowerCase().contains('mac');

    return NdCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Wrap(
            spacing: 12,
            runSpacing: 10,
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      NdStatusDot(
                        status: lh.running ? NdStatusKind.online : NdStatusKind.warning,
                        size: 8,
                        glow: lh.running,
                      ),
                      const SizedBox(width: 8),
                      Text(
                        lh.running
                            ? l10n.t('本机已就绪，可接受远程连接', 'Ready for Remote Connections')
                            : l10n.t('正在等待远程服务启动', 'Remote Service Starting'),
                        style: NdTextStyles.ui(
                          fontSize: 14,
                          fontWeight: FontWeight.w600,
                          color: p.textPrimary,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 3),
                  Text(
                    isWin
                        ? l10n.t(
                            '远程桌面、安全组网与防火墙放行已默认自动管理，无需手动配置。',
                            'Remote desktop, private mesh, and firewall rules are managed automatically.',
                          )
                        : l10n.t(
                            '远程桌面与安全组网已默认自动管理，无需手动配置。',
                            'Remote desktop and private mesh are managed automatically.',
                          ),
                    style: NdTextStyles.ui(fontSize: 12, color: p.textSecondary),
                  ),
                ],
              ),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  if (!lh.running)
                    NdAsyncButton(
                      icon: NdIconData.bolt,
                      label: l10n.t('立即修复并开启', 'Fix & Enable'),
                      busyLabel: l10n.t('配置中…', 'Applying…'),
                      variant: NdButtonVariant.primary,
                      onPressed: () async {
                        try {
                          final detail = await widget.store.activateFullHost(includeOpenssh: false);
                          widget.toasts.ok(
                            detail.isNotEmpty
                                ? detail
                                : l10n.t('本机服务已就绪', 'Local services ready'),
                          );
                        } catch (e) {
                          widget.toasts.err(_friendlyError(e));
                        }
                      },
                    ),
                  NdButton(
                    icon: _showAdvancedServices ? NdIconData.gear : NdIconData.chevronRight,
                    label: _showAdvancedServices
                        ? l10n.t('收起高级设置', 'Hide Advanced')
                        : l10n.t('高级服务详情', 'Advanced Services'),
                    variant: NdButtonVariant.ghost,
                    size: NdButtonSize.small,
                    onPressed: () => setState(() => _showAdvancedServices = !_showAdvancedServices),
                  ),
                ],
              ),
            ],
          ),
          if (_showAdvancedServices) ...[
            const SizedBox(height: 12),
            Divider(height: 1, color: p.divider),
            const SizedBox(height: 10),
            _StatusRow(
              label: l10n.t('远程桌面主机', 'Remote Desktop Host'),
              badge: NdBadge(
                label:
                    '${lh.running ? l10n.running : l10n.stopped} · ${lh.pairedClientsCount} ${l10n.t('台已配对', 'paired')}',
                tone: lh.running ? NdBadgeTone.online : NdBadgeTone.critical,
                compact: true,
              ),
            ),
            const SizedBox(height: 8),
            _StatusRow(
              label: l10n.t('虚拟组网服务', 'Mesh Service'),
              badge: NdBadge(
                label: lh.meshRunning ? l10n.running : l10n.stopped,
                tone: lh.meshRunning ? NdBadgeTone.online : NdBadgeTone.warning,
                compact: true,
              ),
            ),
            if (!isMacHost) ...[
              const SizedBox(height: 8),
              _StatusRow(
                label: 'OpenSSH',
                badge: NdBadge(
                  label: lh.sshRunning
                      ? l10n.running
                      : (lh.sshInstalled
                          ? l10n.stopped
                          : l10n.t('未安装', 'Not Installed')),
                  tone: lh.sshRunning ? NdBadgeTone.online : NdBadgeTone.neutral,
                  compact: true,
                ),
              ),
            ],
            const SizedBox(height: 12),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                if (lh.running)
                  NdAsyncButton(
                    icon: NdIconData.bolt,
                    label: isWin
                        ? l10n.t('重新同步网络与防火墙', 'Re-sync Services & Firewall')
                        : l10n.t('重新同步本机服务', 'Re-sync Local Services'),
                    busyLabel: l10n.t('配置中…', 'Applying…'),
                    variant: NdButtonVariant.secondary,
                    size: NdButtonSize.small,
                    onPressed: () async {
                      try {
                        final detail = await widget.store.activateFullHost(includeOpenssh: false);
                        widget.toasts.ok(
                          detail.isNotEmpty
                              ? detail
                              : l10n.t('本机被控服务已同步', 'Local host service synced'),
                        );
                      } catch (e) {
                        widget.toasts.err(_friendlyError(e));
                      }
                    },
                  ),
                if (isWin && (!lh.sshInstalled || !lh.sshRunning))
                  NdAsyncButton(
                    icon: NdIconData.terminal,
                    label: lh.sshInstalled
                        ? l10n.t('启动 OpenSSH', 'Start OpenSSH')
                        : l10n.t('静默安装 OpenSSH', 'Install OpenSSH'),
                    busyLabel: lh.sshInstalled
                        ? l10n.t('启动中…', 'Starting…')
                        : l10n.t('静默安装中…', 'Installing silently…'),
                    variant: NdButtonVariant.secondary,
                    size: NdButtonSize.small,
                    onPressed: () async {
                      try {
                        final msg = await widget.store.activateFullHost(includeOpenssh: true);
                        widget.toasts.ok(
                          msg.isNotEmpty
                              ? msg
                              : l10n.t('OpenSSH 服务已就绪', 'OpenSSH service ready'),
                        );
                      } catch (e) {
                        widget.toasts.err(_friendlyError(e));
                      }
                    },
                  ),
                if (lh.running)
                  NdAsyncButton(
                    label: l10n.stopHost,
                    variant: NdButtonVariant.danger,
                    size: NdButtonSize.small,
                    onPressed: () async {
                      try {
                        await widget.store.stopLocalHost();
                        widget.toasts.info(l10n.t('本机被控服务已停止', 'Local host stopped'));
                      } catch (e) {
                        widget.toasts.err(_friendlyError(e));
                      }
                    },
                  )
                else
                  NdAsyncButton(
                    label: l10n.startHost,
                    variant: NdButtonVariant.secondary,
                    size: NdButtonSize.small,
                    onPressed: () async {
                      try {
                        await widget.store.startLocalHost();
                        widget.toasts.ok(l10n.t('本机被控服务已启动', 'Local host started'));
                      } catch (e) {
                        widget.toasts.err(_friendlyError(e));
                      }
                    },
                  ),
              ],
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildDisplayPrivacyCard(
    BuildContext context,
    NdL10n l10n,
    DisplayPrivacyStatus? dp,
  ) {
    final p = context.nd;
    final displays = dp?.displays ?? const <HostDisplayInfo>[];
    final privacyActive = dp?.privacyActive ?? false;
    final vdActive = dp?.virtualDisplayActive ?? false;
    final vdSupported = dp?.virtualDisplaySupported ?? false;

    return NdCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          NdSectionHeader(
            leading: NdIcon(NdIconData.display2, size: 15, color: p.accent),
            title: l10n.t('显示器与隐私屏', 'Display & Privacy'),
            detail: dp != null && dp.virtualDisplayBackend.isNotEmpty
                ? dp.virtualDisplayBackend
                : null,
            trailing: NdAsyncButton(
              icon: NdIconData.refresh,
              label: l10n.refresh,
              size: NdButtonSize.small,
              variant: NdButtonVariant.ghost,
              onPressed: () async {
                await widget.store.refreshDisplayPrivacy();
              },
            ),
          ),
          if (displays.isNotEmpty) ...[
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: displays.map((d) {
                final title = d.name.isNotEmpty ? d.name : 'Display ${d.id}';
                final res = (d.width > 0 && d.height > 0) ? '${d.width}x${d.height}' : '';
                return Container(
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                  decoration: BoxDecoration(
                    color: p.segmentedBg,
                    borderRadius: NdRadii.controlBorder,
                    border: Border.all(color: p.divider, width: 1),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      NdIcon(
                        d.isVirtual ? NdIconData.display2 : NdIconData.desktop,
                        size: 13,
                        color: d.isVirtual ? p.accent : p.textSecondary,
                      ),
                      const SizedBox(width: 6),
                      Text(
                        title,
                        style: NdTextStyles.ui(
                          fontSize: 12,
                          fontWeight: FontWeight.w500,
                          color: p.textPrimary,
                        ),
                      ),
                      if (res.isNotEmpty) ...[
                        const SizedBox(width: 6),
                        Text(
                          res,
                          style: NdTextStyles.mono(fontSize: 11, color: p.textSecondary),
                        ),
                      ],
                      if (d.isPrimary) ...[
                        const SizedBox(width: 6),
                        NdBadge(
                          label: l10n.t('主屏', 'Primary'),
                          tone: NdBadgeTone.accent,
                          compact: true,
                        ),
                      ],
                      if (d.isVirtual) ...[
                        const SizedBox(width: 6),
                        NdBadge(
                          label: l10n.t('虚拟屏', 'Virtual'),
                          tone: NdBadgeTone.cloud,
                          compact: true,
                        ),
                      ],
                    ],
                  ),
                );
              }).toList(growable: false),
            ),
            const SizedBox(height: 12),
          ],
          _SwitchSettingRow(
            title: l10n.privacyScreen,
            subtitle: privacyActive
                ? l10n.t(
                    '隐私屏已激活${dp != null && dp.privacyMethod.isNotEmpty ? ' (${dp.privacyMethod})' : ''}，本机物理屏幕已遮蔽。',
                    'Privacy screen active${dp != null && dp.privacyMethod.isNotEmpty ? ' (${dp.privacyMethod})' : ''}.',
                  )
                : l10n.t(
                    '远控时熄灭或遮蔽本机物理显示器，防止旁人窥屏。',
                    'Blank or dim local physical display during remote sessions.',
                  ),
            value: privacyActive,
            busy: widget.store.isBusy('localPrivacy'),
            onChanged: (val) async {
              try {
                await widget.store.toggleLocalPrivacy(val);
                widget.toasts.ok(
                  val
                      ? l10n.t('已开启本机隐私屏', 'Local privacy screen enabled')
                      : l10n.t('已关闭本机隐私屏', 'Local privacy screen disabled'),
                );
              } catch (e) {
                widget.toasts.err(_friendlyError(e));
              }
            },
          ),
          Divider(height: 16, color: p.divider),
          _SwitchSettingRow(
            title: l10n.virtualDisplay,
            subtitle: vdSupported
                ? (vdActive
                    ? l10n.t(
                        '独立虚拟屏运行中 (${dp?.virtualDisplayWidth ?? 1920}x${dp?.virtualDisplayHeight ?? 1080} @ ${dp?.virtualDisplayFps ?? 60}Hz)',
                        'Isolated virtual display active (${dp?.virtualDisplayWidth ?? 1920}x${dp?.virtualDisplayHeight ?? 1080} @ ${dp?.virtualDisplayFps ?? 60}Hz)',
                      )
                    : l10n.t(
                        '创建独立的虚拟显示器用于串流或无头主机渲染。',
                        'Create an isolated virtual display for headless or private streaming.',
                      ))
                : l10n.t(
                    '当前系统环境暂未检测到可用的虚拟显示驱动。',
                    'Virtual display driver is not currently available on this host.',
                  ),
            value: vdActive,
            enabled: vdSupported,
            busy: widget.store.isBusy('localVd'),
            onChanged: (val) async {
              try {
                await widget.store.setLocalVirtualDisplay(enabled: val);
                widget.toasts.ok(
                  val
                      ? l10n.t('已启用独立虚拟屏', 'Isolated virtual display enabled')
                      : l10n.t('已关闭独立虚拟屏', 'Isolated virtual display disabled'),
                );
              } catch (e) {
                widget.toasts.err(_friendlyError(e));
              }
            },
          ),
        ],
      ),
    );
  }

  Widget _buildPermissionsCard(
    BuildContext context,
    NdL10n l10n,
    LocalHostPermissions? perms,
    LocalHostState lh,
  ) {
    final p = context.nd;
    final screenOk = perms?.screenRecording ?? true;
    final axOk = perms?.accessibility ?? true;
    final sshOk = perms?.sshRemoteLogin ?? lh.sshRunning;

    return NdCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          NdSectionHeader(
            leading: NdIcon(NdIconData.shield, size: 15, color: p.accent),
            title: l10n.permissionsTitle,
            detail: perms != null && perms.platform.isNotEmpty
                ? perms.platform.toUpperCase()
                : null,
            trailing: NdAsyncButton(
              icon: NdIconData.refresh,
              label: l10n.refresh,
              size: NdButtonSize.small,
              variant: NdButtonVariant.ghost,
              onPressed: () async {
                await widget.store.refreshPermissions();
              },
            ),
          ),
          _PermissionRow(
            title: l10n.t('屏幕录制权限', 'Screen Recording'),
            subtitle: l10n.t('允许捕获本机桌面画面进行串流', 'Required to capture desktop video frames'),
            granted: screenOk,
            l10n: l10n,
            onGrant: () => _requestPermission('screen_recording'),
          ),
          Divider(height: 14, color: p.divider),
          _PermissionRow(
            title: l10n.t('辅助功能权限', 'Accessibility'),
            subtitle: l10n.t('允许远控端控制键盘与鼠标输入', 'Required to inject remote mouse & keyboard events'),
            granted: axOk,
            l10n: l10n,
            onGrant: () => _requestPermission('accessibility'),
          ),
          Divider(height: 14, color: p.divider),
          _PermissionRow(
            title: l10n.t('远程登录 (SSH)', 'Remote Login (SSH)'),
            subtitle: l10n.t('允许通过 SSH 终端、VS Code 与端口转发连接本机', 'Required for SSH terminal, VS Code, and port forwards'),
            granted: sshOk,
            l10n: l10n,
            onGrant: () => _requestPermission('ssh'),
          ),
        ],
      ),
    );
  }

  Widget _buildSecurityPasswordCard(
    BuildContext context,
    NdL10n l10n,
    AccessPasswordState? pwdState,
  ) {
    final p = context.nd;
    final requireSecondary = pwdState?.requireSameAccountPassword ?? false;
    final authCount = pwdState?.authorizedCount ?? 0;
    final pwd = pwdState?.password ?? '';

    return NdCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          NdSectionHeader(
            leading: NdIcon(NdIconData.lock, size: 15, color: p.accent),
            title: l10n.t('本机安全与访问密码', 'Local Security & Access Password'),
            trailing: NdBadge(
              label: l10n.t('已记住设备: $authCount', 'Trusted: $authCount'),
              tone: authCount > 0 ? NdBadgeTone.accent : NdBadgeTone.neutral,
              compact: true,
            ),
          ),
          _SwitchSettingRow(
            title: l10n.t(
              '同账号设备需二次密码验证',
              'Require Secondary Password for Same-Account Devices',
            ),
            subtitle: requireSecondary
                ? l10n.t(
                    '已开启二次密码：同账号设备首次远控或文件传输需输入下方访问密码（适合与好友共用账号联机）。',
                    'Secondary password enabled: same-account devices must enter the access password below on first connect.',
                  )
                : l10n.t(
                    '当前已开启「同账号设备免密直连」：同账号名下设备一键直连；开启此开关可启用二次密码保护。',
                    'Same-account passwordless direct connect is ON by default. Enable this switch to require a secondary password.',
                  ),
            value: requireSecondary,
            busy: widget.store.isBusy('accessPassword'),
            onChanged: (val) async {
              try {
                await widget.store.updateAccessPassword(
                  action: 'set_policy',
                  requireSameAccountPassword: val,
                );
                widget.toasts.ok(
                  val
                      ? l10n.t('已开启同账号二次密码保护', 'Secondary password policy enabled')
                      : l10n.t('已恢复同账号免密直连', 'Same-account passwordless connect enabled'),
                );
              } catch (e) {
                widget.toasts.err(_friendlyError(e));
              }
            },
          ),
          Divider(height: 16, color: p.divider),
          _SwitchSettingRow(
            title: l10n.autoLockOnDisconnect,
            subtitle: l10n.autoLockOnDisconnectSub,
            value: widget.store.engineState.settings.autoLockOnDisconnect,
            busy: widget.store.isBusy('updateSettings'),
            onChanged: (val) async {
              try {
                await widget.store.updateSettings(autoLockOnDisconnect: val);
                widget.toasts.ok(
                  val
                      ? l10n.t('已开启远控断开后自动锁屏', 'Auto-lock on disconnect enabled')
                      : l10n.t('已关闭远控断开后自动锁屏', 'Auto-lock on disconnect disabled'),
                );
              } catch (e) {
                widget.toasts.err(_friendlyError(e));
              }
            },
          ),
          const SizedBox(height: 10),
          Row(
            children: [
              Expanded(
                child: Text(
                  l10n.t(
                    '手动立即锁定当前系统会话，保护本机屏幕隐私。',
                    'Immediately lock the local OS session to protect screen privacy.',
                  ),
                  style: NdTextStyles.ui(fontSize: 12, color: p.textSecondary),
                ),
              ),
              const SizedBox(width: 12),
              NdAsyncButton(
                icon: NdIconData.lock,
                label: l10n.lockScreenNow,
                variant: NdButtonVariant.secondary,
                size: NdButtonSize.small,
                onPressed: () async {
                  try {
                    final msg = await widget.store.lockLocalScreen();
                    widget.toasts.ok(
                      msg.isNotEmpty ? msg : l10n.lockScreenTriggered,
                    );
                  } catch (e) {
                    widget.toasts.err(_friendlyError(e));
                  }
                },
              ),
            ],
          ),
          Divider(height: 16, color: p.divider),
          Text(
            l10n.t(
              '本机访问密码仅存于本机（永不上传服务器）；开启二次密码后远控与文件传输均需验证。',
              'Stored strictly locally (never uploaded). Verified for remote control and file transfer when enabled.',
            ),
            style: NdTextStyles.ui(fontSize: 12, color: p.textSecondary),
          ),
          const SizedBox(height: 10),
          if (_editingPassword)
            Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: _pwdEditController,
                    autofocus: true,
                    style: NdTextStyles.mono(fontSize: 13, color: p.textPrimary),
                    decoration: InputDecoration(
                      hintText: l10n.t('输入新的访问密码（至少 4 位）', 'Enter new access password (min 4 chars)'),
                    ),
                    onSubmitted: (_) => unawaited(_saveAccessPassword()),
                  ),
                ),
                const SizedBox(width: 8),
                NdAsyncButton(
                  label: l10n.save,
                  variant: NdButtonVariant.primary,
                  size: NdButtonSize.small,
                  onPressed: _saveAccessPassword,
                ),
                const SizedBox(width: 6),
                NdButton(
                  label: l10n.cancel,
                  variant: NdButtonVariant.ghost,
                  size: NdButtonSize.small,
                  onPressed: () => setState(() => _editingPassword = false),
                ),
              ],
            )
          else
            Wrap(
              spacing: 6,
              runSpacing: 6,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                  decoration: BoxDecoration(
                    color: p.windowBg,
                    borderRadius: NdRadii.controlBorder,
                    border: Border.all(color: p.border, width: 1),
                  ),
                  child: SelectableText(
                    _revealPassword ? (pwd.isNotEmpty ? pwd : '—') : '•••••••••',
                    style: NdTextStyles.mono(
                      fontSize: 13.5,
                      fontWeight: FontWeight.w700,
                      color: p.textPrimary,
                      letterSpacing: 1.0,
                    ),
                  ),
                ),
                NdButton(
                  icon: _revealPassword ? NdIconData.eyeOff : NdIconData.eye,
                  label: _revealPassword ? l10n.t('隐藏', 'Hide') : l10n.t('显示', 'Show'),
                  size: NdButtonSize.small,
                  onPressed: () => setState(() => _revealPassword = !_revealPassword),
                ),
                NdBriefBusyButton(
                  icon: NdIconData.copy,
                  label: l10n.copy,
                  feedbackLabel: l10n.copied,
                  size: NdButtonSize.small,
                  onPressed: pwd.isEmpty
                      ? null
                      : () {
                          Clipboard.setData(ClipboardData(text: pwd));
                          widget.toasts.ok(l10n.t('访问密码已复制', 'Access password copied'));
                        },
                ),
                NdButton(
                  icon: NdIconData.edit,
                  label: l10n.edit,
                  size: NdButtonSize.small,
                  onPressed: () {
                    _pwdEditController.text = pwd;
                    setState(() => _editingPassword = true);
                  },
                ),
                NdAsyncButton(
                  icon: NdIconData.refresh,
                  label: l10n.regeneratePassword,
                  size: NdButtonSize.small,
                  onPressed: () async {
                    try {
                      await widget.store.updateAccessPassword(action: 'regenerate');
                      widget.toasts.ok(l10n.t('访问密码已随机重置', 'Access password regenerated'));
                    } catch (e) {
                      widget.toasts.err(_friendlyError(e));
                    }
                  },
                ),
                if (authCount > 0)
                  NdAsyncButton(
                    icon: NdIconData.trash,
                    label: '${l10n.revokeAllClients} ($authCount)',
                    variant: NdButtonVariant.danger,
                    size: NdButtonSize.small,
                    onPressed: () async {
                      try {
                        await widget.store.updateAccessPassword(action: 'revoke_all');
                        widget.toasts.info(
                          l10n.t('已撤销所有已授权设备', 'All trusted clients revoked'),
                        );
                      } catch (e) {
                        widget.toasts.err(_friendlyError(e));
                      }
                    },
                  ),
              ],
            ),
        ],
      ),
    );
  }

  Widget _buildEncoderPortCard(
    BuildContext context,
    NdL10n l10n,
    LocalHostState lh,
  ) {
    final p = context.nd;
    final options = _encoderOptionsForPlatform(l10n, _selectedEncoder);

    return NdCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          NdSectionHeader(
            leading: NdIcon(NdIconData.sliders, size: 15, color: p.accent),
            title: l10n.t('编码器与端口', 'Encoder & Port'),
          ),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                flex: 3,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      l10n.t('硬件编码器', 'Hardware Encoder'),
                      style: NdTextStyles.ui(
                        fontSize: 12,
                        fontWeight: FontWeight.w500,
                        color: p.textSecondary,
                      ),
                    ),
                    const SizedBox(height: 6),
                    DropdownButtonFormField<String>(
                      key: ValueKey<String>(_selectedEncoder),
                      initialValue: _selectedEncoder,
                      isExpanded: true,
                      dropdownColor: p.modalBg,
                      style: NdTextStyles.ui(fontSize: 12.5, color: p.textPrimary),
                      items: options
                          .map(
                            (opt) => DropdownMenuItem<String>(
                              value: opt.$1,
                              child: Text(opt.$2, overflow: TextOverflow.ellipsis),
                            ),
                          )
                          .toList(growable: false),
                      onChanged: (v) {
                        if (v == null) return;
                        setState(() {
                          _selectedEncoder = v;
                          _encoderDirty = true;
                        });
                      },
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                flex: 2,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      l10n.t('监听端口', 'Host Port'),
                      style: NdTextStyles.ui(
                        fontSize: 12,
                        fontWeight: FontWeight.w500,
                        color: p.textSecondary,
                      ),
                    ),
                    const SizedBox(height: 6),
                    TextField(
                      controller: _portController,
                      keyboardType: TextInputType.number,
                      inputFormatters: <TextInputFormatter>[
                        FilteringTextInputFormatter.digitsOnly,
                      ],
                      style: NdTextStyles.mono(fontSize: 12.5, color: p.textPrimary),
                      decoration: InputDecoration(
                        hintText: '47989',
                        errorText: _portError,
                      ),
                      onChanged: (_) => _encoderDirty = true,
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: [
              NdAsyncButton(
                icon: NdIconData.check,
                label: l10n.saveAndApply,
                variant: NdButtonVariant.primary,
                onPressed: _saveEncoderConfig,
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _StatusRow extends StatelessWidget {
  const _StatusRow({required this.label, required this.badge});

  final String label;
  final Widget badge;

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    return Row(
      children: [
        Expanded(
          child: Text(
            label,
            style: NdTextStyles.ui(fontSize: 12.5, color: p.textPrimary),
          ),
        ),
        badge,
      ],
    );
  }
}

class _SwitchSettingRow extends StatelessWidget {
  const _SwitchSettingRow({
    required this.title,
    required this.subtitle,
    required this.value,
    required this.onChanged,
    this.enabled = true,
    this.busy = false,
  });

  final String title;
  final String subtitle;
  final bool value;
  final ValueChanged<bool> onChanged;
  final bool enabled;
  final bool busy;

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                title,
                style: NdTextStyles.ui(
                  fontSize: 13,
                  fontWeight: FontWeight.w500,
                  color: enabled ? p.textPrimary : p.textTertiary,
                ),
              ),
              const SizedBox(height: 2),
              Text(
                subtitle,
                style: NdTextStyles.ui(fontSize: 11.5, color: p.textSecondary),
              ),
            ],
          ),
        ),
        const SizedBox(width: 12),
        if (busy)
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
            value: value,
            onChanged: enabled ? onChanged : null,
          ),
      ],
    );
  }
}

class _PermissionRow extends StatelessWidget {
  const _PermissionRow({
    required this.title,
    required this.subtitle,
    required this.granted,
    required this.l10n,
    required this.onGrant,
  });

  final String title;
  final String subtitle;
  final bool granted;
  final NdL10n l10n;
  final Future<void> Function() onGrant;

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                title,
                style: NdTextStyles.ui(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w500,
                  color: p.textPrimary,
                ),
              ),
              const SizedBox(height: 2),
              Text(
                subtitle,
                style: NdTextStyles.ui(fontSize: 11.5, color: p.textSecondary),
              ),
            ],
          ),
        ),
        const SizedBox(width: 10),
        NdBadge(
          label: granted ? l10n.t('已授权', 'Granted') : l10n.t('待授权', 'Required'),
          tone: granted ? NdBadgeTone.online : NdBadgeTone.warning,
          compact: true,
        ),
        if (!granted) ...[
          const SizedBox(width: 8),
          NdAsyncButton(
            label: l10n.t('去授权', 'Grant / Settings'),
            size: NdButtonSize.small,
            onPressed: onGrant,
          ),
        ],
      ],
    );
  }
}
