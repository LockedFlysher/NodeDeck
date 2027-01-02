import 'dart:io' show Platform;
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show kIsWeb;
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:nodedeck_client/nodedeck_client.dart';
import 'package:nodedeck_ui/nodedeck_ui.dart';

import '../features/coop_rooms/coop_rooms_view.dart';
import '../features/file_transfer/file_transfer_view.dart';
import '../features/host_detail/host_detail_view.dart';
import '../features/mobile_controls/virtual_key_models.dart';
import '../features/modals/remote_host_update_dialog.dart';
import '../features/remote_assist/remote_assist_view.dart';
import '../features/settings/settings_view.dart';
import '../features/terminal/pty_terminal_view.dart';

/// Compact / mobile navigation shell rendered for viewports narrower than 760px
/// (iPhone, Android phones, and iPad split-view).
///
/// Implements the crisp 3-tab bottom navigation bar:
/// 1. Devices (`NdIconData.server`) -> mobile host list & full-screen Host Detail
/// 2. Co-op (`NdIconData.gamepad`) -> segmented switcher for Co-op Rooms / Remote Assist
/// 3. Settings (`NdIconData.gear`) -> mobile Settings view
class MobileShell extends StatefulWidget {
  const MobileShell({
    super.key,
    required this.store,
    required this.toasts,
    required this.fileTransferHost,
    required this.ptyTerminalHost,
    required this.onAddHost,
    required this.onEditHost,
    required this.onOpenFileTransfer,
    required this.onCloseFileTransfer,
    required this.onOpenPtyTerminal,
    required this.onClosePtyTerminal,
    required this.onOpenLanPairing,
    required this.onPairPin,
    required this.onAddForward,
    required this.onOpenEncoderSettings,
    required this.onAddMount,
    required this.onOpenUpdater,
    required this.onOpenAgreement,
    this.onStartStream,
    this.onQuitRequested,
    this.stallBanner,
  });

  final NdAppStore store;
  final NdToastController toasts;
  final HostConfig? fileTransferHost;
  final HostConfig? ptyTerminalHost;

  final VoidCallback onAddHost;
  final void Function(HostConfig host) onEditHost;
  final void Function(HostConfig host) onOpenFileTransfer;
  final VoidCallback onCloseFileTransfer;
  final void Function(HostConfig host) onOpenPtyTerminal;
  final VoidCallback onClosePtyTerminal;
  final VoidCallback onOpenLanPairing;
  final void Function(HostConfig host) onPairPin;
  final void Function(HostConfig host) onAddForward;
  final void Function(HostConfig host) onOpenEncoderSettings;
  final void Function(HostConfig host) onAddMount;
  final VoidCallback onOpenUpdater;
  final VoidCallback onOpenAgreement;
  final Future<void> Function(
    HostConfig host, {
    bool secondaryDisplay,
    String? placement,
  })? onStartStream;
  final VoidCallback? onQuitRequested;
  final Widget? stallBanner;

  @override
  State<MobileShell> createState() => _MobileShellState();
}

enum _MobileTab { devices, coop, settings }

enum _MobileCoopMode { rooms, assist }

class _MobileShellState extends State<MobileShell> {
  bool _showingHostDetail = false;
  _MobileCoopMode _coopMode = _MobileCoopMode.rooms;
  late final TextEditingController _searchCtrl;

  @override
  void initState() {
    super.initState();
    final stateDir = widget.store.engineState.stateDir;
    if (stateDir.isNotEmpty) {
      VirtualKeyLayoutRegistry.configureStorageDir(stateDir);
    }
    _searchCtrl = TextEditingController(text: widget.store.searchQuery);
    if (widget.store.activeDestination == NdDestination.assist) {
      _coopMode = _MobileCoopMode.assist;
    }
  }

  @override
  void dispose() {
    _searchCtrl.dispose();
    super.dispose();
  }

  _MobileTab _currentTab(NdDestination dest) {
    return switch (dest) {
      NdDestination.hosts => _MobileTab.devices,
      NdDestination.rooms || NdDestination.assist => _MobileTab.coop,
      NdDestination.settings => _MobileTab.settings,
    };
  }

