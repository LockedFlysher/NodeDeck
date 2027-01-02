import 'dart:io' show Platform;

import 'package:flutter/foundation.dart' show kIsWeb;
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:nodedeck_client/nodedeck_client.dart';
import 'package:nodedeck_ui/nodedeck_ui.dart';

import '../modals/remote_host_update_dialog.dart';

/// Left navigation rail displaying brand header, mesh status, search & filter
/// controls, sorted host list with right-click context menu, pinned quick bars,
/// and status/appearance footer.
class SidebarView extends StatelessWidget {
  const SidebarView({
    super.key,
    required this.store,
    required this.toasts,
    required this.onAddHost,
    required this.onEditHost,
    required this.onOpenFileTransfer,
    required this.onOpenPtyTerminal,
    required this.onOpenLanPairing,
    required this.onPairPin,
    required this.onOpenEncoderSettings,
    this.onOpenUpdater,
    this.onStartStream,
  });

  final NdAppStore store;
  final NdToastController toasts;
  final VoidCallback onAddHost;
  final void Function(HostConfig host) onEditHost;
  final void Function(HostConfig host) onOpenFileTransfer;
  final void Function(HostConfig host) onOpenPtyTerminal;
  final VoidCallback onOpenLanPairing;
  final void Function(HostConfig host) onPairPin;
  final void Function(HostConfig host) onOpenEncoderSettings;
  final VoidCallback? onOpenUpdater;
  final Future<void> Function(
    HostConfig host, {
    bool secondaryDisplay,
    String? placement,
  })? onStartStream;

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    final isMac = !kIsWeb && Platform.isMacOS;

