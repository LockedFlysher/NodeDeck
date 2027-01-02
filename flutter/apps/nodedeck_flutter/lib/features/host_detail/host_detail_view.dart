import 'dart:io' show Platform;

import 'package:flutter/foundation.dart' show kIsWeb;
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:nodedeck_client/nodedeck_client.dart';
import 'package:nodedeck_ui/nodedeck_ui.dart';

import '../modals/remote_host_update_dialog.dart';
import 'overview_tab.dart';
import 'remote_network_tab.dart';
import 'workspace_tab.dart';

/// Main detail pane for the currently selected host.
///
/// Enforces strict zero-duplicate-buttons discipline: primary Remote Desktop,
/// Side Display, Terminal, File Transfer, and conditional Wake buttons appear
/// exclusively in the Hero Launchpad Header.
class HostDetailView extends StatelessWidget {
  const HostDetailView({
    super.key,
    required this.store,
    required this.toasts,
    required this.onAddHost,
    required this.onEditHost,
    required this.onOpenFileTransfer,
    required this.onOpenPtyTerminal,
    required this.onPairPin,
    required this.onAddForward,
    required this.onOpenEncoderSettings,
    required this.onAddMount,
    this.onStartStream,
    this.compactMode = false,
  });

  final NdAppStore store;
  final NdToastController toasts;
  final VoidCallback onAddHost;
  final void Function(HostConfig host) onEditHost;
  final void Function(HostConfig host) onOpenFileTransfer;
  final void Function(HostConfig host) onOpenPtyTerminal;
  final void Function(HostConfig host) onPairPin;
  final VoidCallback onAddForward;
  final void Function(HostConfig host) onOpenEncoderSettings;
  final VoidCallback onAddMount;
  final Future<void> Function(
    HostConfig host, {
    bool secondaryDisplay,
    String? placement,
  })? onStartStream;
  final bool compactMode;

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    final isMac = !kIsWeb && Platform.isMacOS;

