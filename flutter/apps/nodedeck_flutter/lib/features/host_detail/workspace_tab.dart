import 'dart:async';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:nodedeck_client/nodedeck_client.dart';
import 'package:nodedeck_ui/nodedeck_ui.dart';

/// Workspace tab inside [HostDetailView] (shown only when `caps.supportsSsh`):
/// - VS Code Remote-SSH launcher with recent/discovered workspace chips and
///   SMB / SFTP quick open
/// - Directory Mounts manager (NO duplicate File Transfer card, as File
///   Transfer lives in the Hero Launchpad Bar).
class WorkspaceTab extends StatefulWidget {
  const WorkspaceTab({
    super.key,
    required this.store,
    required this.toasts,
    required this.host,
    required this.probe,
    required this.onAddMount,
  });

  final NdAppStore store;
  final NdToastController toasts;
  final HostConfig host;
  final HostProbe? probe;
  final VoidCallback onAddMount;

  @override
  State<WorkspaceTab> createState() => _WorkspaceTabState();
}

class _WorkspaceTabState extends State<WorkspaceTab> {
  late final TextEditingController _pathController;
  bool _refreshingWorkspaces = false;
  bool _refreshingMounts = false;

  @override
  void initState() {
    super.initState();
    _pathController = TextEditingController(
      text: _initialPathFor(widget.host),
    );
    unawaited(_initialLoad());
  }