    return ListenableBuilder(
      listenable: store,
      builder: (context, _) {
        final state = store.engineState;
        final l10n = store.l10n;
        final hosts = store.sortedFilteredHosts;
        final update = store.updateInfo;

        return ColoredBox(
          color: p.sidebarBg,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              // Brand header with macOS traffic-light safe top spacing
              Padding(
                padding: EdgeInsets.fromLTRB(12, isMac ? 34 : 12, 10, 8),
                child: _BrandHeader(
                  onlineCount: store.onlineHostCount,
                  totalCount: state.hosts.length,
                  loggedIn: state.account.loggedIn,
                  hasLanPeers: store.lanPeers.isNotEmpty,
                  hasIncomingLanPair: store.pendingLanPairRequests.isNotEmpty,
                  l10n: l10n,
                  onOpenLanPairing: onOpenLanPairing,
                  onOpenAccount: () => store.selectDestination(
                    NdDestination.settings,
                    settingsTab: NdSettingsTab.account,
                  ),
                  onAddHost: onAddHost,
                ),
              ),

              // Compact Mesh Status Strip
              Padding(
                padding: const EdgeInsets.fromLTRB(10, 0, 10, 8),
                child: _MeshStatusStrip(
                  account: state.account,
                  l10n: l10n,
                  onTap: () => store.selectDestination(
                    NdDestination.settings,
                    settingsTab: NdSettingsTab.account,
                  ),
                ),
              ),

              // Search Input (30px height)
              Padding(
                padding: const EdgeInsets.fromLTRB(10, 0, 10, 8),
                child: _SidebarSearchField(
                  query: store.searchQuery,
                  placeholder: l10n.searchPlaceholder,
                  onChanged: store.setSearchQuery,
                ),
              ),

              // 4-Pill Segmented Filter Bar
              Padding(
                padding: const EdgeInsets.fromLTRB(10, 0, 10, 7),
                child: NdSegmentedBar<NdHostFilter>(
                  expand: true,
                  compact: true,
                  selected: store.hostFilter,
                  onChanged: store.setHostFilter,
                  items: <NdSegmentItem<NdHostFilter>>[
                    NdSegmentItem<NdHostFilter>(
                      value: NdHostFilter.all,
                      label: l10n.filterAll,
                    ),
                    NdSegmentItem<NdHostFilter>(
                      value: NdHostFilter.online,
                      label: l10n.filterOnline,
                    ),
                    NdSegmentItem<NdHostFilter>(
                      value: NdHostFilter.paired,
                      label: l10n.filterPaired,
                    ),
                    NdSegmentItem<NdHostFilter>(
                      value: NdHostFilter.gpu,
                      label: l10n.filterGpu,
                    ),
                  ],
                ),
              ),

              // Source Legend Row
              Padding(
                padding: const EdgeInsets.fromLTRB(12, 0, 10, 6),
                child: Row(
                  children: [
                    NdIcon(NdIconData.cloud, size: 12, color: p.cloud),
                    const SizedBox(width: 4),
                    Text(
                      l10n.cloudBadge,
                      style: NdTextStyles.ui(
                        fontSize: 11,
                        fontWeight: FontWeight.w500,
                        color: p.textSecondary,
                      ),
                    ),
                    if (!store.isMobileClient) ...[
                      Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 6),
                        child: Text(
                          '·',
                          style: NdTextStyles.ui(
                            fontSize: 11,
                            color: p.textTertiary,
                          ),
                        ),
                      ),
                      NdIcon(NdIconData.terminal, size: 12, color: p.ssh),
                      const SizedBox(width: 4),
                      Expanded(
                        child: Text(
                          l10n.t('本地 SSH', 'Local SSH'),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: NdTextStyles.ui(
                            fontSize: 11,
                            fontWeight: FontWeight.w500,
                            color: p.textSecondary,
                          ),
                        ),
                      ),
                    ] else
                      const Spacer(),
                    NdButton(
                      icon: NdIconData.refresh,
                      variant: NdButtonVariant.iconOnly,
                      size: NdButtonSize.small,
                      loading: store.isBusy('probeAll'),
                      tooltip: l10n.refresh,
                      onPressed: () async {
                        try {
                          await store.probeAll();
                        } catch (e) {
                          toasts.err(e.toString());
                        }
                      },
                    ),
                  ],
                ),
              ),

              Divider(height: 1, thickness: 1, color: p.divider),

              // Host List
              Expanded(
                child: hosts.isEmpty
                    ? _EmptyHostList(
                        hasFilter: store.searchQuery.isNotEmpty ||
                            store.hostFilter != NdHostFilter.all,
                        l10n: l10n,
                        onResetFilter: () {
                          store.setSearchQuery('');
                          store.setHostFilter(NdHostFilter.all);
                        },
                        onAddHost: onAddHost,
                      )
                    : ListView.builder(
                        padding: const EdgeInsets.fromLTRB(8, 6, 8, 8),
                        itemCount: hosts.length,
                        itemBuilder: (context, index) {
                          final host = hosts[index];
                          final probe = store.probeFor(host.id);
                          final caps = store.capabilitiesFor(host);
                          final isSelected =
                              store.activeDestination == NdDestination.hosts &&
                                  store.selectedHostId == host.id;
                          return Padding(
                            padding: const EdgeInsets.only(bottom: 4),
                            child: _SidebarHostTile(
                              key: ValueKey<String>(host.id),
                              host: host,
                              probe: probe,
                              caps: caps,
                              expectedHostVersion: store.expectedHostVersion,
                              isSelected: isSelected,
                              l10n: l10n,
                              onTap: () {
                                store.selectHost(host.id);
                                if (store.shouldPromptRemoteUpdateFor(host)) {
                                  WidgetsBinding.instance.addPostFrameCallback((_) {
                                    if (context.mounted) {
                                      showRemoteHostUpdateConfirmDialog(
                                        context,
                                        store: store,
                                        toasts: toasts,
                                        host: host,
                                      );
                                    }
                                  });
                                }
                              },
                              onSecondaryTapDown: (details) =>
                                  _showHostContextMenu(
                                context,
                                details.globalPosition,
                                host,
                                probe,
                                caps,
                              ),
                            ),
                          );
                        },
                      ),
              ),

              Divider(height: 1, thickness: 1, color: p.divider),

              // Pinned Bottom Quick Bars
              Padding(
                padding: const EdgeInsets.fromLTRB(8, 6, 8, 6),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (update != null && update.hasUpdate) ...[
                      _UpdateReadyBar(
                        update: update,
                        l10n: l10n,
                        onTap: () {
                          if (onOpenUpdater != null) {
                            onOpenUpdater!();
                          } else {
                            store.selectDestination(
                              NdDestination.settings,
                              settingsTab: NdSettingsTab.general,
                            );
                          }
                        },
                      ),
                      const SizedBox(height: 4),
                    ],
                    _QuickNavBarItem(
                      icon: NdIconData.gamepad,
                      label: l10n.coopRooms,
                      active: store.activeDestination == NdDestination.rooms,
                      trailingBadge: store.roomsPayload.activeGameRoom?.name,
                      trailingBadgeTone: NdBadgeTone.online,
                      onTap: () => store.selectDestination(NdDestination.rooms),
                    ),
                    const SizedBox(height: 3),
                    _QuickNavBarItem(
                      icon: NdIconData.assist,
                      label: l10n.remoteAssist,
                      active: store.activeDestination == NdDestination.assist,
                      trailingBadge: _activeCollabPartnerLabel(store),
                      trailingBadgeTone: NdBadgeTone.cloud,
                      onTap: () =>
                          store.selectDestination(NdDestination.assist),
                    ),
                    if (!(!kIsWeb && (Platform.isIOS || Platform.isAndroid))) ...[
                      const SizedBox(height: 3),
                      _QuickNavBarItem(
                        icon: NdIconData.server,
                        label: l10n.settingsTabHost,
                        active:
                            store.activeDestination == NdDestination.settings &&
                                store.activeSettingsTab == NdSettingsTab.host,
                        statusDot: state.localHost.running
                            ? NdStatusKind.online
                            : NdStatusKind.warning,
                        statusLabel: state.localHost.running
                            ? l10n.running
                            : l10n.stopped,
                        onTap: () => store.selectDestination(
                          NdDestination.settings,
                          settingsTab: NdSettingsTab.host,
                        ),
                      ),
                    ],
                  ],
                ),
              ),

              Divider(height: 1, thickness: 1, color: p.divider),

              // Footer (38px)
              _SidebarFooter(
                store: store,
                toasts: toasts,
                l10n: l10n,
              ),
            ],
          ),
        );
      },
    );
  }

  String? _activeCollabPartnerLabel(NdAppStore store) {
    final collab = store.roomsPayload.activeCollabRoom;
    if (collab == null) return null;
    if (collab.collabPeer != null &&
        collab.collabPeer!.deviceName.isNotEmpty) {
      return collab.collabPeer!.deviceName;
    }
    if (collab.host != null && collab.host!.effectiveName.isNotEmpty) {
      return collab.host!.effectiveName;
    }
    return collab.name.isNotEmpty ? collab.name : null;
  }

  Future<void> _showHostContextMenu(
    BuildContext context,
    Offset globalPosition,
    HostConfig host,
    HostProbe? probe,
    HostCapabilities caps,
  ) async {
    final p = context.nd;
    final l10n = store.l10n;
    final isOnline = caps.isSelf || (probe?.online ?? false);

    final items = <PopupMenuEntry<String>>[];

    PopupMenuItem<String> entry(
      String value,
      NdIconData icon,
      String label, {
      Color? color,
    }) {
      final fg = color ?? p.textPrimary;
      return PopupMenuItem<String>(
        value: value,
        height: 32,
        padding: const EdgeInsets.symmetric(horizontal: 10),
        child: Row(
          children: [
            NdIcon(icon, size: 14, color: color ?? p.textSecondary),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: NdTextStyles.ui(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w500,
                  color: fg,
                ),
              ),
            ),
          ],
        ),
      );
    }

    if (caps.supportsRemoteDesktop) {
      items.add(entry('stream', NdIconData.playDisplay, l10n.remoteDesktop));
      items.add(entry('side', NdIconData.display2, l10n.secondaryDisplay));
    }
    if (caps.supportsPty || caps.supportsSsh) {
      items.add(entry('terminal', NdIconData.terminal, l10n.openTerminal));
    }
    if (caps.supportsFileTransfer) {
      items.add(entry('files', NdIconData.transfer, l10n.fileTransfer));
    }
    if (caps.supportsRemoteDesktop) {
      items.add(entry(
        'pair',
        NdIconData.key,
        l10n.t('配对码配对…', 'Pair with Code…'),
      ));
    }
    if (caps.supportsSsh && caps.supportsRemoteDesktop) {
      items.add(entry(
        'encoder',
        NdIconData.sliders,
        l10n.t('主机编码器配置…', 'Host Config…'),
      ));
    }
    if (!caps.isSelf && !caps.isMobile && !isOnline) {
      items.add(entry(
        'wake',
        NdIconData.bolt,
        l10n.t('唤醒主机', 'Wake Host'),
      ));
    }

    if (items.isNotEmpty) {
      items.add(const PopupMenuDivider(height: 6));
    }

    items.add(entry(
      'pin',
      host.pinned ? NdIconData.pin : NdIconData.pinFilled,
      host.pinned ? l10n.unpin : l10n.pin,
    ));
    items.add(entry(
      'copy',
      NdIconData.copy,
      l10n.t('复制地址', 'Copy Address'),
    ));
    items.add(entry(
      'edit',
      NdIconData.edit,
      l10n.t('编辑设备…', 'Edit Device…'),
    ));

    if (!caps.isSelf) {
      items.add(const PopupMenuDivider(height: 6));
      items.add(entry(
        'delete',
        NdIconData.trash,
        l10n.t('删除设备…', 'Delete Device…'),
        color: p.critical,
      ));
    }

    final overlay =
        Overlay.of(context).context.findRenderObject() as RenderBox?;
    if (overlay == null) return;

    final selected = await showMenu<String>(
      context: context,
      color: p.modalBg,
      surfaceTintColor: Colors.transparent,
      elevation: 12,
      shape: RoundedRectangleBorder(
        borderRadius: NdRadii.cardBorder,
        side: BorderSide(color: p.border, width: 1),
      ),
      position: RelativeRect.fromRect(
        Rect.fromLTWH(globalPosition.dx, globalPosition.dy, 1, 1),
        Offset.zero & overlay.size,
      ),
      items: items,
    );

    if (selected == null || !context.mounted) return;

    switch (selected) {
      case 'stream':
        await _launchStream(host);
      case 'side':
        await _launchStream(host, secondaryDisplay: true);
      case 'terminal':
        if (caps.supportsPty) {
          onOpenPtyTerminal(host);
        } else {
          try {
            await store.openTerminal(host.id);
          } catch (e) {
            toasts.err(e.toString());
          }
        }
      case 'files':
        onOpenFileTransfer(host);
      case 'pair':
        onPairPin(host);
      case 'encoder':
        onOpenEncoderSettings(host);
      case 'wake':
        try {
          final msg = await store.wakeHost(host.id);
          toasts.ok(msg.isNotEmpty
              ? msg
              : l10n.t('已发送唤醒指令', 'Wake packet sent'));
        } catch (e) {
          toasts.err(e.toString());
        }
      case 'pin':
        try {
          await store.togglePin(host.id);
        } catch (e) {
          toasts.err(e.toString());
        }
      case 'copy':
        final addr = (probe != null && probe.activeAddress.isNotEmpty)
            ? probe.activeAddress
            : host.primaryAddress;
        await Clipboard.setData(ClipboardData(text: addr));
        toasts.ok('${l10n.copied}: $addr');
      case 'edit':
        onEditHost(host);
      case 'delete':
        if (context.mounted) {
          await _confirmDeleteHost(context, host);
        }
    }
  }

  Future<void> _launchStream(
    HostConfig host, {
    bool secondaryDisplay = false,
  }) async {
    final startStream = onStartStream;
    if (startStream != null) {
      await startStream(
        host,
        secondaryDisplay: secondaryDisplay,
        placement: secondaryDisplay ? host.extendPlacement : null,
      );
      return;
    }
    try {
      final res = secondaryDisplay
          ? await store.startSecondaryDisplay(
              host.id,
              placement: host.extendPlacement,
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

  Future<void> _confirmDeleteHost(
    BuildContext context,
    HostConfig host,
  ) async {
    final p = context.nd;
    final l10n = store.l10n;
    final isCloud = host.isCloud;

    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => NdDialog(
        title: l10n.t('删除设备「${host.alias}」', 'Delete "${host.alias}"'),
        icon: NdIconData.trash,
        maxWidth: 420,
        body: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              isCloud
                  ? l10n.t(
                      '该设备来自云端账号组网。删除后将从你的账号中吊销此设备，并解除其组网绑定；如该设备重新登录，会重新注册。',
                      'This device is synced via your Cloud Mesh account. Deleting it will revoke the device from your account and remove its mesh binding until it signs in again.',
                    )
                  : l10n.t(
                      '该设备来自本地配置。删除后将从 NodeDeck 列表及 ~/.ssh/config 中移除对应的主机条目。',
                      'This is a local SSH host. Deleting it will remove the entry from NodeDeck and your ~/.ssh/config file.',
                    ),
              style: NdTextStyles.ui(
                fontSize: 13,
                color: p.textSecondary,
                height: 1.45,
              ),
            ),
            const SizedBox(height: 10),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
              decoration: BoxDecoration(
                color: p.segmentedBg,
                borderRadius: NdRadii.controlBorder,
                border: Border.all(color: p.border, width: 1),
              ),
              child: Row(
                children: [
                  NdBadge(
                    label: isCloud ? l10n.cloudBadge : l10n.sshBadge,
                    tone: isCloud ? NdBadgeTone.cloud : NdBadgeTone.ssh,
                    icon: isCloud ? NdIconData.cloud : NdIconData.terminal,
                    compact: true,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      host.primaryAddress.isNotEmpty
                          ? host.primaryAddress
                          : host.alias,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: NdTextStyles.mono(
                        fontSize: 11.5,
                        color: p.textPrimary,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
        actions: [
          NdButton(
            label: l10n.cancel,
            variant: NdButtonVariant.secondary,
            onPressed: () => Navigator.of(dialogContext).pop(false),
          ),
          NdButton(
            label: isCloud
                ? l10n.t('吊销并删除', 'Revoke & Delete')
                : l10n.t('确认删除', 'Delete Device'),
            icon: NdIconData.trash,
            variant: NdButtonVariant.danger,
            onPressed: () => Navigator.of(dialogContext).pop(true),
          ),
        ],
      ),
    );

    if (confirmed != true) return;
    try {
      final cloudDeleted = await store.deleteHost(host.id);
      toasts.ok(
        cloudDeleted
            ? l10n.t('已从云端吊销并删除设备', 'Device revoked and deleted from cloud')
            : l10n.t('已删除设备', 'Device deleted'),
      );
    } catch (e) {
      toasts.err(e.toString());
    }
  }
}

class _BrandHeader extends StatelessWidget {
  const _BrandHeader({
    required this.onlineCount,
    required this.totalCount,
    required this.loggedIn,
    required this.hasLanPeers,
    required this.hasIncomingLanPair,
    required this.l10n,
    required this.onOpenLanPairing,
    required this.onOpenAccount,
    required this.onAddHost,
  });

  final int onlineCount;
  final int totalCount;
  final bool loggedIn;
  final bool hasLanPeers;
  final bool hasIncomingLanPair;
  final NdL10n l10n;
  final VoidCallback onOpenLanPairing;
  final VoidCallback onOpenAccount;
  final VoidCallback onAddHost;

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    final showLanDot = hasLanPeers || hasIncomingLanPair;

    return Row(
      children: [
        Container(
          width: 34,
          height: 34,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: p.accent,
            borderRadius: BorderRadius.circular(9),
            boxShadow: <BoxShadow>[
              BoxShadow(
                color: p.accent.withValues(alpha: p.isDark ? 0.35 : 0.25),
                blurRadius: 8,
                offset: const Offset(0, 2),
              ),
            ],
          ),
          child: const NdIcon(
            NdIconData.terminal,
            size: 17,
            color: Colors.white,
            strokeWidth: 2.0,
          ),
        ),
        const SizedBox(width: 9),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                l10n.appName,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: NdTextStyles.ui(
                  fontSize: 14.5,
                  fontWeight: FontWeight.w700,
                  color: p.textPrimary,
                  letterSpacing: -0.25,
                  height: 1.15,
                ),
              ),
              const SizedBox(height: 1),
              Text(
                l10n.onlineCount(onlineCount, totalCount),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: NdTextStyles.ui(
                  fontSize: 11,
                  fontWeight: FontWeight.w500,
                  color: p.textSecondary,
                  tabularFigures: true,
                  height: 1.15,
                ),
              ),
            ],
          ),
        ),
        Stack(
          clipBehavior: Clip.none,
          children: [
            NdButton(
              icon: NdIconData.wave,
              variant: NdButtonVariant.iconOnly,
              size: NdButtonSize.regular,
              tooltip: l10n.lanPairing,
              onPressed: onOpenLanPairing,
            ),
            if (showLanDot)
              Positioned(
                top: 3,
                right: 3,
                child: IgnorePointer(
                  child: Container(
                    width: 6.5,
                    height: 6.5,
                    decoration: BoxDecoration(
                      color: hasIncomingLanPair ? p.warning : p.online,
                      shape: BoxShape.circle,
                      border: Border.all(color: p.sidebarBg, width: 1),
                    ),
                  ),
                ),
              ),
          ],
        ),
        const SizedBox(width: 2),
        NdButton(
          icon: loggedIn ? NdIconData.userCheck : NdIconData.user,
          variant: NdButtonVariant.iconOnly,
          size: NdButtonSize.regular,
          tooltip: l10n.settingsTabAccount,
          onPressed: onOpenAccount,
        ),
        const SizedBox(width: 2),
        NdButton(
          icon: NdIconData.plus,
          variant: NdButtonVariant.iconOnly,
          size: NdButtonSize.regular,
          tooltip: l10n.addHost,
          onPressed: onAddHost,
        ),
      ],
    );
  }
}