  void _selectBottomTab(_MobileTab tab) {
    switch (tab) {
      case _MobileTab.devices:
        if (_currentTab(widget.store.activeDestination) == _MobileTab.devices &&
            _showingHostDetail) {
          setState(() => _showingHostDetail = false);
        }
        widget.store.selectDestination(NdDestination.hosts);
      case _MobileTab.coop:
        setState(() => _showingHostDetail = false);
        widget.store.selectDestination(
          _coopMode == _MobileCoopMode.assist
              ? NdDestination.assist
              : NdDestination.rooms,
        );
      case _MobileTab.settings:
        setState(() => _showingHostDetail = false);
        widget.store.selectDestination(NdDestination.settings);
    }
  }

  void _openHostDetail(HostConfig host) {
    widget.store.selectHost(host.id);
    setState(() => _showingHostDetail = true);
    if (widget.store.shouldPromptRemoteUpdateFor(host)) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          showRemoteHostUpdateConfirmDialog(
            context,
            store: widget.store,
            toasts: widget.toasts,
            host: host,
          );
        }
      });
    }
  }

  void _popHostDetail() {
    if (!_showingHostDetail) return;
    setState(() => _showingHostDetail = false);
  }

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    final store = widget.store;
    final l10n = store.l10n;

    final activeTab = _currentTab(store.activeDestination);
    final selectedHost = store.selectedHost;
    final inHostDetail =
        activeTab == _MobileTab.devices && _showingHostDetail && selectedHost != null;

    final canPopApp = widget.fileTransferHost == null &&
        widget.ptyTerminalHost == null &&
        !inHostDetail &&
        activeTab == _MobileTab.devices;

    void handleBackNavigation() {
      if (widget.fileTransferHost != null) {
        widget.onCloseFileTransfer();
      } else if (widget.ptyTerminalHost != null) {
        widget.onClosePtyTerminal();
      } else if (inHostDetail) {
        _popHostDetail();
      } else if (activeTab != _MobileTab.devices) {
        _selectBottomTab(_MobileTab.devices);
      }
    }

    final isIos = !kIsWeb && Platform.isIOS;
    final iosTopClearance = isIos
        ? math.max(MediaQuery.paddingOf(context).top, 24.0) + 14.0
        : 0.0;

    // Full-screen File Transfer overlay on mobile
    if (widget.fileTransferHost != null) {
      return PopScope(
        canPop: false,
        onPopInvokedWithResult: (didPop, _) {
          if (!didPop) handleBackNavigation();
        },
        child: ColoredBox(
          color: p.modalBg,
          child: SafeArea(
            top: !isIos,
            child: Padding(
              padding: EdgeInsets.only(top: iosTopClearance),
              child: FileTransferOverlay(
                store: store,
                toasts: widget.toasts,
                host: widget.fileTransferHost!,
                onClose: widget.onCloseFileTransfer,
              ),
            ),
          ),
        ),
      );
    }

    // Full-screen PTY Terminal overlay on mobile
    if (widget.ptyTerminalHost != null) {
      return PopScope(
        canPop: false,
        onPopInvokedWithResult: (didPop, _) {
          if (!didPop) handleBackNavigation();
        },
        child: ColoredBox(
          color: p.cardBg,
          child: SafeArea(
            top: !isIos,
            child: Padding(
              padding: EdgeInsets.only(top: iosTopClearance),
              child: PtyTerminalView(
                store: store,
                toasts: widget.toasts,
                host: widget.ptyTerminalHost!,
                onClose: widget.onClosePtyTerminal,
              ),
            ),
          ),
        ),
      );
    }

    return PopScope(
      canPop: canPopApp,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) handleBackNavigation();
      },
      child: ColoredBox(
        color: p.windowBg,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (iosTopClearance > 0) SizedBox(height: iosTopClearance),
            if (widget.stallBanner != null)
              SafeArea(top: !isIos, bottom: false, child: widget.stallBanner!),
            Expanded(
              child: SafeArea(
                top: !isIos && widget.stallBanner == null,
                bottom: false,
                child: switch (activeTab) {
                  _MobileTab.devices => inHostDetail
                      ? _buildHostDetailScreen(context, p, l10n, selectedHost)
                      : _buildDevicesListScreen(context, p, l10n),
                  _MobileTab.coop => _buildCoopScreen(context, p, l10n),
                  _MobileTab.settings => SettingsView(
                      store: store,
                      toasts: widget.toasts,
                      onOpenUpdater: widget.onOpenUpdater,
                      onOpenAgreement: widget.onOpenAgreement,
                      onQuitRequested: null,
                    ),
                },
              ),
            ),
            _MobileBottomNavBar(
              activeTab: activeTab,
              l10n: l10n,
              onSelect: _selectBottomTab,
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildDevicesListScreen(
    BuildContext context,
    NdPalette p,
    NdL10n l10n,
  ) {
    final store = widget.store;
    final state = store.engineState;
    final hosts = store.sortedFilteredHosts;
    final hasLanDot =
        store.lanPeers.isNotEmpty || store.pendingLanPairRequests.isNotEmpty;
    final hasIncomingLanPair = store.pendingLanPairRequests.isNotEmpty;

    if (_searchCtrl.text != store.searchQuery) {
      _searchCtrl.value = TextEditingValue(
        text: store.searchQuery,
        selection: TextSelection.collapsed(offset: store.searchQuery.length),
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // Pinned top header: Brand + LAN QR Pairing + Add Host
        Container(
          color: p.sidebarBg,
          padding: const EdgeInsets.fromLTRB(14, 10, 12, 10),
          child: Row(
            children: [
              Container(
                width: 32,
                height: 32,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: p.accent,
                  borderRadius: BorderRadius.circular(8),
                ),
                child: const NdIcon(
                  NdIconData.terminal,
                  size: 16,
                  color: Colors.white,
                  strokeWidth: 2.0,
                ),
              ),
              const SizedBox(width: 10),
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
                        fontSize: 15,
                        fontWeight: FontWeight.w700,
                        color: p.textPrimary,
                        height: 1.15,
                      ),
                    ),
                    Text(
                      l10n.onlineCount(store.onlineHostCount, state.hosts.length),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: NdTextStyles.ui(
                        fontSize: 11,
                        color: p.textSecondary,
                        tabularFigures: true,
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
                    onPressed: widget.onOpenLanPairing,
                  ),
                  if (hasLanDot)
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
              const SizedBox(width: 4),
              NdButton(
                icon: NdIconData.plus,
                variant: NdButtonVariant.iconOnly,
                size: NdButtonSize.regular,
                tooltip: l10n.addHost,
                onPressed: widget.onAddHost,
              ),
            ],
          ),
        ),
        Divider(height: 1, thickness: 1, color: p.divider),

        // Search & Filter controls
        Container(
          color: p.windowBg,
          padding: const EdgeInsets.fromLTRB(12, 10, 12, 8),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Expanded(
                    child: SizedBox(
                      height: 34,
                      child: TextField(
                        controller: _searchCtrl,
                        onChanged: store.setSearchQuery,
                        style: NdTextStyles.ui(fontSize: 13, color: p.textPrimary),
                        decoration: InputDecoration(
                          hintText: l10n.searchPlaceholder,
                          hintStyle: NdTextStyles.ui(fontSize: 12.5, color: p.textTertiary),
                          contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 0),
                          prefixIconConstraints: const BoxConstraints(minWidth: 30, minHeight: 30),
                          prefixIcon: Padding(
                            padding: const EdgeInsets.only(left: 9, right: 4),
                            child: NdIcon(NdIconData.search, size: 13.5, color: p.textTertiary),
                          ),
                          suffixIcon: store.searchQuery.isNotEmpty
                              ? GestureDetector(
                                  behavior: HitTestBehavior.opaque,
                                  onTap: () {
                                    _searchCtrl.clear();
                                    store.setSearchQuery('');
                                  },
                                  child: Padding(
                                    padding: const EdgeInsets.all(8),
                                    child: NdIcon(NdIconData.close, size: 12, color: p.textTertiary),
                                  ),
                                )
                              : null,
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 6),
                  NdButton(
                    icon: NdIconData.refresh,
                    variant: NdButtonVariant.iconOnly,
                    size: NdButtonSize.regular,
                    loading: store.isBusy('probeAll'),
                    tooltip: l10n.refresh,
                    onPressed: () async {
                      try {
                        await store.probeAll();
                      } catch (e) {
                        widget.toasts.err(e.toString());
                      }
                    },
                  ),
                ],
              ),
              const SizedBox(height: 8),
              SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: NdSegmentedBar<NdHostFilter>(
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
            ],
          ),
        ),
        Divider(height: 1, thickness: 1, color: p.divider),

        // Scrollable mobile host list
        Expanded(
          child: hosts.isEmpty
              ? Center(
                  child: Padding(
                    padding: const EdgeInsets.all(24),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        NdIcon(NdIconData.server, size: 28, color: p.textTertiary),
                        const SizedBox(height: 10),
                        Text(
                          store.searchQuery.isNotEmpty ||
                                  store.hostFilter != NdHostFilter.all
                              ? l10n.t('没有匹配的设备', 'No matching devices')
                              : l10n.noHostTitle,
                          style: NdTextStyles.ui(
                            fontSize: 14,
                            fontWeight: FontWeight.w600,
                            color: p.textPrimary,
                          ),
                        ),
                        const SizedBox(height: 12),
                        if (store.searchQuery.isNotEmpty ||
                            store.hostFilter != NdHostFilter.all)
                          NdButton(
                            label: l10n.t('重置筛选', 'Reset Filters'),
                            variant: NdButtonVariant.secondary,
                            onPressed: () {
                              store.setSearchQuery('');
                              store.setHostFilter(NdHostFilter.all);
                            },
                          )
                        else
                          NdButton(
                            label: l10n.addHost,
                            icon: NdIconData.plus,
                            variant: NdButtonVariant.primary,
                            onPressed: widget.onAddHost,
                          ),
                      ],
                    ),
                  ),
                )
              : ListView.separated(
                  padding: const EdgeInsets.fromLTRB(12, 10, 12, 16),
                  itemCount: hosts.length,
                  separatorBuilder: (_, __) => const SizedBox(height: 8),
                  itemBuilder: (context, index) {
                    final host = hosts[index];
                    final probe = store.probeFor(host.id);
                    final caps = store.capabilitiesFor(host);
                    return _MobileHostCard(
                      key: ValueKey<String>('mobile_host_${host.id}'),
                      host: host,
                      probe: probe,
                      caps: caps,
                      expectedHostVersion: store.expectedHostVersion,
                      l10n: l10n,
                      onTap: () => _openHostDetail(host),
                    );
                  },
                ),
        ),
      ],
    );
  }

  Widget _buildHostDetailScreen(
    BuildContext context,
    NdPalette p,
    NdL10n l10n,
    HostConfig host,
  ) {
    final store = widget.store;
    final probe = store.probeFor(host.id);
    final caps = store.capabilitiesFor(host);
    final isOnline = caps.isSelf || (probe?.online ?? false);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // Pinned mobile detail top bar (Back + Host Name + Status Dot)
        Container(
          key: const ValueKey<String>('mobile_host_detail_bar'),
          color: p.sidebarBg,
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
          child: Row(
            children: [
              NdButton(
                key: const ValueKey<String>('mobile_host_detail_back'),
                icon: NdIconData.arrowLeft,
                label: l10n.mobileBack,
                variant: NdButtonVariant.ghost,
                size: NdButtonSize.small,
                onPressed: _popHostDetail,
              ),
              const SizedBox(width: 6),
              NdStatusDot(
                status: isOnline ? NdStatusKind.online : NdStatusKind.offline,
                size: 7.5,
                glow: isOnline,
              ),
              const SizedBox(width: 7),
              Expanded(
                child: Text(
                  host.alias,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: NdTextStyles.ui(
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                    color: p.textPrimary,
                  ),
                ),
              ),
              NdBadge(
                label: isOnline ? l10n.online : l10n.offline,
                tone: isOnline ? NdBadgeTone.online : NdBadgeTone.critical,
                compact: true,
              ),
            ],
          ),
        ),
        Divider(height: 1, thickness: 1, color: p.divider),
        Expanded(
          child: HostDetailView(
            store: store,
            toasts: widget.toasts,
            compactMode: true,
            onAddHost: widget.onAddHost,
            onEditHost: widget.onEditHost,
            onOpenFileTransfer: widget.onOpenFileTransfer,
            onOpenPtyTerminal: widget.onOpenPtyTerminal,
            onPairPin: widget.onPairPin,
            onAddForward: () => widget.onAddForward(host),
            onOpenEncoderSettings: widget.onOpenEncoderSettings,
            onAddMount: () => widget.onAddMount(host),
            onStartStream: widget.onStartStream,
          ),
        ),
      ],
    );
  }

  Widget _buildCoopScreen(
    BuildContext context,
    NdPalette p,
    NdL10n l10n,
  ) {
    final effectiveCoopMode = widget.store.activeDestination == NdDestination.assist
        ? _MobileCoopMode.assist
        : _coopMode;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Container(
          color: p.sidebarBg,
          padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
          child: NdSegmentedBar<_MobileCoopMode>(
            expand: true,
            selected: effectiveCoopMode,
            onChanged: (next) {
              setState(() => _coopMode = next);
              widget.store.selectDestination(
                next == _MobileCoopMode.assist
                    ? NdDestination.assist
                    : NdDestination.rooms,
              );
            },
            items: <NdSegmentItem<_MobileCoopMode>>[
              NdSegmentItem<_MobileCoopMode>(
                value: _MobileCoopMode.rooms,
                label: l10n.coopRooms,
                icon: NdIconData.gamepad,
              ),
              NdSegmentItem<_MobileCoopMode>(
                value: _MobileCoopMode.assist,
                label: l10n.remoteAssist,
                icon: NdIconData.assist,
              ),
            ],
          ),
        ),
        Divider(height: 1, thickness: 1, color: p.divider),
        Expanded(
          child: effectiveCoopMode == _MobileCoopMode.rooms
              ? CoopRoomsView(store: widget.store, toasts: widget.toasts)
              : RemoteAssistView(store: widget.store, toasts: widget.toasts),
        ),
      ],
    );
  }
}