    return ListenableBuilder(
      listenable: store,
      builder: (context, _) {
        final l10n = store.l10n;
        final host = store.selectedHost;

        if (host == null) {
          return ColoredBox(
            color: p.windowBg,
            child: NdEmptyState(
              icon: NdIconData.server,
              title: l10n.noHostTitle,
              subtitle: l10n.noHostSubFor(store.isMobileClient),
              actions: [
                NdButton(
                  label: l10n.addHost,
                  icon: NdIconData.plus,
                  variant: NdButtonVariant.primary,
                  onPressed: onAddHost,
                ),
                NdButton(
                  label: l10n.signInAccount,
                  icon: NdIconData.user,
                  variant: NdButtonVariant.secondary,
                  onPressed: () => store.selectDestination(
                    NdDestination.settings,
                    settingsTab: NdSettingsTab.account,
                  ),
                ),
              ],
            ),
          );
        }

        final probe = store.probeFor(host.id);
        final caps = store.capabilitiesFor(host);
        final isMobileClient = store.isMobileClient;
        final showOpsTab = caps.supportsSsh && !isMobileClient;

        final tabs = <NdSegmentItem<NdHostTab>>[
          NdSegmentItem<NdHostTab>(
            value: NdHostTab.overview,
            label: l10n.tabOverview,
            icon: NdIconData.gauge,
          ),
          if (caps.supportsRemoteDesktop || (caps.supportsSsh && !isMobileClient))
            NdSegmentItem<NdHostTab>(
              value: NdHostTab.remote,
              label: l10n.tabRemote,
              icon: NdIconData.desktop,
            ),
          if (showOpsTab)
            NdSegmentItem<NdHostTab>(
              value: NdHostTab.ops,
              label: l10n.tabOps,
              icon: NdIconData.folder,
            ),
        ];

        final NdHostTab effectiveTab;
        if (caps.isSelf || caps.isMobile) {
          effectiveTab = NdHostTab.overview;
        } else {
          final candidate = store.activeHostTab;
          if (tabs.any((t) => t.value == candidate)) {
            effectiveTab = candidate;
          } else {
            effectiveTab = NdHostTab.overview;
          }
        }

        return ColoredBox(
          color: p.windowBg,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              // Hero Launchpad Header
              Container(
                padding: compactMode
                    ? const EdgeInsets.fromLTRB(14, 12, 14, 12)
                    : EdgeInsets.fromLTRB(20, isMac ? 26 : 16, 20, 14),
                decoration: BoxDecoration(
                  color: p.windowBg,
                  border: Border(
                    bottom: BorderSide(color: p.divider, width: 1),
                  ),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    _HeroLaunchpadHeader(
                      store: store,
                      toasts: toasts,
                      host: host,
                      probe: probe,
                      caps: caps,
                      l10n: l10n,
                      onEditHost: onEditHost,
                      onOpenFileTransfer: onOpenFileTransfer,
                      onOpenPtyTerminal: onOpenPtyTerminal,
                      onStartStream: onStartStream,
                    ),
                    if (tabs.length > 1) ...[
                      const SizedBox(height: 14),
                      Align(
                        alignment: Alignment.centerLeft,
                        child: SingleChildScrollView(
                          scrollDirection: Axis.horizontal,
                          child: NdSegmentedBar<NdHostTab>(
                            items: tabs,
                            selected: effectiveTab,
                            onChanged: store.selectHostTab,
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
              ),

              // Active Tab Content
              Expanded(
                child: SingleChildScrollView(
                  padding: compactMode
                      ? const EdgeInsets.fromLTRB(14, 12, 14, 20)
                      : const EdgeInsets.fromLTRB(20, 16, 20, 24),
                  child: Align(
                    alignment: Alignment.topCenter,
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 1120),
                      child: switch (effectiveTab) {
                        NdHostTab.overview => OverviewTab(
                            store: store,
                            toasts: toasts,
                            host: host,
                            probe: probe,
                            caps: caps,
                          ),
                        NdHostTab.remote => RemoteNetworkTab(
                            store: store,
                            toasts: toasts,
                            host: host,
                            probe: probe,
                            caps: caps,
                            onPairPin: onPairPin,
                            onAddForward: onAddForward,
                            onOpenEncoderSettings: onOpenEncoderSettings,
                            onStartStream: onStartStream,
                          ),
                        NdHostTab.ops => WorkspaceTab(
                            store: store,
                            toasts: toasts,
                            host: host,
                            probe: probe,
                            onAddMount: onAddMount,
                          ),
                      },
                    ),
                  ),
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

class _HeroLaunchpadHeader extends StatelessWidget {
  const _HeroLaunchpadHeader({
    required this.store,
    required this.toasts,
    required this.host,
    required this.probe,
    required this.caps,
    required this.l10n,
    required this.onEditHost,
    required this.onOpenFileTransfer,
    required this.onOpenPtyTerminal,
    this.onStartStream,
  });

  final NdAppStore store;
  final NdToastController toasts;
  final HostConfig host;
  final HostProbe? probe;
  final HostCapabilities caps;
  final NdL10n l10n;
  final void Function(HostConfig host) onEditHost;
  final void Function(HostConfig host) onOpenFileTransfer;
  final void Function(HostConfig host) onOpenPtyTerminal;
  final Future<void> Function(
    HostConfig host, {
    bool secondaryDisplay,
    String? placement,
  })? onStartStream;

  Future<void> _proceedStartStream({
    bool secondaryDisplay = false,
    String? placement,
  }) async {
    if (onStartStream != null) {
      await onStartStream!(
        host,
        secondaryDisplay: secondaryDisplay,
        placement: placement,
      );
      return;
    }
    try {
      final res = secondaryDisplay
          ? await store.startSecondaryDisplay(
              host.id,
              placement: placement ?? host.extendPlacement,
            )
          : await store.startStream(host.id);
      if (res.message.isNotEmpty) {
        toasts.ok(res.message);
      }
    } on EngineApiException catch (e) {
      if (e.isHostAuthRequired || e.isHostStreamBusy || e.isLocalStreamActive) {
        return;
      }
      toasts.err(e.message);
    } catch (e) {
      toasts.err(e.toString());
    }
  }

  Future<void> _startStream(
    BuildContext context, {
    bool secondaryDisplay = false,
    String? placement,
  }) async {
    if (store.shouldPromptRemoteUpdateFor(host)) {
      await showRemoteHostUpdateConfirmDialog(
        context,
        store: store,
        toasts: toasts,
        host: host,
        proceedAnywayLabel: l10n.t('直接连接', 'Connect Anyway'),
        onProceedAnyway: () => _proceedStartStream(
          secondaryDisplay: secondaryDisplay,
          placement: placement,
        ),
      );
      return;
    }
    await _proceedStartStream(
      secondaryDisplay: secondaryDisplay,
      placement: placement,
    );
  }

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    final isOnline = caps.isSelf || (probe?.online ?? false);
    final sunshineReachable = probe?.sunshineReachable ?? false;
    final sunshinePaired = probe?.sunshinePaired ?? false;
    final sunshineBusy = probe?.sunshineBusy ?? false;
    final routeBadge = probe?.routeBadge ?? '';
    final latencyMs = probe?.latencyMs;
    final address = (probe != null && probe!.activeAddress.isNotEmpty)
        ? probe!.activeAddress
        : host.primaryAddress;

    final leftIdentity = Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        HostAvatar(
          alias: host.alias,
          platform: caps.platform,
          size: 52,
        ),
        const SizedBox(width: 14),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              // H1 Alias + This Device / OS badge
              Wrap(
                spacing: 7,
                runSpacing: 5,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Text(
                    host.alias,
                    style: NdTextStyles.ui(
                      fontSize: 23,
                      fontWeight: FontWeight.w700,
                      color: p.textPrimary,
                      letterSpacing: -0.35,
                      height: 1.15,
                    ),
                  ),
                  if (caps.isSelf)
                    NdBadge(
                      label: l10n.thisDevice,
                      tone: NdBadgeTone.accent,
                    ),
                  if (caps.platformLabel.isNotEmpty)
                    NdBadge(
                      label: caps.platformLabel,
                      tone: NdBadgeTone.neutral,
                    ),
                  if (!caps.isSelf &&
                      !caps.isMobile &&
                      probe != null &&
                      probe!.displayAgentVersion.isNotEmpty) ...[
                    NdBadge(
                      key: const ValueKey<String>('host_agent_version_badge'),
                      label: probe!.displayAgentVersion,
                      tone: (isOnline &&
                              probe!.isBehindVersion(store.expectedHostVersion))
                          ? NdBadgeTone.warning
                          : NdBadgeTone.neutral,
                      mono: true,
                      compact: true,
                    ),
                    if (isOnline &&
                        probe!.isBehindVersion(store.expectedHostVersion))
                      MouseRegion(
                        cursor: SystemMouseCursors.click,
                        child: GestureDetector(
                          onTap: () => showRemoteHostUpdateConfirmDialog(
                            context,
                            store: store,
                            toasts: toasts,
                            host: host,
                          ),
                          child: NdBadge(
                            key: const ValueKey<String>('host_remote_update_badge'),
                            label: l10n.t(
                              '更新至 v${store.expectedHostVersion}',
                              'Update to v${store.expectedHostVersion}',
                            ),
                            tone: NdBadgeTone.accent,
                            icon: NdIconData.downloadCircle,
                            compact: true,
                          ),
                        ),
                      ),
                  ],
                  NdBadge(
                    label: host.isLan
                        ? l10n.lanBadge
                        : (host.isCloud ? l10n.cloudBadge : l10n.sshBadge),
                    tone: host.isLan
                        ? NdBadgeTone.accent
                        : (host.isCloud ? NdBadgeTone.cloud : NdBadgeTone.ssh),
                    icon: host.isLan
                        ? NdIconData.wave
                        : (host.isCloud ? NdIconData.cloud : NdIconData.terminal),
                  ),
                ],
              ),
              if (address.isNotEmpty) ...[
                const SizedBox(height: 4),
                Tooltip(
                  message: l10n.t('点击复制地址', 'Click to copy address'),
                  child: MouseRegion(
                    cursor: SystemMouseCursors.click,
                    child: GestureDetector(
                      onTap: () async {
                        await Clipboard.setData(ClipboardData(text: address));
                        toasts.ok('${l10n.copied}: $address');
                      },
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Flexible(
                            child: Text(
                              host.sshUser.isNotEmpty && caps.supportsSsh
                                  ? '${host.sshUser}@$address${host.sshPort != 22 ? ':${host.sshPort}' : ''}'
                                  : address,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: NdTextStyles.mono(
                                fontSize: 12,
                                color: p.textSecondary,
                              ),
                            ),
                          ),
                          const SizedBox(width: 5),
                          NdIcon(
                            NdIconData.copy,
                            size: 11.5,
                            color: p.textTertiary,
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ],
              const SizedBox(height: 8),
              // Status Pills Row
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [
                  NdBadge(
                    label: isOnline ? l10n.online : l10n.offline,
                    tone: isOnline ? NdBadgeTone.online : NdBadgeTone.critical,
                    compact: true,
                  ),
                  if (isOnline && routeBadge.isNotEmpty)
                    NdBadge(
                      label: routeBadge,
                      tone: (probe?.isP2p ?? false)
                          ? NdBadgeTone.online
                          : NdBadgeTone.neutral,
                      compact: true,
                    ),
                  if (isOnline && latencyMs != null)
                    NdBadge(
                      label: '${latencyMs.round()} ms',
                      tone: latencyMs >= 120
                          ? NdBadgeTone.critical
                          : (latencyMs >= 60
                              ? NdBadgeTone.warning
                              : NdBadgeTone.online),
                      compact: true,
                      mono: true,
                    ),
                  if (caps.supportsRemoteDesktop)
                    NdBadge(
                      label: sunshinePaired ? l10n.paired : l10n.unpaired,
                      tone: sunshinePaired
                          ? NdBadgeTone.accent
                          : NdBadgeTone.neutral,
                      compact: true,
                    ),
                  if (sunshineBusy)
                    NdBadge(
                      label: l10n.t('远程会话中', 'In Remote Session'),
                      tone: NdBadgeTone.warning,
                      tooltip: l10n.inUseTooltip,
                      compact: true,
                    ),
                ],
              ),
            ],
          ),
        ),
      ],
    );

    return LayoutBuilder(
      builder: (context, constraints) {
        final wide = constraints.maxWidth >= 820;
        final rightActions = _buildRightActionBar(
          context,
          isOnline: isOnline,
          sunshineReachable: sunshineReachable,
          alignEnd: wide,
        );
        if (wide) {
          return Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(child: leftIdentity),
              const SizedBox(width: 16),
              rightActions,
            ],
          );
        }
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            leftIdentity,
            const SizedBox(height: 12),
            rightActions,
          ],
        );
      },
    );
  }

  Widget _buildRightActionBar(
    BuildContext context, {
    required bool isOnline,
    required bool sunshineReachable,
    bool alignEnd = true,
  }) {
    final p = context.nd;
    final connecting = store.isConnectingStream;
    final isMobileClient = store.isMobileClient;
    final isMobileSelf = caps.isMobile || isMobileClient;
    final showWake = !caps.isSelf && !caps.isMobile && !isOnline;

    return Wrap(
      spacing: 7,
      runSpacing: 7,
      alignment: alignEnd ? WrapAlignment.end : WrapAlignment.start,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        if (caps.isSelf) ...[
          if (!isMobileSelf && caps.supportsPty)
            NdButton(
              label: l10n.openTerminal,
              icon: NdIconData.terminal,
              variant: NdButtonVariant.secondary,
              onPressed: () => onOpenPtyTerminal(host),
            ),
          if (isMobileSelf)
            NdButton(
              label: l10n.t('账号与组网', 'Account & Mesh'),
              icon: NdIconData.network,
              variant: NdButtonVariant.primary,
              onPressed: () => store.selectDestination(
                NdDestination.settings,
                settingsTab: NdSettingsTab.account,
              ),
            )
          else
            NdButton(
              label: l10n.t('本机被控设置', 'Local Host Settings'),
              icon: NdIconData.gear,
              variant: NdButtonVariant.primary,
              onPressed: () => store.selectDestination(
                NdDestination.settings,
                settingsTab: NdSettingsTab.host,
              ),
            ),
        ] else if (caps.isMobile) ...[
          NdBadge(
            label: l10n.t('移动节点 · 只读', 'Mobile Peer · Read-only'),
            icon: NdIconData.phone,
            tone: NdBadgeTone.cloud,
          ),
        ] else ...[
          if (caps.supportsPty)
            NdButton(
              label: l10n.openTerminal,
              icon: NdIconData.terminal,
              variant: NdButtonVariant.secondary,
              onPressed: () => onOpenPtyTerminal(host),
            )
          else if (caps.supportsSsh && !isMobileClient)
            NdAsyncButton(
              label: l10n.openTerminal,
              icon: NdIconData.terminal,
              variant: NdButtonVariant.secondary,
              onPressed: () async {
                try {
                  await store.openTerminal(host.id);
                } catch (e) {
                  toasts.err(e.toString());
                }
              },
            ),
          if (caps.supportsRemoteDesktop) ...[
            NdButton(
              label: connecting ? l10n.connecting : l10n.remoteDesktop,
              icon: NdIconData.playDisplay,
              variant: NdButtonVariant.primary,
              loading: connecting,
              onPressed: connecting ? null : () => _startStream(context),
            ),
            if (connecting)
              NdAsyncButton(
                label: l10n.cancel,
                icon: NdIconData.close,
                variant: NdButtonVariant.danger,
                onPressed: () async {
                  try {
                    await store.stopStream();
                    toasts.info(l10n.t('已取消连接', 'Connection cancelled'));
                  } catch (e) {
                    toasts.err(e.toString());
                  }
                },
              ),
            _SideDisplaySplitButton(
              label: l10n.secondaryDisplay,
              defaultPlacement: host.extendPlacement,
              l10n: l10n,
              enabled: !connecting,
              onSelectPlacement: (placement) async {
                if (placement != host.extendPlacement) {
                  try {
                    await store.updateHostPrefs(
                      host.id,
                      extendPlacement: placement,
                    );
                  } catch (_) {}
                }
                if (!context.mounted) return;
                await _startStream(
                  context,
                  secondaryDisplay: true,
                  placement: placement,
                );
              },
            ),
          ],
          if (caps.supportsFileTransfer)
            NdButton(
              label: l10n.fileTransfer,
              icon: NdIconData.transfer,
              variant: NdButtonVariant.secondary,
              onPressed: () => onOpenFileTransfer(host),
            ),
          if (showWake)
            NdAsyncButton(
              label: l10n.wake,
              icon: NdIconData.bolt,
              variant: NdButtonVariant.secondary,
              onPressed: () async {
                try {
                  final msg = await store.wakeHost(host.id);
                  toasts.ok(
                    msg.isNotEmpty
                        ? msg
                        : l10n.t('已发送唤醒指令', 'Wake packet sent'),
                  );
                } catch (e) {
                  toasts.err(e.toString());
                }
              },
            ),
        ],

        // Trailing utility icon buttons: Refresh + overflow (...) menu
        Container(
          height: 20,
          width: 1,
          margin: const EdgeInsets.symmetric(horizontal: 2),
          color: p.divider,
        ),
        NdButton(
          icon: NdIconData.refresh,
          variant: NdButtonVariant.iconOnly,
          loading: store.isBusy('probe:${host.id}'),
          tooltip: l10n.refresh,
          onPressed: () async {
            try {
              await store.probeHost(host.id);
            } catch (e) {
              toasts.err(e.toString());
            }
          },
        ),
        _HostOverflowMenuButton(
          host: host,
          canEdit: !caps.isSelf && !caps.isMobile,
          canLockRemote: isOnline && !caps.isSelf && !caps.isMobile,
          canRemoteUpdate: isOnline && !caps.isSelf && !caps.isMobile,
          canDelete: !caps.isSelf,
          l10n: l10n,
          onTogglePin: () async {
            try {
              await store.togglePin(host.id);
            } catch (e) {
              toasts.err(e.toString());
            }
          },
          onEdit: () => onEditHost(host),
          onRemoteUpdate: () => showRemoteHostUpdateDialog(
            context,
            store: store,
            toasts: toasts,
            host: host,
          ),
          onLockRemoteScreen: () async {
            try {
              final msg = await store.lockRemoteScreen(host.id);
              toasts.ok(
                msg.isNotEmpty ? msg : l10n.lockRemoteScreenTriggered,
              );
            } catch (e) {
              toasts.err(e is EngineApiException ? e.message : e.toString());
            }
          },
          onDelete: () async {
            final confirmed = await showDialog<bool>(
              context: context,
              builder: (ctx) => NdDialog(
                icon: NdIconData.trash,
                title: l10n.t('删除设备', 'Delete Device'),
                subtitle: host.alias,
                maxWidth: 400,
                body: Text(
                  l10n.t(
                    '确定要移除「${host.alias}」吗？',
                    'Remove "${host.alias}" from your device list?',
                  ),
                  style: NdTextStyles.ui(fontSize: 13, color: ctx.nd.textSecondary),
                ),
                actions: [
                  NdButton(
                    label: l10n.cancel,
                    variant: NdButtonVariant.secondary,
                    onPressed: () => Navigator.of(ctx).pop(false),
                  ),
                  NdButton(
                    label: l10n.delete,
                    variant: NdButtonVariant.danger,
                    onPressed: () => Navigator.of(ctx).pop(true),
                  ),
                ],
              ),
            );
            if (confirmed != true) return;
            try {
              await store.deleteHost(host.id);
              toasts.ok(l10n.t('已删除设备「${host.alias}」', 'Deleted "${host.alias}"'));
            } catch (e) {
              toasts.err(e is EngineApiException ? e.message : e.toString());
            }
          },
        ),
      ],
    );
  }
}