  @override
  void didUpdateWidget(covariant WorkspaceTab oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.host.id != widget.host.id) {
      _pathController.text = _initialPathFor(widget.host);
    }
  }

  @override
  void dispose() {
    _pathController.dispose();
    super.dispose();
  }

  String _initialPathFor(HostConfig host) {
    if (host.recentVscodePaths.isNotEmpty) {
      return host.recentVscodePaths.first;
    }
    final plat = host.platform.toLowerCase();
    if (plat.contains('win')) {
      return host.sshUser.isNotEmpty ? 'C:/Users/${host.sshUser}' : 'C:/Users';
    }
    if (plat.contains('mac') || plat.contains('darwin')) {
      return host.sshUser.isNotEmpty && host.sshUser != 'root'
          ? '/Users/${host.sshUser}'
          : '/Users';
    }
    if (host.sshUser.isNotEmpty && host.sshUser != 'root') {
      return '/home/${host.sshUser}';
    }
    return '/home';
  }

  Future<void> _initialLoad() async {
    try {
      await Future.wait<void>([
        widget.store.refreshVsCodeWorkspaces().then((_) {}),
        widget.store.refreshMounts().then((_) {}),
      ]);
    } catch (_) {
      // Background refresh is best-effort.
    }
  }

  Future<void> _refreshWorkspaces() async {
    if (_refreshingWorkspaces) return;
    setState(() => _refreshingWorkspaces = true);
    try {
      await widget.store.refreshVsCodeWorkspaces();
    } catch (e) {
      widget.toasts.err(e.toString());
    } finally {
      if (mounted) setState(() => _refreshingWorkspaces = false);
    }
  }

  Future<void> _refreshMounts() async {
    if (_refreshingMounts) return;
    setState(() => _refreshingMounts = true);
    try {
      await widget.store.refreshMounts();
    } catch (e) {
      widget.toasts.err(e.toString());
    } finally {
      if (mounted) setState(() => _refreshingMounts = false);
    }
  }

  List<_WorkspaceChipItem> _collectWorkspaces() {
    final host = widget.host;
    final aliasLow = host.alias.trim().toLowerCase();
    final primaryLow = host.primaryAddress.trim().toLowerCase();
    final hostnameLow = host.hostname.trim().toLowerCase();

    final seen = <String>{};
    final out = <_WorkspaceChipItem>[];

    for (final ws in widget.store.vscodeWorkspaces) {
      final wsHost = ws.hostAlias.trim().toLowerCase();
      final matches = wsHost.isNotEmpty &&
          (wsHost == aliasLow ||
              (primaryLow.isNotEmpty && wsHost == primaryLow) ||
              (hostnameLow.isNotEmpty && wsHost == hostnameLow));
      if (!matches) continue;
      if (seen.add(ws.remotePath)) {
        out.add(_WorkspaceChipItem(
          title: ws.title,
          remotePath: ws.remotePath,
          isOpen: ws.isOpen,
        ));
      }
    }

    for (final path in host.recentVscodePaths) {
      final trimmed = path.trim();
      if (trimmed.isEmpty || !seen.add(trimmed)) continue;
      final clean = trimmed.replaceAll(RegExp(r'/+$'), '');
      final idx = clean.lastIndexOf('/');
      final title = idx >= 0 && idx < clean.length - 1
          ? clean.substring(idx + 1)
          : trimmed;
      out.add(_WorkspaceChipItem(
        title: title,
        remotePath: trimmed,
        isOpen: false,
      ));
    }

    return out;
  }

  Future<void> _openVsCode(String remotePath) async {
    final l10n = widget.store.l10n;
    try {
      await widget.store.openVsCode(
        widget.host.id,
        remotePath: remotePath,
      );
      widget.toasts.ok(l10n.t('正在启动 VS Code Remote-SSH…', 'Launching VS Code Remote-SSH…'));
    } catch (e) {
      widget.toasts.err(e.toString());
    }
  }

  Future<void> _openQuickProtocol(String scheme) async {
    final host = widget.host;
    final addr = (widget.probe != null && widget.probe!.activeAddress.isNotEmpty)
        ? widget.probe!.activeAddress
        : host.primaryAddress;
    if (addr.isEmpty) {
      widget.toasts.err(widget.store.l10n.t('设备地址为空', 'Host address is empty'));
      return;
    }
    final userPrefix =
        host.sshUser.isNotEmpty ? '${Uri.encodeComponent(host.sshUser)}@' : '';
    final portSuffix =
        scheme == 'sftp' && host.sshPort != 22 ? ':${host.sshPort}' : '';
    final url = '$scheme://$userPrefix$addr$portSuffix';
    try {
      await widget.store.openUrl(url);
    } catch (e) {
      widget.toasts.err(e.toString());
    }
  }

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    final l10n = widget.store.l10n;
    final workspaces = _collectWorkspaces();
    final mounts = widget.store.mountsForHost(widget.host.id);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // VS Code Remote-SSH Card
        NdCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              NdSectionHeader(
                leading: NdIcon(NdIconData.terminal, size: 15, color: p.accent),
                title: l10n.vscodeTitle,
                trailing: NdButton(
                  icon: NdIconData.refresh,
                  variant: NdButtonVariant.iconOnly,
                  size: NdButtonSize.small,
                  loading: _refreshingWorkspaces,
                  tooltip: l10n.refresh,
                  onPressed: _refreshWorkspaces,
                ),
              ),
              Row(
                children: [
                  Expanded(
                    child: SizedBox(
                      height: 30,
                      child: TextField(
                        controller: _pathController,
                        style: NdTextStyles.mono(
                          fontSize: 12,
                          color: p.textPrimary,
                        ),
                        decoration: InputDecoration(
                          hintText: '/home/user/project',
                          contentPadding: const EdgeInsets.symmetric(
                            horizontal: 10,
                            vertical: 0,
                          ),
                        ),
                        onSubmitted: (v) {
                          final trimmed = v.trim();
                          _openVsCode(trimmed.isNotEmpty ? trimmed : '/home');
                        },
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  NdAsyncButton(
                    label: l10n.openVscode,
                    icon: NdIconData.externalLink,
                    variant: NdButtonVariant.primary,
                    onPressed: () async {
                      final trimmed = _pathController.text.trim();
                      await _openVsCode(trimmed.isNotEmpty ? trimmed : '/home');
                    },
                  ),
                  const SizedBox(width: 6),
                  NdAsyncButton(
                    label: l10n.t('新窗口', 'New Window'),
                    icon: NdIconData.plus,
                    variant: NdButtonVariant.secondary,
                    onPressed: () => _openVsCode(''),
                  ),
                ],
              ),
              if (workspaces.isNotEmpty) ...[
                const SizedBox(height: 10),
                Text(
                  l10n.t('最近与已发现的工作区', 'Recent & Discovered Workspaces'),
                  style: NdTextStyles.ui(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w500,
                    color: p.textSecondary,
                  ),
                ),
                const SizedBox(height: 6),
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: workspaces
                      .map(
                        (ws) => _WorkspaceChip(
                          item: ws,
                          onTap: () {
                            _pathController.text = ws.remotePath;
                            _openVsCode(ws.remotePath);
                          },
                        ),
                      )
                      .toList(growable: false),
                ),
              ],
              const SizedBox(height: 12),
              Divider(height: 1, thickness: 1, color: p.divider),
              const SizedBox(height: 10),
              // SMB / SFTP Quick Open row
              Wrap(
                spacing: 8,
                runSpacing: 6,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Text(
                    l10n.t('快捷协议访问', 'Quick Protocol Open'),
                    style: NdTextStyles.ui(
                      fontSize: 11.5,
                      fontWeight: FontWeight.w500,
                      color: p.textSecondary,
                    ),
                  ),
                  NdButton(
                    label: 'SFTP',
                    icon: NdIconData.folder,
                    variant: NdButtonVariant.secondary,
                    size: NdButtonSize.small,
                    onPressed: () => _openQuickProtocol('sftp'),
                  ),
                  NdButton(
                    label: 'SMB',
                    icon: NdIconData.drive,
                    variant: NdButtonVariant.secondary,
                    size: NdButtonSize.small,
                    onPressed: () => _openQuickProtocol('smb'),
                  ),
                  NdButton(
                    label: l10n.openSshConfig,
                    icon: NdIconData.file,
                    variant: NdButtonVariant.ghost,
                    size: NdButtonSize.small,
                    onPressed: () async {
                      try {
                        await widget.store.openSshConfig();
                      } catch (e) {
                        widget.toasts.err(e.toString());
                      }
                    },
                  ),
                ],
              ),
            ],
          ),
        ),

        const SizedBox(height: 14),

        // Directory Mounts Card
        NdCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              NdSectionHeader(
                leading: NdIcon(NdIconData.drive, size: 15, color: p.accent),
                title: l10n.mountsTitle,
                detail: mounts.isNotEmpty ? '${mounts.length}' : null,
                trailing: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    NdButton(
                      icon: NdIconData.refresh,
                      variant: NdButtonVariant.iconOnly,
                      size: NdButtonSize.small,
                      loading: _refreshingMounts,
                      tooltip: l10n.refresh,
                      onPressed: _refreshMounts,
                    ),
                    const SizedBox(width: 4),
                    NdButton(
                      label: l10n.addMount,
                      icon: NdIconData.folderPlus,
                      variant: NdButtonVariant.secondary,
                      size: NdButtonSize.small,
                      onPressed: widget.onAddMount,
                    ),
                  ],
                ),
              ),
              if (mounts.isEmpty)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 14),
                  child: Center(
                    child: Text(
                      l10n.t(
                        '暂无远程目录挂载，点击「新增挂载」将远端目录映射为本地磁盘文件夹。',
                        'No directory mounts configured. Click Add Mount to map a remote folder locally.',
                      ),
                      textAlign: TextAlign.center,
                      style: NdTextStyles.ui(
                        fontSize: 12,
                        color: p.textTertiary,
                      ),
                    ),
                  ),
                )
              else
                for (var i = 0; i < mounts.length; i++) ...[
                  if (i > 0) Divider(height: 1, thickness: 1, color: p.divider),
                  _MountRuleRow(
                    mount: mounts[i],
                    store: widget.store,
                    toasts: widget.toasts,
                    l10n: l10n,
                  ),
                ],
            ],
          ),
        ),
      ],
    );
  }
}