class _MobileHostCard extends StatelessWidget {
  const _MobileHostCard({
    super.key,
    required this.host,
    required this.probe,
    required this.caps,
    required this.expectedHostVersion,
    required this.l10n,
    required this.onTap,
  });

  final HostConfig host;
  final HostProbe? probe;
  final HostCapabilities caps;
  final String expectedHostVersion;
  final NdL10n l10n;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    final isOnline = caps.isSelf || (probe?.online ?? false);
    final stripeColor = !isOnline
        ? const Color(0xFF94A3B8)
        : (host.isLan ? p.accent : (host.isCloud ? p.cloud : p.ssh));

    final address = (probe != null && probe!.activeAddress.isNotEmpty)
        ? probe!.activeAddress
        : host.primaryAddress;
    final routeBadge = probe?.routeBadge ?? '';

    String statusLabel;
    Color statusColor;
    if (caps.isSelf) {
      statusLabel = l10n.localLabel;
      statusColor = p.accent;
    } else if (!isOnline) {
      statusLabel = l10n.offline;
      statusColor = p.textTertiary;
    } else if (probe?.latencyMs != null) {
      final ms = probe!.latencyMs!.round();
      statusLabel = '${ms}ms';
      statusColor =
          ms >= 120 ? p.critical : (ms >= 60 ? p.warning : p.online);
    } else {
      statusLabel = l10n.online;
      statusColor = p.online;
    }