class _HostOverflowMenuButton extends StatefulWidget {
  const _HostOverflowMenuButton({
    required this.host,
    required this.canEdit,
    required this.canLockRemote,
    required this.canRemoteUpdate,
    required this.canDelete,
    required this.l10n,
    required this.onTogglePin,
    required this.onEdit,
    required this.onRemoteUpdate,
    required this.onLockRemoteScreen,
    required this.onDelete,
  });

  final HostConfig host;
  final bool canEdit;
  final bool canLockRemote;
  final bool canRemoteUpdate;
  final bool canDelete;
  final NdL10n l10n;
  final Future<void> Function() onTogglePin;
  final VoidCallback onEdit;
  final VoidCallback onRemoteUpdate;
  final Future<void> Function() onLockRemoteScreen;
  final Future<void> Function() onDelete;

  @override
  State<_HostOverflowMenuButton> createState() =>
      _HostOverflowMenuButtonState();
}

class _HostOverflowMenuButtonState extends State<_HostOverflowMenuButton> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    final l10n = widget.l10n;

    PopupMenuItem<String> entry(String value, NdIconData icon, String label) {
      return PopupMenuItem<String>(
        value: value,
        height: 32,
        padding: const EdgeInsets.symmetric(horizontal: 10),
        child: Row(
          children: [
            NdIcon(icon, size: 13.5, color: p.textSecondary),
            const SizedBox(width: 8),
            Text(
              label,
              style: NdTextStyles.ui(
                fontSize: 12.5,
                fontWeight: FontWeight.w500,
                color: p.textPrimary,
              ),
            ),
          ],
        ),
      );
    }

    return PopupMenuButton<String>(
      tooltip: l10n.moreActions,
      padding: EdgeInsets.zero,
      color: p.modalBg,
      surfaceTintColor: Colors.transparent,
      elevation: 10,
      offset: const Offset(0, 32),
      shape: RoundedRectangleBorder(
        borderRadius: NdRadii.cardBorder,
        side: BorderSide(color: p.border, width: 1),
      ),
      onSelected: (action) {
        switch (action) {
          case 'pin':
            widget.onTogglePin();
          case 'edit':
            widget.onEdit();
          case 'remote_update':
            widget.onRemoteUpdate();
          case 'lock_remote':
            widget.onLockRemoteScreen();
          case 'delete':
            widget.onDelete();
        }
      },
      itemBuilder: (_) => <PopupMenuEntry<String>>[
        entry(
          'pin',
          widget.host.pinned ? NdIconData.pinFilled : NdIconData.pin,
          widget.host.pinned ? l10n.unpin : l10n.pin,
        ),
        if (widget.canEdit)
          entry('edit', NdIconData.edit, l10n.edit),
        if (widget.canRemoteUpdate) ...[
          const PopupMenuDivider(height: 6),
          entry('remote_update', NdIconData.downloadCircle, l10n.remoteUpdateHost),
        ],
        if (widget.canLockRemote) ...[
          const PopupMenuDivider(height: 6),
          entry('lock_remote', NdIconData.lock, l10n.lockRemoteScreen),
        ],
        if (widget.canDelete) ...[
          const PopupMenuDivider(height: 6),
          entry('delete', NdIconData.trash, l10n.delete),
        ],
      ],
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) => setState(() => _hovered = true),
        onExit: (_) => setState(() => _hovered = false),
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 100),
          width: 28,
          height: 28,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: _hovered ? p.cardHover : p.cardBg,
            borderRadius: NdRadii.buttonBorder,
            border: Border.all(color: p.border, width: 1),
          ),
          child: NdIcon(
            NdIconData.moreHorizontal,
            size: 14,
            color: p.textSecondary,
          ),
        ),
      ),
    );
  }
}