class _MeshStatusStrip extends StatefulWidget {
  const _MeshStatusStrip({
    required this.account,
    required this.l10n,
    required this.onTap,
  });

  final AccountState account;
  final NdL10n l10n;
  final VoidCallback onTap;

  @override
  State<_MeshStatusStrip> createState() => _MeshStatusStripState();
}

class _MeshStatusStripState extends State<_MeshStatusStrip> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    final acc = widget.account;
    final l10n = widget.l10n;

    final NdStatusKind dotKind = !acc.loggedIn
        ? NdStatusKind.checking
        : (acc.daemonRunning ? NdStatusKind.online : NdStatusKind.warning);

    final title = acc.loggedIn && acc.effectiveName.isNotEmpty
        ? acc.effectiveName
        : l10n.notSignedIn;

    final routingLabel = acc.routingMode == 'quality'
        ? l10n.qualityFirst
        : l10n.latencyFirst;

    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: widget.onTap,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 110),
          padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 7),
          decoration: BoxDecoration(
            color: _hovered ? p.cardHover : p.cardBg,
            borderRadius: NdRadii.controlBorder,
            border: Border.all(
              color: acc.loggedIn && acc.daemonRunning
                  ? p.accent.withValues(alpha: p.isDark ? 0.35 : 0.25)
                  : p.border,
              width: 1,
            ),
          ),
          child: Row(
            children: [
              NdStatusDot(
                status: dotKind,
                size: 7,
                glow: dotKind == NdStatusKind.online,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: NdTextStyles.ui(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        color: p.textPrimary,
                        height: 1.15,
                      ),
                    ),
                    if (acc.loggedIn && acc.virtualIp.isNotEmpty) ...[
                      const SizedBox(height: 2),
                      Text(
                        acc.virtualIp,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: NdTextStyles.mono(
                          fontSize: 10.5,
                          color: p.textSecondary,
                          height: 1.1,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              const SizedBox(width: 6),
              if (acc.loggedIn)
                NdBadge(
                  label: routingLabel,
                  tone: acc.daemonRunning
                      ? NdBadgeTone.accent
                      : NdBadgeTone.neutral,
                  compact: true,
                )
              else
                NdIcon(
                  NdIconData.chevronRight,
                  size: 13,
                  color: p.textTertiary,
                ),
            ],
          ),
        ),
      ),
    );
  }
}