class _WorkspaceChipItem {
  const _WorkspaceChipItem({
    required this.title,
    required this.remotePath,
    required this.isOpen,
  });

  final String title;
  final String remotePath;
  final bool isOpen;
}

class _WorkspaceChip extends StatefulWidget {
  const _WorkspaceChip({
    required this.item,
    required this.onTap,
  });

  final _WorkspaceChipItem item;
  final VoidCallback onTap;

  @override
  State<_WorkspaceChip> createState() => _WorkspaceChipState();
}

class _WorkspaceChipState extends State<_WorkspaceChip> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    return Tooltip(
      message: widget.item.remotePath,
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) => setState(() => _hovered = true),
        onExit: (_) => setState(() => _hovered = false),
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: widget.onTap,
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 100),
            padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
            decoration: BoxDecoration(
              color: _hovered ? p.cardHover : p.segmentedBg,
              borderRadius: NdRadii.controlBorder,
              border: Border.all(
                color: widget.item.isOpen
                    ? p.online.withValues(alpha: 0.45)
                    : p.border,
                width: 1,
              ),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (widget.item.isOpen) ...[
                  const NdStatusDot(status: NdStatusKind.online, size: 6),
                  const SizedBox(width: 6),
                ] else ...[
                  NdIcon(NdIconData.folder, size: 12, color: p.textSecondary),
                  const SizedBox(width: 5),
                ],
                Text(
                  widget.item.title,
                  style: NdTextStyles.ui(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: p.textPrimary,
                  ),
                ),
                const SizedBox(width: 6),
                ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 160),
                  child: Text(
                    widget.item.remotePath,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: NdTextStyles.mono(
                      fontSize: 10.5,
                      color: p.textTertiary,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _MountRuleRow extends StatelessWidget {
  const _MountRuleRow({
    required this.mount,
    required this.store,
    required this.toasts,
    required this.l10n,
  });

  final MountRule mount;
  final NdAppStore store;
  final NdToastController toasts;
  final NdL10n l10n;

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          NdStatusDot(
            status: mount.mounted ? NdStatusKind.online : NdStatusKind.checking,
            size: 7,
            glow: mount.mounted,
          ),
          const SizedBox(width: 9),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Row(
                  children: [
                    Flexible(
                      child: Text(
                        mount.name.isNotEmpty ? mount.name : mount.remotePath,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: NdTextStyles.ui(
                          fontSize: 12.5,
                          fontWeight: FontWeight.w600,
                          color: p.textPrimary,
                        ),
                      ),
                    ),
                    if (mount.readOnly) ...[
                      const SizedBox(width: 6),
                      const NdBadge(
                        label: 'RO',
                        tone: NdBadgeTone.neutral,
                        compact: true,
                      ),
                    ],
                    if (mount.autoMount) ...[
                      const SizedBox(width: 6),
                      NdBadge(
                        label: l10n.auto,
                        tone: NdBadgeTone.accent,
                        compact: true,
                      ),
                    ],
                  ],
                ),
                const SizedBox(height: 3),
                Text(
                  '${mount.remotePath} -> ${mount.localPath}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: NdTextStyles.mono(
                    fontSize: 11,
                    color: p.textSecondary,
                  ),
                ),
                if (mount.error.isNotEmpty) ...[
                  const SizedBox(height: 3),
                  Text(
                    mount.error,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: NdTextStyles.ui(
                      fontSize: 11,
                      color: p.critical,
                    ),
                  ),
                ],
              ],
            ),
          ),
          const SizedBox(width: 8),
          NdAsyncButton(
            label: mount.mounted ? l10n.unmountAction : l10n.mountAction,
            variant: mount.mounted
                ? NdButtonVariant.secondary
                : NdButtonVariant.primary,
            size: NdButtonSize.small,
            onPressed: () async {
              try {
                if (mount.mounted) {
                  await store.unmountRule(mount.id);
                  toasts.ok(l10n.t('已卸载目录', 'Unmounted'));
                } else {
                  await store.mountRule(mount.id);
                  toasts.ok(l10n.t('目录挂载成功', 'Mounted'));
                }
              } catch (e) {
                toasts.err(e.toString());
              }
            },
          ),
          const SizedBox(width: 4),
          NdButton(
            label: l10n.openExplorer,
            icon: NdIconData.folder,
            variant: NdButtonVariant.ghost,
            size: NdButtonSize.small,
            onPressed: mount.localPath.isNotEmpty
                ? () async {
                    try {
                      await store.openExplorer(mount.localPath);
                    } catch (e) {
                      toasts.err(e.toString());
                    }
                  }
                : null,
          ),
          const SizedBox(width: 4),
          NdButton(
            icon: NdIconData.trash,
            variant: NdButtonVariant.iconOnly,
            size: NdButtonSize.small,
            tooltip: l10n.delete,
            onPressed: () async {
              try {
                await store.deleteMount(mount.id);
                toasts.ok(l10n.t('已删除挂载规则', 'Mount deleted'));
              } catch (e) {
                toasts.err(e.toString());
              }
            },
          ),
        ],
      ),
    );
  }
}