    return Opacity(
      opacity: isOnline ? 1.0 : 0.56,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: Container(
          decoration: BoxDecoration(
            color: p.cardBg,
            borderRadius: NdRadii.cardBorder,
            border: Border.all(color: p.border, width: 1),
          ),
          clipBehavior: Clip.antiAlias,
          child: IntrinsicHeight(
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Container(width: 3.5, color: stripeColor),
                Expanded(
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 11),
                    child: Row(
                      children: [
                        HostAvatar(
                          alias: host.alias,
                          platform: caps.platform,
                          size: 38,
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Row(
                                children: [
                                  if (host.pinned) ...[
                                    NdIcon(
                                      NdIconData.pinFilled,
                                      size: 11,
                                      color: p.accent,
                                    ),
                                    const SizedBox(width: 4),
                                  ],
                                  Flexible(
                                    child: Text(
                                      host.alias,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: NdTextStyles.ui(
                                        fontSize: 13.5,
                                        fontWeight: FontWeight.w600,
                                        color: p.textPrimary,
                                      ),
                                    ),
                                  ),
                                  const SizedBox(width: 6),
                                  NdStatusDot(
                                    status: isOnline
                                        ? NdStatusKind.online
                                        : NdStatusKind.offline,
                                    size: 6.5,
                                  ),
                                ],
                              ),
                              const SizedBox(height: 4),
                              Row(
                                children: [
                                  NdBadge(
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
                                  if (isOnline && routeBadge.isNotEmpty) ...[
                                    const SizedBox(width: 5),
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
                                  if (isOnline &&
                                      !caps.isSelf &&
                                      !caps.isMobile &&
                                      probe != null &&
                                      probe!.displayAgentVersion.isNotEmpty) ...[
                                    const SizedBox(width: 5),
                                    Flexible(
                                      child: NdBadge(
                                        label: probe!.isBehindVersion(expectedHostVersion)
                                            ? '${probe!.displayAgentVersion} ↑'
                                            : probe!.displayAgentVersion,
                                        tone: probe!.isBehindVersion(expectedHostVersion)
                                            ? NdBadgeTone.warning
                                            : NdBadgeTone.neutral,
                                        mono: true,
                                        compact: true,
                                      ),
                                    ),
                                  ],
                                  if (address.isNotEmpty) ...[
                                    const SizedBox(width: 6),
                                    Expanded(
                                      child: Text(
                                        address,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: NdTextStyles.mono(
                                          fontSize: 11,
                                          color: p.textTertiary,
                                        ),
                                      ),
                                    ),
                                  ],
                                ],
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(width: 8),
                        Column(
                          mainAxisAlignment: MainAxisAlignment.center,
                          crossAxisAlignment: CrossAxisAlignment.end,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(
                              statusLabel,
                              style: NdTextStyles.mono(
                                fontSize: 11.5,
                                fontWeight: FontWeight.w600,
                                color: statusColor,
                              ),
                            ),
                            const SizedBox(height: 3),
                            NdIcon(
                              NdIconData.chevronRight,
                              size: 13,
                              color: p.textTertiary,
                            ),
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
    );
  }
}

class _MobileBottomNavBar extends StatelessWidget {
  const _MobileBottomNavBar({
    required this.activeTab,
    required this.l10n,
    required this.onSelect,
  });

  final _MobileTab activeTab;
  final NdL10n l10n;
  final ValueChanged<_MobileTab> onSelect;

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    return DecoratedBox(
      key: const ValueKey<String>('mobile_bottom_nav'),
      decoration: BoxDecoration(
        color: p.sidebarBg,
        border: Border(top: BorderSide(color: p.divider, width: 1)),
      ),
      child: SafeArea(
        top: false,
        child: SizedBox(
          height: 56,
          child: Row(
            children: [
              _BottomNavItem(
                key: const ValueKey<String>('mobile_tab_devices'),
                icon: NdIconData.server,
                label: l10n.mobileTabDevices,
                active: activeTab == _MobileTab.devices,
                onTap: () => onSelect(_MobileTab.devices),
              ),
              _BottomNavItem(
                key: const ValueKey<String>('mobile_tab_coop'),
                icon: NdIconData.gamepad,
                label: l10n.mobileTabCoop,
                active: activeTab == _MobileTab.coop,
                onTap: () => onSelect(_MobileTab.coop),
              ),
              _BottomNavItem(
                key: const ValueKey<String>('mobile_tab_settings'),
                icon: NdIconData.gear,
                label: l10n.mobileTabSettings,
                active: activeTab == _MobileTab.settings,
                onTap: () => onSelect(_MobileTab.settings),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _BottomNavItem extends StatelessWidget {
  const _BottomNavItem({
    super.key,
    required this.icon,
    required this.label,
    required this.active,
    required this.onTap,
  });

  final NdIconData icon;
  final String label;
  final bool active;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    final fg = active ? p.accent : p.textSecondary;

    return Expanded(
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 3),
              decoration: BoxDecoration(
                color: active
                    ? p.accent.withValues(alpha: p.isDark ? 0.18 : 0.12)
                    : Colors.transparent,
                borderRadius: BorderRadius.circular(12),
              ),
              child: NdIcon(icon, size: 18, color: fg),
            ),
            const SizedBox(height: 2),
            Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: NdTextStyles.ui(
                fontSize: 11,
                fontWeight: active ? FontWeight.w600 : FontWeight.w500,
                color: fg,
                height: 1.1,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