class _SidebarSearchField extends StatefulWidget {
  const _SidebarSearchField({
    required this.query,
    required this.placeholder,
    required this.onChanged,
  });

  final String query;
  final String placeholder;
  final ValueChanged<String> onChanged;

  @override
  State<_SidebarSearchField> createState() => _SidebarSearchFieldState();
}

class _SidebarSearchFieldState extends State<_SidebarSearchField> {
  late final TextEditingController _controller;

  @override
  void initState() {
    super.initState();
    _controller = TextEditingController(text: widget.query);
  }

  @override
  void didUpdateWidget(covariant _SidebarSearchField oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.query != _controller.text) {
      _controller.value = TextEditingValue(
        text: widget.query,
        selection: TextSelection.collapsed(offset: widget.query.length),
      );
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    return SizedBox(
      height: 30,
      child: TextField(
        controller: _controller,
        onChanged: widget.onChanged,
        style: NdTextStyles.ui(fontSize: 12.5, color: p.textPrimary),
        decoration: InputDecoration(
          hintText: widget.placeholder,
          hintStyle: NdTextStyles.ui(fontSize: 12, color: p.textTertiary),
          contentPadding: const EdgeInsets.symmetric(horizontal: 8, vertical: 0),
          prefixIconConstraints:
              const BoxConstraints(minWidth: 28, minHeight: 28),
          prefixIcon: Padding(
            padding: const EdgeInsets.only(left: 8, right: 4),
            child: NdIcon(NdIconData.search, size: 13, color: p.textTertiary),
          ),
          suffixIconConstraints:
              const BoxConstraints(minWidth: 26, minHeight: 26),
          suffixIcon: widget.query.isNotEmpty
              ? MouseRegion(
                  cursor: SystemMouseCursors.click,
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: () {
                      _controller.clear();
                      widget.onChanged('');
                    },
                    child: Padding(
                      padding: const EdgeInsets.all(6),
                      child: NdIcon(
                        NdIconData.close,
                        size: 12,
                        color: p.textTertiary,
                      ),
                    ),
                  ),
                )
              : null,
        ),
      ),
    );
  }
}