class _SideDisplaySplitButton extends StatefulWidget {
  const _SideDisplaySplitButton({
    required this.label,
    required this.defaultPlacement,
    required this.l10n,
    required this.enabled,
    required this.onSelectPlacement,
  });

  final String label;
  final String defaultPlacement;
  final NdL10n l10n;
  final bool enabled;
  final Future<void> Function(String placement) onSelectPlacement;

  @override
  State<_SideDisplaySplitButton> createState() =>
      _SideDisplaySplitButtonState();
}

class _SideDisplaySplitButtonState extends State<_SideDisplaySplitButton> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    final l10n = widget.l10n;
    final normPlacement = widget.defaultPlacement.trim().toLowerCase();

    PopupMenuItem<String> placementItem(String value, String label) {
      final isCurrent = normPlacement == value;
      return PopupMenuItem<String>(
        value: value,
        height: 32,
        padding: const EdgeInsets.symmetric(horizontal: 10),
        child: Row(
          children: [
            SizedBox(
              width: 16,
              child: isCurrent
                  ? NdIcon(NdIconData.check, size: 13, color: p.accent)
                  : null,
            ),
            const SizedBox(width: 6),
            Text(
              label,
              style: NdTextStyles.ui(
                fontSize: 12.5,
                fontWeight: isCurrent ? FontWeight.w600 : FontWeight.w500,
                color: isCurrent ? p.accent : p.textPrimary,
              ),
            ),
          ],
        ),
      );
    }

    return Opacity(
      opacity: widget.enabled ? 1.0 : 0.45,
      child: PopupMenuButton<String>(
        enabled: widget.enabled,
        tooltip: l10n.t('选择无线副屏放置方向', 'Choose side display placement'),
        padding: EdgeInsets.zero,
        color: p.modalBg,
        surfaceTintColor: Colors.transparent,
        elevation: 10,
        offset: const Offset(0, 32),
        shape: RoundedRectangleBorder(
          borderRadius: NdRadii.cardBorder,
          side: BorderSide(color: p.border, width: 1),
        ),
        onSelected: (v) => widget.onSelectPlacement(v),
        itemBuilder: (_) => <PopupMenuEntry<String>>[
          placementItem('left', l10n.t('左侧副屏', 'Left of Primary')),
          placementItem('right', l10n.t('右侧副屏', 'Right of Primary')),
          placementItem('top', l10n.t('上方副屏', 'Above Primary')),
          placementItem('bottom', l10n.t('下方副屏', 'Below Primary')),
        ],
        child: MouseRegion(
          cursor:
              widget.enabled ? SystemMouseCursors.click : SystemMouseCursors.basic,
          onEnter: (_) => setState(() => _hovered = true),
          onExit: (_) => setState(() => _hovered = false),
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 100),
            height: 28,
            padding: const EdgeInsets.symmetric(horizontal: 10),
            decoration: BoxDecoration(
              color: _hovered && widget.enabled ? p.cardHover : p.cardBg,
              borderRadius: NdRadii.buttonBorder,
              border: Border.all(color: p.border, width: 1),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                NdIcon(NdIconData.display2, size: 14, color: p.textPrimary),
                const SizedBox(width: 6),
                Text(
                  widget.label,
                  style: NdTextStyles.ui(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w500,
                    color: p.textPrimary,
                    height: 1.1,
                  ),
                ),
                const SizedBox(width: 4),
                NdIcon(
                  NdIconData.chevronRight,
                  size: 11,
                  color: p.textTertiary,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