class _SidebarHostTile extends StatefulWidget {
  const _SidebarHostTile({
    super.key,
    required this.host,
    required this.probe,
    required this.caps,
    required this.expectedHostVersion,
    required this.isSelected,
    required this.l10n,
    required this.onTap,
    required this.onSecondaryTapDown,
  });

  final HostConfig host;
  final HostProbe? probe;
  final HostCapabilities caps;
  final String expectedHostVersion;
  final bool isSelected;
  final NdL10n l10n;
  final VoidCallback onTap;
  final GestureTapDownCallback onSecondaryTapDown;

  @override
  State<_SidebarHostTile> createState() => _SidebarHostTileState();
}

class _SidebarHostTileState extends State<_SidebarHostTile> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    final host = widget.host;
    final probe = widget.probe;
    final caps = widget.caps;
    final l10n = widget.l10n;

    final isOnline = caps.isSelf || (probe?.online ?? false);
    final stripeColor = !isOnline
        ? p.textTertiary
        : (host.isLan ? p.accent : (host.isCloud ? p.cloud : p.ssh));

    final bg = widget.isSelected
        ? p.accent.withValues(alpha: p.isDark ? 0.17 : 0.12)
        : (_hovered
            ? (p.isDark
                ? Colors.white.withValues(alpha: 0.05)
                : Colors.black.withValues(alpha: 0.045))
            : Colors.transparent);

    final border = widget.isSelected
        ? p.accent.withValues(alpha: p.isDark ? 0.45 : 0.36)
        : Colors.transparent;

    final endpoint = _shortEndpoint(host, probe);
    final routeBadge = probe?.routeBadge ?? '';
    final metrics = probe?.metrics;
    final showVersion = isOnline &&
        !caps.isSelf &&
        !caps.isMobile &&
        probe != null &&
        probe.displayAgentVersion.isNotEmpty;
    final isBehind = showVersion && probe.isBehindVersion(widget.expectedHostVersion);

    String? usageLabel;
    if (metrics != null) {
      GpuMetric? telemetryGpu;
      for (final g in metrics.gpus) {
        if (g.utilizationPct > 0 || g.temperatureC != null || g.powerWatts != null) {
          telemetryGpu = g;
          break;
        }
      }
      if (telemetryGpu != null) {
        usageLabel = 'GPU ${telemetryGpu.utilizationPct.round()}%';
      } else {
        usageLabel = 'CPU ${metrics.cpuPct.round()}%';
      }
    }

    String rightTop;
    Color rightTopColor;
    if (caps.isSelf) {
      rightTop = l10n.localLabel;
      rightTopColor = p.accent;
    } else if (!isOnline) {
      rightTop = l10n.offline;
      rightTopColor = p.textTertiary;
    } else if (probe?.latencyMs != null) {
      final ms = probe!.latencyMs!.round();
      rightTop = '${ms}ms';
      rightTopColor = ms >= 120
          ? p.critical
          : (ms >= 60 ? p.warning : p.online);
    } else {
      rightTop = l10n.online;
      rightTopColor = p.online;
    }

    return Opacity(
      opacity: isOnline ? 1.0 : (widget.isSelected ? 0.85 : (p.isDark ? 0.62 : 0.58)),
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) => setState(() => _hovered = true),
        onExit: (_) => setState(() => _hovered = false),
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: widget.onTap,
          onSecondaryTapDown: widget.onSecondaryTapDown,
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 100),
            decoration: BoxDecoration(
              color: bg,
              borderRadius: NdRadii.controlBorder,
              border: Border.all(color: border, width: 1),
            ),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(NdRadii.control - 1),
              child: IntrinsicHeight(
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    // 3px source / online left stripe
                    Container(width: 3, color: stripeColor),
                    Expanded(
                      child: Padding(
                        padding: const EdgeInsets.fromLTRB(8, 7, 8, 7),
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.center,
                          children: [
                            HostAvatar(
                              alias: host.alias,
                              platform: caps.platform,
                              size: 34,
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  // Line 1: pin + alias + This Device / In Use + status dot
                                  Row(
                                    children: [
                                      if (host.pinned) ...[
                                        NdIcon(
                                          NdIconData.pinFilled,
                                          size: 11,
                                          color: p.accent,
                                        ),
                                        const SizedBox(width: 3),
                                      ],
                                      Flexible(
                                        child: Text(
                                          host.alias,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: NdTextStyles.ui(
                                            fontSize: 12.5,
                                            fontWeight: FontWeight.w600,
                                            color: p.textPrimary,
                                            height: 1.15,
                                          ),
                                        ),
                                      ),
                                      if (caps.isSelf) ...[
                                        const SizedBox(width: 4),
                                        Flexible(
                                          child: NdBadge(
                                            label: l10n.thisDevice,
                                            tone: NdBadgeTone.accent,
                                            compact: true,
                                          ),
                                        ),
                                      ],
                                      if (probe?.sunshineBusy ?? false) ...[
                                        const SizedBox(width: 4),
                                        Flexible(
                                          child: NdBadge(
                                            label: l10n.inUse,
                                            tone: NdBadgeTone.warning,
                                            compact: true,
                                            tooltip: l10n.inUseTooltip,
                                          ),
                                        ),
                                      ],
                                      const SizedBox(width: 5),
                                      NdStatusDot(
                                        status: isOnline
                                            ? NdStatusKind.online
                                            : NdStatusKind.offline,
                                        size: 6.5,
                                      ),
                                    ],
                                  ),
                                  const SizedBox(height: 4),
                                  // Line 2: source capsule + route badge + mono endpoint
                                  Row(
                                    children: [
                                      Flexible(
                                        child: NdBadge(
                                          label: host.isLan
                                              ? l10n.lanBadge
                                              : (host.isCloud
                                                  ? l10n.cloudBadge
                                                  : l10n.sshBadge),
                                          tone: host.isLan
                                              ? NdBadgeTone.accent
                                              : (host.isCloud
                                                  ? NdBadgeTone.cloud
                                                  : NdBadgeTone.ssh),
                                          compact: true,
                                        ),
                                      ),
                                      if (isOnline &&
                                          routeBadge.isNotEmpty) ...[
                                        const SizedBox(width: 4),
                                        Flexible(
                                          child: NdBadge(
                                            label: routeBadge.startsWith('P2P')
                                                ? 'P2P'
                                                : routeBadge,
                                            tone: (probe?.isP2p ?? false)
                                                ? NdBadgeTone.online
                                                : NdBadgeTone.neutral,
                                            compact: true,
                                          ),
                                        ),
                                      ],
                                      if (showVersion) ...[
                                        const SizedBox(width: 4),
                                        Flexible(
                                          child: NdBadge(
                                            label: isBehind
                                                ? '${probe.displayAgentVersion} ↑'
                                                : probe.displayAgentVersion,
                                            tone: isBehind
                                                ? NdBadgeTone.warning
                                                : NdBadgeTone.neutral,
                                            mono: true,
                                            compact: true,
                                            tooltip: isBehind
                                                ? '${l10n.remoteUpdateConfirmTitle} (→ v${widget.expectedHostVersion})'
                                                : null,
                                          ),
                                        ),
                                      ],
                                      if (endpoint.isNotEmpty) ...[
                                        const SizedBox(width: 5),
                                        Expanded(
                                          child: Text(
                                            endpoint,
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: NdTextStyles.mono(
                                              fontSize: 10.5,
                                              color: p.textTertiary,
                                              height: 1.1,
                                            ),
                                          ),
                                        ),
                                      ],
                                    ],
                                  ),
                                ],
                              ),
                            ),
                            const SizedBox(width: 6),
                            // Right column: Local / RTT / Offline + GPU/CPU %
                            Column(
                              crossAxisAlignment: CrossAxisAlignment.end,
                              mainAxisAlignment: MainAxisAlignment.center,
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Text(
                                  rightTop,
                                  style: NdTextStyles.mono(
                                    fontSize: 10.5,
                                    fontWeight: FontWeight.w600,
                                    color: rightTopColor,
                                    height: 1.15,
                                  ),
                                ),
                                if (usageLabel != null && isOnline) ...[
                                  const SizedBox(height: 3),
                                  Text(
                                    usageLabel,
                                    style: NdTextStyles.mono(
                                      fontSize: 10,
                                      fontWeight: FontWeight.w500,
                                      color: p.textSecondary,
                                      height: 1.1,
                                    ),
                                  ),
                                ],
                              ],
                            ),
                          ],
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  String _shortEndpoint(HostConfig host, HostProbe? probe) {
    final active = probe?.activeAddress ?? '';
    final raw = active.isNotEmpty ? active : host.primaryAddress;
    if (raw.length <= 22) return raw;
    return '${raw.substring(0, 19)}…';
  }
}

class _EmptyHostList extends StatelessWidget {
  const _EmptyHostList({
    required this.hasFilter,
    required this.l10n,
    required this.onResetFilter,
    required this.onAddHost,
  });

  final bool hasFilter;
  final NdL10n l10n;
  final VoidCallback onResetFilter;
  final VoidCallback onAddHost;

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(20),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            NdIcon(
              hasFilter ? NdIconData.search : NdIconData.server,
              size: 20,
              color: p.textTertiary,
            ),
            const SizedBox(height: 8),
            Text(
              hasFilter
                  ? l10n.t('没有匹配的设备', 'No matching devices')
                  : l10n.noHostTitle,
              textAlign: TextAlign.center,
              style: NdTextStyles.ui(
                fontSize: 12.5,
                fontWeight: FontWeight.w600,
                color: p.textSecondary,
              ),
            ),
            const SizedBox(height: 10),
            NdButton(
              label: hasFilter
                  ? l10n.t('清除筛选', 'Reset Filters')
                  : l10n.addHost,
              icon: hasFilter ? NdIconData.close : NdIconData.plus,
              size: NdButtonSize.small,
              variant: NdButtonVariant.secondary,
              onPressed: hasFilter ? onResetFilter : onAddHost,
            ),
          ],
        ),
      ),
    );
  }
}

class _UpdateReadyBar extends StatefulWidget {
  const _UpdateReadyBar({
    required this.update,
    required this.l10n,
    required this.onTap,
  });

  final UpdateInfo update;
  final NdL10n l10n;
  final VoidCallback onTap;

  @override
  State<_UpdateReadyBar> createState() => _UpdateReadyBarState();
}

class _UpdateReadyBarState extends State<_UpdateReadyBar> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    final u = widget.update;
    final l10n = widget.l10n;

    final String label;
    if (u.state == 'downloading') {
      label = u.totalBytes > 0
          ? l10n.updatingProgress(u.latestVersion, u.downloadPercent)
          : l10n.t('正在下载 v${u.latestVersion}…', 'Downloading v${u.latestVersion}…');
    } else if (u.state == 'ready_to_install') {
      label = l10n.t('安装包已就绪 v${u.latestVersion}', 'Update Ready v${u.latestVersion}');
    } else if (u.state == 'installing' || u.state == 'verifying') {
      label = l10n.installingUpdate(u.latestVersion);
    } else {
      label = l10n.updateFound(u.latestVersion);
    }

    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: widget.onTap,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 110),
          padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 7),
          decoration: BoxDecoration(
            color: p.accent.withValues(
              alpha: _hovered ? (p.isDark ? 0.28 : 0.18) : (p.isDark ? 0.20 : 0.12),
            ),
            borderRadius: NdRadii.controlBorder,
            border: Border.all(
              color: p.accent.withValues(alpha: 0.42),
              width: 1,
            ),
          ),
          child: Row(
            children: [
              NdIcon(NdIconData.downloadCircle, size: 14, color: p.accent),
              const SizedBox(width: 7),
              Expanded(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: NdTextStyles.ui(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w600,
                    color: p.accent,
                  ),
                ),
              ),
              NdIcon(NdIconData.chevronRight, size: 12, color: p.accent),
            ],
          ),
        ),
      ),
    );
  }
}

class _QuickNavBarItem extends StatefulWidget {
  const _QuickNavBarItem({
    required this.icon,
    required this.label,
    required this.active,
    required this.onTap,
    this.trailingBadge,
    this.trailingBadgeTone = NdBadgeTone.accent,
    this.statusDot,
    this.statusLabel,
  });

  final NdIconData icon;
  final String label;
  final bool active;
  final VoidCallback onTap;
  final String? trailingBadge;
  final NdBadgeTone trailingBadgeTone;
  final NdStatusKind? statusDot;
  final String? statusLabel;

  @override
  State<_QuickNavBarItem> createState() => _QuickNavBarItemState();
}

class _QuickNavBarItemState extends State<_QuickNavBarItem> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    final bg = widget.active
        ? p.accent.withValues(alpha: p.isDark ? 0.18 : 0.12)
        : (_hovered
            ? (p.isDark
                ? Colors.white.withValues(alpha: 0.05)
                : Colors.black.withValues(alpha: 0.045))
            : Colors.transparent);

    final fg = widget.active ? p.accent : p.textPrimary;

    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: widget.onTap,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 100),
          height: 31,
          padding: const EdgeInsets.symmetric(horizontal: 9),
          decoration: BoxDecoration(
            color: bg,
            borderRadius: NdRadii.controlBorder,
            border: Border.all(
              color: widget.active
                  ? p.accent.withValues(alpha: 0.35)
                  : Colors.transparent,
              width: 1,
            ),
          ),
          child: Row(
            children: [
              NdIcon(
                widget.icon,
                size: 14,
                color: widget.active ? p.accent : p.textSecondary,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  widget.label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: NdTextStyles.ui(
                    fontSize: 12.5,
                    fontWeight:
                        widget.active ? FontWeight.w600 : FontWeight.w500,
                    color: fg,
                  ),
                ),
              ),
              if (widget.trailingBadge != null &&
                  widget.trailingBadge!.isNotEmpty) ...[
                const SizedBox(width: 6),
                ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 96),
                  child: NdBadge(
                    label: widget.trailingBadge!,
                    tone: widget.trailingBadgeTone,
                    compact: true,
                  ),
                ),
              ] else if (widget.statusDot != null) ...[
                const SizedBox(width: 6),
                NdStatusDot(status: widget.statusDot!, size: 7),
                if (widget.statusLabel != null) ...[
                  const SizedBox(width: 5),
                  Text(
                    widget.statusLabel!,
                    style: NdTextStyles.ui(
                      fontSize: 11,
                      fontWeight: FontWeight.w500,
                      color: widget.statusDot == NdStatusKind.online
                          ? p.online
                          : p.warning,
                    ),
                  ),
                ],
              ],
            ],
          ),
        ),
      ),
    );
  }
}

class _SidebarFooter extends StatelessWidget {
  const _SidebarFooter({
    required this.store,
    required this.toasts,
    required this.l10n,
  });

  final NdAppStore store;
  final NdToastController toasts;
  final NdL10n l10n;

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    final settings = store.engineState.settings;
    final themeMode = settings.theme;
    final (NdIconData themeIcon, String themeTooltip, String nextTheme) =
        switch (themeMode) {
      'light' => (NdIconData.sun, l10n.themeLight, 'dark'),
      'dark' => (NdIconData.moon, l10n.themeDark, 'system'),
      _ => (NdIconData.themeAuto, l10n.themeSystem, 'light'),
    };

    final nextLang = l10n.isZh ? 'en' : 'zh';
    final langLabel = l10n.isZh ? 'EN' : '中';

    return SizedBox(
      height: 38,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 10),
        child: Row(
          children: [
            NdStatusDot(
              status: store.engineConnected
                  ? NdStatusKind.online
                  : NdStatusKind.warning,
              size: 6.5,
              glow: store.engineConnected,
            ),
            const SizedBox(width: 6),
            Expanded(
              child: Text(
                store.engineConnected
                    ? l10n.t('实时同步', 'Live Sync')
                    : l10n.t('正在重连…', 'Reconnecting…'),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: NdTextStyles.ui(
                  fontSize: 11,
                  fontWeight: FontWeight.w500,
                  color: store.engineConnected ? p.textSecondary : p.warning,
                ),
              ),
            ),
            NdButton(
              icon: themeIcon,
              variant: NdButtonVariant.iconOnly,
              size: NdButtonSize.small,
              tooltip: '${l10n.themeLabel}: $themeTooltip',
              onPressed: () async {
                try {
                  await store.updateSettings(theme: nextTheme);
                } catch (e) {
                  toasts.err(e.toString());
                }
              },
            ),
            const SizedBox(width: 2),
            NdButton(
              label: langLabel,
              variant: NdButtonVariant.ghost,
              size: NdButtonSize.small,
              tooltip: l10n.languageLabel,
              onPressed: () async {
                try {
                  await store.updateSettings(language: nextLang);
                } catch (e) {
                  toasts.err(e.toString());
                }
              },
            ),
            const SizedBox(width: 2),
            NdButton(
              icon: NdIconData.gear,
              variant: NdButtonVariant.iconOnly,
              size: NdButtonSize.small,
              tooltip: l10n.settingsTabGeneral,
              onPressed: () => store.selectDestination(
                NdDestination.settings,
                settingsTab: NdSettingsTab.general,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
