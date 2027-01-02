// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:nodedeck_client/nodedeck_client.dart';
import 'package:nodedeck_ui/nodedeck_ui.dart';

import '../modals/remote_host_update_dialog.dart';

/// Overview tab inside [HostDetailView]:
/// - Local device status summary card for `isSelf`
/// - Read-only peer summary card for mobile peers
/// - 4-column responsive resource telemetry, GPU accelerators, Slurm cluster
///   table (with Idle/Mix/Alloc/All filter), Top Processes, and 2-column
///   Connection & System info panels.
class OverviewTab extends StatelessWidget {
  const OverviewTab({
    super.key,
    required this.store,
    required this.toasts,
    required this.host,
    required this.probe,
    required this.caps,
  });

  final NdAppStore store;
  final NdToastController toasts;
  final HostConfig host;
  final HostProbe? probe;
  final HostCapabilities caps;

  @override
  Widget build(BuildContext context) {
    final l10n = store.l10n;
    final state = store.engineState;
    final metrics = probe?.metrics;

    if (caps.isSelf) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _SelfDeviceSummaryCard(
            store: store,
            toasts: toasts,
            state: state,
            caps: caps,
            l10n: l10n,
          ),
          const SizedBox(height: 14),
          _InfoPanelsRow(
            store: store,
            host: host,
            probe: probe,
            caps: caps,
            state: state,
            l10n: l10n,
            toasts: toasts,
          ),
        ],
      );
    }

    if (caps.isMobile) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _MobilePeerSummaryCard(
            host: host,
            probe: probe,
            caps: caps,
            l10n: l10n,
          ),
          const SizedBox(height: 14),
          _InfoPanelsRow(
            store: store,
            host: host,
            probe: probe,
            caps: caps,
            state: state,
            l10n: l10n,
            toasts: toasts,
          ),
        ],
      );
    }

    final isOutdatedRemote = !caps.isSelf &&
        !caps.isMobile &&
        probe != null &&
        probe!.isBehindVersion(store.expectedHostVersion);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (isOutdatedRemote) ...[
          Container(
            key: const ValueKey<String>('overview_remote_update_banner'),
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
            decoration: BoxDecoration(
              color: context.nd.warning.withValues(
                alpha: context.nd.isDark ? 0.14 : 0.10,
              ),
              borderRadius: NdRadii.cardBorder,
              border: Border.all(
                color: context.nd.warning.withValues(alpha: 0.42),
                width: 1,
              ),
            ),
            child: Wrap(
              spacing: 12,
              runSpacing: 8,
              alignment: WrapAlignment.spaceBetween,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    NdIcon(
                      NdIconData.warning,
                      size: 16,
                      color: context.nd.warning,
                    ),
                    const SizedBox(width: 9),
                    Flexible(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            l10n.remoteUpdateOutdatedBannerTitle,
                            style: NdTextStyles.ui(
                              fontSize: 13,
                              fontWeight: FontWeight.w600,
                              color: context.nd.textPrimary,
                            ),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            '${probe!.displayAgentVersion} → v${store.expectedHostVersion}',
                            style: NdTextStyles.mono(
                              fontSize: 11.5,
                              color: context.nd.textSecondary,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
                NdButton(
                  key: const ValueKey<String>('overview_remote_update_confirm_btn'),
                  label: l10n.remoteUpdateConfirmAction,
                  icon: NdIconData.downloadCircle,
                  variant: NdButtonVariant.primary,
                  size: NdButtonSize.small,
                  onPressed: () => showRemoteHostUpdateConfirmDialog(
                    context,
                    store: store,
                    toasts: toasts,
                    host: host,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 14),
        ],
        if (metrics != null) ...[
          _ResourceGrid(metrics: metrics, l10n: l10n),
          if (metrics.gpus.isNotEmpty) ...[
            const SizedBox(height: 14),
            _GpuAcceleratorsCard(gpus: metrics.gpus, l10n: l10n),
          ],
          if (metrics.slurmNodes.isNotEmpty) ...[
            const SizedBox(height: 14),
            _SlurmClusterCard(nodes: metrics.slurmNodes, l10n: l10n),
          ],
          if (metrics.topProcesses.isNotEmpty) ...[
            const SizedBox(height: 14),
            _TopProcessesCard(processes: metrics.topProcesses, l10n: l10n),
          ],
        ] else ...[
          _CapabilitySummaryCard(
            host: host,
            probe: probe,
            caps: caps,
            l10n: l10n,
          ),
        ],
        const SizedBox(height: 14),
        _InfoPanelsRow(
          store: store,
          host: host,
          probe: probe,
          caps: caps,
          state: state,
          l10n: l10n,
          toasts: toasts,
        ),
      ],
    );
  }
}

class _SelfDeviceSummaryCard extends StatelessWidget {
  const _SelfDeviceSummaryCard({
    required this.store,
    required this.toasts,
    required this.state,
    required this.caps,
    required this.l10n,
  });

  final NdAppStore store;
  final NdToastController toasts;
  final EngineState state;
  final HostCapabilities caps;
  final NdL10n l10n;

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    final lh = state.localHost;
    final acc = state.account;
    final isMobileSelf = caps.isMobile || store.isMobileClient;

    if (isMobileSelf) {
      return NdCard(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            NdSectionHeader(
              leading: NdIcon(NdIconData.phone, size: 15, color: p.accent),
              title: l10n.t('当前移动控制端', 'This Mobile Controller'),
              detail: acc.deviceName.isNotEmpty ? acc.deviceName : null,
              trailing: NdButton(
                label: l10n.t('账号与组网', 'Account & Mesh'),
                icon: NdIconData.network,
                variant: NdButtonVariant.secondary,
                size: NdButtonSize.small,
                onPressed: () => store.selectDestination(
                  NdDestination.settings,
                  settingsTab: NdSettingsTab.account,
                ),
              ),
            ),
            LayoutBuilder(
              builder: (context, constraints) {
                final cols = constraints.maxWidth >= 560 ? 2 : 1;
                final items = <Widget>[
                  _SummaryStatBox(
                    label: l10n.t('设备角色', 'Device Role'),
                    value: l10n.t('移动控制端', 'Mobile Controller'),
                    statusDot: NdStatusKind.online,
                    subtext: l10n.t(
                      '可远程控制桌面节点、传输文件并使用交互终端',
                      'Control desktop hosts, transfer files, and open PTY terminals',
                    ),
                  ),
                  _SummaryStatBox(
                    label: l10n.t('组网虚拟 IP', 'Mesh Virtual IP'),
                    value: acc.virtualIp.isNotEmpty ? acc.virtualIp : '—',
                    mono: true,
                    statusDot: acc.loggedIn && acc.daemonRunning
                        ? NdStatusKind.online
                        : NdStatusKind.checking,
                    subtext: acc.loggedIn
                        ? (acc.daemonRunning
                            ? l10n.t('组网链路已连接', 'Mesh tunnel connected')
                            : l10n.t('局域网直连模式 · 组网待连接', 'LAN direct mode · Mesh standby'))
                        : l10n.t('未登录云端账号（可使用局域网扫码配对）', 'Not signed in (LAN QR pairing available)'),
                  ),
                ];
                if (cols == 1) {
                  return Column(
                    children: [
                      items[0],
                      const SizedBox(height: 8),
                      items[1],
                    ],
                  );
                }
                return Row(
                  children: [
                    Expanded(child: items[0]),
                    const SizedBox(width: 10),
                    Expanded(child: items[1]),
                  ],
                );
              },
            ),
          ],
        ),
      );
    }

    return NdCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          NdSectionHeader(
            leading: NdIcon(NdIconData.desktop, size: 15, color: p.accent),
            title: l10n.t('本机被控状态概览', 'Local Device Status'),
            detail: acc.deviceName.isNotEmpty ? acc.deviceName : null,
            trailing: Wrap(
              spacing: 8,
              runSpacing: 6,
              children: [
                NdAsyncButton(
                  label: lh.running
                      ? l10n.t('重新同步被控端', 'Re-sync Host')
                      : l10n.t('启用本机被控', 'Enable Host'),
                  icon: NdIconData.bolt,
                  variant: NdButtonVariant.primary,
                  size: NdButtonSize.small,
                  onPressed: () async {
                    try {
                      if (lh.running) {
                        await store.startLocalHost(restart: true);
                        toasts.ok(l10n.t('本机被控端已重新同步', 'Local host re-synced'));
                      } else {
                        final detail = await store.activateFullHost();
                        toasts.ok(
                          detail.isNotEmpty
                              ? detail
                              : l10n.t('已启用完整被控能力', 'Local host enabled'),
                        );
                      }
                    } catch (e) {
                      toasts.err(e.toString());
                    }
                  },
                ),
                NdButton(
                  label: l10n.t('密码与设置', 'Password & Settings'),
                  icon: NdIconData.lock,
                  variant: NdButtonVariant.secondary,
                  size: NdButtonSize.small,
                  onPressed: () => store.selectDestination(
                    NdDestination.settings,
                    settingsTab: NdSettingsTab.host,
                  ),
                ),
              ],
            ),
          ),
          LayoutBuilder(
            builder: (context, constraints) {
              final cols = constraints.maxWidth >= 640 ? 3 : 1;
              final items = <Widget>[
                _SummaryStatBox(
                  label: l10n.t('组网虚拟 IP', 'Mesh Virtual IP'),
                  value: acc.virtualIp.isNotEmpty ? acc.virtualIp : '—',
                  mono: true,
                  statusDot: acc.loggedIn && acc.daemonRunning
                      ? NdStatusKind.online
                      : NdStatusKind.checking,
                  subtext: acc.loggedIn
                      ? (acc.daemonRunning
                          ? l10n.t('组网守护运行中', 'Mesh daemon active')
                          : l10n.t('组网待连接', 'Mesh standby'))
                      : l10n.t('未登录云端账号', 'Not signed in'),
                ),
                _SummaryStatBox(
                  label: l10n.t('远程桌面被控', 'Remote Desktop Host'),
                  value: lh.running ? l10n.running : l10n.stopped,
                  statusDot: lh.running
                      ? NdStatusKind.online
                      : NdStatusKind.warning,
                  subtext: lh.running
                      ? 'Port ${lh.port} · ${lh.encoder.toUpperCase()}'
                      : l10n.t('点击「启用本机被控」即可一键开启', 'Click Enable Host to start'),
                ),
                _SummaryStatBox(
                  label: l10n.t('已授权设备 / SSH', 'Paired Clients / SSH'),
                  value:
                      '${lh.pairedClientsCount} ${l10n.t('台设备', 'clients')}',
                  statusDot: lh.sshRunning
                      ? NdStatusKind.online
                      : NdStatusKind.checking,
                  subtext: lh.sshRunning
                      ? l10n.t('SSH 服务运行中', 'SSH service running')
                      : l10n.t('SSH 服务未运行', 'SSH service inactive'),
                ),
              ];

              if (cols == 1) {
                return Column(
                  children: [
                    for (var i = 0; i < items.length; i++) ...[
                      if (i > 0) const SizedBox(height: 8),
                      items[i],
                    ],
                  ],
                );
              }
              return Row(
                children: [
                  for (var i = 0; i < items.length; i++) ...[
                    if (i > 0) const SizedBox(width: 10),
                    Expanded(child: items[i]),
                  ],
                ],
              );
            },
          ),
        ],
      ),
    );
  }
}

class _SummaryStatBox extends StatelessWidget {
  const _SummaryStatBox({
    required this.label,
    required this.value,
    required this.subtext,
    this.statusDot,
    this.mono = false,
  });

  final String label;
  final String value;
  final String subtext;
  final NdStatusKind? statusDot;
  final bool mono;

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    return Container(
      padding: const EdgeInsets.all(11),
      decoration: BoxDecoration(
        color: p.segmentedBg,
        borderRadius: NdRadii.controlBorder,
        border: Border.all(color: p.divider, width: 1),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              if (statusDot != null) ...[
                NdStatusDot(status: statusDot!, size: 7),
                const SizedBox(width: 6),
              ],
              Expanded(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: NdTextStyles.ui(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w500,
                    color: p.textSecondary,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            value,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: mono
                ? NdTextStyles.mono(
                    fontSize: 15,
                    fontWeight: FontWeight.w600,
                    color: p.textPrimary,
                  )
                : NdTextStyles.ui(
                    fontSize: 15,
                    fontWeight: FontWeight.w600,
                    color: p.textPrimary,
                  ),
          ),
          const SizedBox(height: 3),
          Text(
            subtext,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: NdTextStyles.ui(
              fontSize: 11,
              color: p.textTertiary,
            ),
          ),
        ],
      ),
    );
  }
}

class _MobilePeerSummaryCard extends StatelessWidget {
  const _MobilePeerSummaryCard({
    required this.host,
    required this.probe,
    required this.caps,
    required this.l10n,
  });

  final HostConfig host;
  final HostProbe? probe;
  final HostCapabilities caps;
  final NdL10n l10n;

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    final online = probe?.online ?? false;
    return NdCard(
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            width: 38,
            height: 38,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: p.cloud.withValues(alpha: p.isDark ? 0.18 : 0.12),
              borderRadius: NdRadii.controlBorder,
              border: Border.all(
                color: p.cloud.withValues(alpha: p.isDark ? 0.36 : 0.28),
                width: 1,
              ),
            ),
            child: NdIcon(NdIconData.phone, size: 18, color: p.cloudText),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Text(
                      l10n.t('移动组网设备', 'Mobile Mesh Peer'),
                      style: NdTextStyles.ui(
                        fontSize: 13.5,
                        fontWeight: FontWeight.w600,
                        color: p.textPrimary,
                      ),
                    ),
                    const SizedBox(width: 8),
                    if (caps.platformLabel.isNotEmpty)
                      NdBadge(
                        label: caps.platformLabel,
                        tone: NdBadgeTone.cloud,
                        compact: true,
                      ),
                    const SizedBox(width: 6),
                    NdBadge(
                      label: online ? l10n.online : l10n.offline,
                      tone: online ? NdBadgeTone.online : NdBadgeTone.neutral,
                      compact: true,
                    ),
                  ],
                ),
                const SizedBox(height: 5),
                Text(
                  l10n.t(
                    '移动端节点已加入同一加密组网，可主动从手机/平板连接你的桌面设备；桌面端对移动节点仅展示只读状态信息。',
                    'This mobile device is connected to your encrypted mesh and can stream from your desktop hosts. Desktop inspection is read-only.',
                  ),
                  style: NdTextStyles.ui(
                    fontSize: 12.5,
                    color: p.textSecondary,
                    height: 1.45,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _CapabilitySummaryCard extends StatelessWidget {
  const _CapabilitySummaryCard({
    required this.host,
    required this.probe,
    required this.caps,
    required this.l10n,
  });

  final HostConfig host;
  final HostProbe? probe;
  final HostCapabilities caps;
  final NdL10n l10n;

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    final online = probe?.online ?? false;
    final sunshineReady = probe?.sunshineReachable ?? false;
    final lastError = probe?.lastError ?? '';

    return NdCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          NdSectionHeader(
            leading: NdIcon(
              online ? NdIconData.info : NdIconData.warning,
              size: 15,
              color: online ? p.accent : p.warning,
            ),
            title: online
                ? l10n.t('设备在线能力摘要', 'Online Capability Summary')
                : l10n.t('设备当前离线', 'Device Currently Offline'),
            detail: probe?.routeBadge.isNotEmpty == true
                ? probe!.routeBadge
                : null,
          ),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              if (caps.supportsRemoteDesktop)
                NdBadge(
                  label: sunshineReady
                      ? '${l10n.remoteDesktop} · ${l10n.readyPill}'
                      : '${l10n.remoteDesktop} · ${l10n.sunshineOffline}',
                  icon: NdIconData.desktop,
                  tone:
                      sunshineReady ? NdBadgeTone.online : NdBadgeTone.neutral,
                ),
              NdBadge(
                label: caps.sshReachable
                    ? 'SSH · ${l10n.readyPill}'
                    : (caps.supportsSsh
                        ? 'SSH · ${l10n.offline}'
                        : 'SSH · ${l10n.t('未开启', 'Disabled')}'),
                icon: NdIconData.terminal,
                tone: caps.sshReachable
                    ? NdBadgeTone.ssh
                    : NdBadgeTone.neutral,
              ),
              if (caps.supportsFileTransfer)
                NdBadge(
                  label: '${l10n.fileTransfer} · ${l10n.readyPill}',
                  icon: NdIconData.transfer,
                  tone: NdBadgeTone.cloud,
                ),
              if (probe?.meshReachable ?? false)
                NdBadge(
                  label: l10n.t('Mesh 直通可达', 'Mesh Reachable'),
                  icon: NdIconData.network,
                  tone: NdBadgeTone.accent,
                ),
            ],
          ),
          const SizedBox(height: 10),
          Text(
            online
                ? (caps.supportsSsh
                    ? l10n.noMetrics
                    : l10n.t(
                        '该节点当前通过远程桌面协议就绪，使用顶部操作栏即可一键连接桌面、无线副屏或传输文件。',
                        'This host is ready for remote desktop. Use the top launchpad bar to connect, open a side display, or transfer files.',
                      ))
                : (lastError.isNotEmpty
                    ? lastError
                    : l10n.t(
                        '暂时无法探测到该主机，请确认目标设备已开机并联网，或使用顶部「唤醒」按钮尝试 Wake-on-LAN。',
                        'Host is currently unreachable. Ensure it is powered on or try the Wake button in the header.',
                      )),
            style: NdTextStyles.ui(
              fontSize: 12.5,
              color: p.textSecondary,
              height: 1.45,
            ),
          ),
        ],
      ),
    );
  }
}

class _ResourceGrid extends StatelessWidget {
  const _ResourceGrid({
    required this.metrics,
    required this.l10n,
  });

  final HostMetrics metrics;
  final NdL10n l10n;

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    final memDetail = metrics.swapTotalMb > 0
        ? '${_fmtMb(metrics.memUsedMb)} / ${_fmtMb(metrics.memTotalMb)} · ${l10n.swap} ${_fmtMb(metrics.swapUsedMb)}'
        : '${_fmtMb(metrics.memUsedMb)} / ${_fmtMb(metrics.memTotalMb)}';

    final cards = <Widget>[
      _MetricCard(
        icon: NdIconData.cpu,
        label: l10n.cpu,
        value: '${metrics.cpuPct.toStringAsFixed(1)}%',
        detail: metrics.cpuCores > 0
            ? '${metrics.cpuCores} ${l10n.t('核', 'cores')}${metrics.cpuModel.isNotEmpty ? ' · ${metrics.cpuModel}' : ''}'
            : metrics.cpuModel,
        fraction: metrics.cpuFraction,
        color: p.cpu,
      ),
      _MetricCard(
        icon: NdIconData.memory,
        label: l10n.memory,
        value: '${(metrics.memFraction * 100).round()}%',
        detail: memDetail,
        fraction: metrics.memFraction,
        color: p.memory,
      ),
      _MetricCard(
        icon: NdIconData.drive,
        label: '${l10n.disk} (/)',
        value: '${(metrics.diskFraction * 100).round()}%',
        detail:
            '${metrics.diskUsedGb.toStringAsFixed(1)} / ${metrics.diskTotalGb.toStringAsFixed(0)} GB',
        fraction: metrics.diskFraction,
        color: p.disk,
      ),
      _MetricCard(
        icon: NdIconData.gauge,
        label: l10n.load,
        value: metrics.load1m.toStringAsFixed(2),
        detail:
            '5m ${metrics.load5m.toStringAsFixed(2)} · 15m ${metrics.load15m.toStringAsFixed(2)}',
        fraction: metrics.loadFraction,
        color: p.load,
      ),
    ];

    return LayoutBuilder(
      builder: (context, constraints) {
        final w = constraints.maxWidth;
        if (w >= 720) {
          return Row(
            children: [
              for (var i = 0; i < cards.length; i++) ...[
                if (i > 0) const SizedBox(width: 10),
                Expanded(child: cards[i]),
              ],
            ],
          );
        }
        return Column(
          children: [
            Row(
              children: [
                Expanded(child: cards[0]),
                const SizedBox(width: 10),
                Expanded(child: cards[1]),
              ],
            ),
            const SizedBox(height: 10),
            Row(
              children: [
                Expanded(child: cards[2]),
                const SizedBox(width: 10),
                Expanded(child: cards[3]),
              ],
            ),
          ],
        );
      },
    );
  }
}

class _MetricCard extends StatelessWidget {
  const _MetricCard({
    required this.icon,
    required this.label,
    required this.value,
    required this.detail,
    required this.fraction,
    required this.color,
  });

  final NdIconData icon;
  final String label;
  final String value;
  final String detail;
  final double fraction;
  final Color color;

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    final resolvedColor = p.severityColor(fraction, color);

    return NdCard(
      padding: const EdgeInsets.all(12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              NdIcon(icon, size: 13, color: resolvedColor),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: NdTextStyles.ui(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w500,
                    color: p.textSecondary,
                  ),
                ),
              ),
              Text(
                value,
                style: NdTextStyles.mono(
                  fontSize: 14.5,
                  fontWeight: FontWeight.w700,
                  color: p.textPrimary,
                ),
              ),
            ],
          ),
          const SizedBox(height: 9),
          NdMeterBar(fraction: fraction, baseColor: color, height: 5.5),
          const SizedBox(height: 7),
          Text(
            detail.isNotEmpty ? detail : '—',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: NdTextStyles.mono(
              fontSize: 10.5,
              fontWeight: FontWeight.w400,
              color: p.textTertiary,
            ),
          ),
        ],
      ),
    );
  }
}

class _GpuAcceleratorsCard extends StatelessWidget {
  const _GpuAcceleratorsCard({
    required this.gpus,
    required this.l10n,
  });

  final List<GpuMetric> gpus;
  final NdL10n l10n;

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    return NdCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          NdSectionHeader(
            leading: NdIcon(NdIconData.cpu, size: 15, color: p.accent),
            title: l10n.gpuSection,
            detail: '${gpus.length}',
          ),
          for (var i = 0; i < gpus.length; i++) ...[
            if (i > 0) ...[
              const SizedBox(height: 10),
              Divider(height: 1, thickness: 1, color: p.divider),
              const SizedBox(height: 10),
            ],
            _GpuRow(gpu: gpus[i]),
          ],
        ],
      ),
    );
  }
}

class _GpuRow extends StatelessWidget {
  const _GpuRow({required this.gpu});

  final GpuMetric gpu;

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    final brandColor = gpu.isAmd ? p.amdGpu : p.accent;
    final vramText = gpu.memoryTotalMb > 0
        ? '${_fmtMb(gpu.memoryUsedMb)} / ${_fmtMb(gpu.memoryTotalMb)}'
        : '—';

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            NdBadge(
              label: 'GPU ${gpu.index}',
              color: brandColor,
              compact: true,
              mono: true,
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                gpu.name.isNotEmpty ? gpu.name : 'Accelerator #${gpu.index}',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: NdTextStyles.ui(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w600,
                  color: p.textPrimary,
                ),
              ),
            ),
            const SizedBox(width: 8),
            if (gpu.temperatureC != null) ...[
              Text(
                '${gpu.temperatureC!.round()}°C',
                style: NdTextStyles.mono(
                  fontSize: 11,
                  color: gpu.temperatureC! >= 90
                      ? p.critical
                      : (gpu.temperatureC! >= 82 ? p.warning : p.textSecondary),
                ),
              ),
              const SizedBox(width: 10),
            ],
            if (gpu.powerWatts != null) ...[
              Text(
                '${gpu.powerWatts!.round()}W',
                style: NdTextStyles.mono(
                  fontSize: 11,
                  color: p.textSecondary,
                ),
              ),
              const SizedBox(width: 10),
            ],
            if (gpu.utilizationPct > 0 || gpu.temperatureC != null || gpu.powerWatts != null)
              NdBadge(
                label: '${gpu.utilizationPct.round()}%',
                color: p.severityColor(gpu.utilFraction, brandColor),
                compact: true,
                mono: true,
              )
            else
              NdBadge(
                label: '—',
                tone: NdBadgeTone.neutral,
                compact: true,
                mono: true,
              ),
          ],
        ),
        const SizedBox(height: 7),
        Row(
          children: [
            Expanded(
              child: NdMeterBar(
                fraction: gpu.vramFraction,
                baseColor: brandColor,
                height: 5.5,
              ),
            ),
            const SizedBox(width: 10),
            Text(
              'VRAM $vramText',
              style: NdTextStyles.mono(
                fontSize: 11,
                color: p.textSecondary,
              ),
            ),
          ],
        ),
      ],
    );
  }
}

class _SlurmClusterCard extends StatefulWidget {
  const _SlurmClusterCard({
    required this.nodes,
    required this.l10n,
  });

  final List<SlurmNode> nodes;
  final NdL10n l10n;

  @override
  State<_SlurmClusterCard> createState() => _SlurmClusterCardState();
}

class _SlurmClusterCardState extends State<_SlurmClusterCard> {
  String _filter = 'all'; // 'idle' | 'mix' | 'alloc' | 'all'

  bool _matches(SlurmNode n, String filter) {
    final s = n.state.toLowerCase();
    return switch (filter) {
      'idle' => s.contains('idle'),
      'mix' => s.contains('mix'),
      'alloc' => s.contains('alloc'),
      _ => true,
    };
  }

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    final l10n = widget.l10n;
    final idleCount = widget.nodes.where((n) => _matches(n, 'idle')).length;
    final mixCount = widget.nodes.where((n) => _matches(n, 'mix')).length;
    final allocCount = widget.nodes.where((n) => _matches(n, 'alloc')).length;
    final visible = widget.nodes.where((n) => _matches(n, _filter)).toList();

    return NdCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          NdSectionHeader(
            leading: NdIcon(NdIconData.cluster, size: 15, color: p.accent),
            title: l10n.slurmSection,
            detail: '${visible.length}/${widget.nodes.length}',
            trailing: NdSegmentedBar<String>(
              compact: true,
              selected: _filter,
              onChanged: (v) => setState(() => _filter = v),
              items: <NdSegmentItem<String>>[
                NdSegmentItem<String>(
                  value: 'idle',
                  label: 'Idle',
                  count: idleCount,
                ),
                NdSegmentItem<String>(
                  value: 'mix',
                  label: 'Mix',
                  count: mixCount,
                ),
                NdSegmentItem<String>(
                  value: 'alloc',
                  label: 'Alloc',
                  count: allocCount,
                ),
                NdSegmentItem<String>(
                  value: 'all',
                  label: l10n.filterAll,
                  count: widget.nodes.length,
                ),
              ],
            ),
          ),
          if (visible.isEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 12),
              child: Center(
                child: Text(
                  l10n.t('当前筛选下无 Slurm 节点', 'No Slurm nodes match this filter'),
                  style: NdTextStyles.ui(fontSize: 12, color: p.textTertiary),
                ),
              ),
            )
          else ...[
            _TableHeaderRow(
              columns: <(String, int, TextAlign)>[
                (l10n.t('节点', 'Node'), 3, TextAlign.left),
                (l10n.t('分区', 'Partition'), 2, TextAlign.left),
                (l10n.t('状态', 'State'), 2, TextAlign.left),
                ('CPUs', 2, TextAlign.right),
                (l10n.memory, 2, TextAlign.right),
                ('GRES', 3, TextAlign.right),
              ],
            ),
            for (final n in visible) ...[
              Divider(height: 1, thickness: 1, color: p.divider),
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 6, horizontal: 4),
                child: Row(
                  children: [
                    Expanded(
                      flex: 3,
                      child: Text(
                        n.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: NdTextStyles.mono(
                          fontSize: 11.5,
                          fontWeight: FontWeight.w600,
                          color: p.textPrimary,
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      flex: 2,
                      child: Text(
                        n.partition.isNotEmpty ? n.partition : '—',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: NdTextStyles.ui(
                          fontSize: 11.5,
                          color: p.textSecondary,
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      flex: 2,
                      child: Align(
                        alignment: Alignment.centerLeft,
                        child: NdBadge(
                          label: n.state.isNotEmpty ? n.state : '—',
                          tone: _slurmStateTone(n.state),
                          compact: true,
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      flex: 2,
                      child: Text(
                        '${n.cpusAlloc}/${n.cpusTotal}',
                        textAlign: TextAlign.right,
                        style: NdTextStyles.mono(
                          fontSize: 11.5,
                          color: p.textPrimary,
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      flex: 2,
                      child: Text(
                        n.memoryMb > 0 ? _fmtMb(n.memoryMb.toDouble()) : '—',
                        textAlign: TextAlign.right,
                        style: NdTextStyles.mono(
                          fontSize: 11.5,
                          color: p.textSecondary,
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      flex: 3,
                      child: Text(
                        n.gres.isNotEmpty ? n.gres : '—',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        textAlign: TextAlign.right,
                        style: NdTextStyles.mono(
                          fontSize: 11,
                          color: p.textSecondary,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ],
        ],
      ),
    );
  }

  NdBadgeTone _slurmStateTone(String state) {
    final s = state.toLowerCase();
    if (s.contains('idle')) return NdBadgeTone.online;
    if (s.contains('mix')) return NdBadgeTone.warning;
    if (s.contains('alloc')) return NdBadgeTone.cloud;
    if (s.contains('down') || s.contains('drain')) return NdBadgeTone.critical;
    return NdBadgeTone.neutral;
  }
}

class _TopProcessesCard extends StatelessWidget {
  const _TopProcessesCard({
    required this.processes,
    required this.l10n,
  });

  final List<TopProcess> processes;
  final NdL10n l10n;

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    return NdCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          NdSectionHeader(
            leading: NdIcon(NdIconData.terminal, size: 15, color: p.accent),
            title: l10n.procSection,
            detail: l10n.sortedByCpu,
          ),
          _TableHeaderRow(
            columns: <(String, int, TextAlign)>[
              ('PID', 2, TextAlign.left),
              (l10n.t('用户', 'User'), 2, TextAlign.left),
              ('CPU %', 2, TextAlign.right),
              ('MEM %', 2, TextAlign.right),
              (l10n.t('命令', 'Command'), 6, TextAlign.left),
            ],
          ),
          for (final proc in processes) ...[
            Divider(height: 1, thickness: 1, color: p.divider),
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 6, horizontal: 4),
              child: Row(
                children: [
                  Expanded(
                    flex: 2,
                    child: Text(
                      '${proc.pid}',
                      style: NdTextStyles.mono(
                        fontSize: 11.5,
                        color: p.textSecondary,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    flex: 2,
                    child: Text(
                      proc.user.isNotEmpty ? proc.user : '—',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: NdTextStyles.ui(
                        fontSize: 11.5,
                        color: p.textSecondary,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    flex: 2,
                    child: Text(
                      '${proc.cpuPct.toStringAsFixed(1)}%',
                      textAlign: TextAlign.right,
                      style: NdTextStyles.mono(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w600,
                        color: proc.cpuPct >= 95
                            ? p.critical
                            : (proc.cpuPct >= 80 ? p.warning : p.textPrimary),
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    flex: 2,
                    child: Padding(
                      padding: const EdgeInsets.only(right: 12),
                      child: Text(
                        '${proc.memPct.toStringAsFixed(1)}%',
                        textAlign: TextAlign.right,
                        style: NdTextStyles.mono(
                          fontSize: 11.5,
                          color: p.textSecondary,
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    flex: 6,
                    child: Text(
                      proc.command,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: NdTextStyles.mono(
                        fontSize: 11,
                        fontWeight: FontWeight.w400,
                        color: p.textPrimary,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class _TableHeaderRow extends StatelessWidget {
  const _TableHeaderRow({required this.columns});

  final List<(String, int, TextAlign)> columns;

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    return Padding(
      padding: const EdgeInsets.fromLTRB(4, 2, 4, 6),
      child: Row(
        children: [
          for (var i = 0; i < columns.length; i++) ...[
            Expanded(
              flex: columns[i].$2,
              child: Padding(
                padding: EdgeInsets.only(
                  right: (columns[i].$3 == TextAlign.right &&
                          i + 1 < columns.length &&
                          columns[i + 1].$3 == TextAlign.left)
                      ? 12
                      : 0,
                ),
                child: Text(
                  columns[i].$1,
                  textAlign: columns[i].$3,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: NdTextStyles.ui(
                    fontSize: 11,
                    fontWeight: FontWeight.w600,
                    color: p.textTertiary,
                  ),
                ),
              ),
            ),
            if (i + 1 < columns.length) const SizedBox(width: 8),
          ],
        ],
      ),
    );
  }
}

class _InfoPanelsRow extends StatelessWidget {
  const _InfoPanelsRow({
    required this.store,
    required this.host,
    required this.probe,
    required this.caps,
    required this.state,
    required this.l10n,
    required this.toasts,
  });

  final NdAppStore store;
  final HostConfig host;
  final HostProbe? probe;
  final HostCapabilities caps;
  final EngineState state;
  final NdL10n l10n;
  final NdToastController toasts;

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    final m = probe?.metrics;

    final connRows = <(String, String, bool)>[
      (
        l10n.t('来源', 'Source'),
        host.isCloud
            ? l10n.cloudBadge
            : (host.isLan
                ? l10n.t('局域网配对', 'LAN Paired')
                : l10n.t('本地 SSH', 'Local SSH')),
        false,
      ),
      if ((probe?.activeAddress ?? '').isNotEmpty)
        (l10n.t('当前路由地址', 'Active Address'), probe!.activeAddress, true),
      if (host.virtualIp.isNotEmpty)
        (l10n.t('虚拟 IP', 'Virtual IP'), host.virtualIp, true),
      if (host.lanIp.isNotEmpty) (l10n.t('局域网 IP', 'LAN IP'), host.lanIp, true),
      if (host.hostname.isNotEmpty &&
          host.hostname != host.virtualIp &&
          host.hostname != host.lanIp)
        (l10n.t('主机地址', 'Hostname'), host.hostname, true),
      if (!caps.isSelf && !caps.isMobile && caps.supportsSsh)
        (
          'SSH',
          '${host.sshUser.isNotEmpty ? '${host.sshUser}@' : ''}${host.primaryAddress}:${host.sshPort}',
          true,
        ),
      if (host.proxyJump.isNotEmpty) ('ProxyJump', host.proxyJump, true),
      if (caps.supportsRemoteDesktop)
        (
          l10n.t('远程桌面端口', 'Stream Port'),
          'HTTP ${host.httpPort} / HTTPS ${host.httpsPort}',
          true,
        ),
    ];

    final sysRows = <(String, String, bool)>[
      (
        l10n.t('操作系统', 'OS'),
        (m != null && m.osName.isNotEmpty)
            ? m.osName
            : (caps.platformLabel.isNotEmpty ? caps.platformLabel : '—'),
        false,
      ),
      if (m != null && m.kernel.isNotEmpty)
        (l10n.t('内核', 'Kernel'), m.kernel, true),
      if (m != null && m.arch.isNotEmpty)
        (l10n.t('架构', 'Architecture'), m.arch, true),
      if (m != null && m.cpuModel.isNotEmpty) ('CPU', m.cpuModel, false),
      if (m != null && m.uptimeText.isNotEmpty)
        (l10n.t('运行时间', 'Uptime'), m.uptimeText, false),
      if (host.deviceId.isNotEmpty)
        (l10n.t('设备 ID', 'Device ID'), host.deviceId, true),
      if (host.macAddresses.isNotEmpty)
        ('MAC', host.macAddresses.first, true),
      if (!caps.isSelf && !caps.isMobile)
        (
          l10n.t('NodeDeck 版本', 'NodeDeck Version'),
          (probe?.displayAgentVersion.isNotEmpty ?? false)
              ? probe!.displayAgentVersion
              : '—',
          true,
        ),
    ];

    final connCard = NdCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          NdSectionHeader(
            leading: NdIcon(NdIconData.network, size: 15, color: p.accent),
            title: l10n.connInfo,
          ),
          for (var i = 0; i < connRows.length; i++) ...[
            if (i > 0) Divider(height: 1, thickness: 1, color: p.divider),
            _KeyValueRow(
              label: connRows[i].$1,
              value: connRows[i].$2,
              mono: connRows[i].$3,
              onCopy: connRows[i].$3
                  ? () async {
                      await Clipboard.setData(
                        ClipboardData(text: connRows[i].$2),
                      );
                      toasts.ok('${l10n.copied}: ${connRows[i].$2}');
                    }
                  : null,
            ),
          ],
        ],
      ),
    );

    final sysCard = NdCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          NdSectionHeader(
            leading: NdIcon(NdIconData.info, size: 15, color: p.accent),
            title: l10n.sysInfo,
            trailing: (!caps.isSelf && !caps.isMobile && (probe?.online ?? false))
                ? NdButton(
                    key: const ValueKey<String>('overview_remote_update_btn'),
                    label: l10n.t('检查/远程更新', 'Remote Update'),
                    icon: NdIconData.downloadCircle,
                    variant: NdButtonVariant.secondary,
                    size: NdButtonSize.small,
                    onPressed: () => showRemoteHostUpdateDialog(
                      context,
                      store: store,
                      toasts: toasts,
                      host: host,
                    ),
                  )
                : null,
          ),
          for (var i = 0; i < sysRows.length; i++) ...[
            if (i > 0) Divider(height: 1, thickness: 1, color: p.divider),
            _KeyValueRow(
              label: sysRows[i].$1,
              value: sysRows[i].$2,
              mono: sysRows[i].$3,
            ),
          ],
        ],
      ),
    );

    return LayoutBuilder(
      builder: (context, constraints) {
        if (constraints.maxWidth >= 640) {
          return Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(child: connCard),
              const SizedBox(width: 12),
              Expanded(child: sysCard),
            ],
          );
        }
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            connCard,
            const SizedBox(height: 12),
            sysCard,
          ],
        );
      },
    );
  }
}

class _KeyValueRow extends StatelessWidget {
  const _KeyValueRow({
    required this.label,
    required this.value,
    this.mono = false,
    this.onCopy,
  });

  final String label;
  final String value;
  final bool mono;
  final VoidCallback? onCopy;

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 7),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          SizedBox(
            width: 108,
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: NdTextStyles.ui(
                fontSize: 12,
                color: p.textSecondary,
              ),
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              value,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              textAlign: TextAlign.right,
              style: mono
                  ? NdTextStyles.mono(
                      fontSize: 11.5,
                      color: p.textPrimary,
                    )
                  : NdTextStyles.ui(
                      fontSize: 12,
                      fontWeight: FontWeight.w500,
                      color: p.textPrimary,
                    ),
            ),
          ),
          if (onCopy != null) ...[
            const SizedBox(width: 4),
            NdButton(
              icon: NdIconData.copy,
              variant: NdButtonVariant.iconOnly,
              size: NdButtonSize.small,
              onPressed: onCopy,
            ),
          ],
        ],
      ),
    );
  }
}

String _fmtMb(double mb) {
  if (mb >= 1024) {
    return '${(mb / 1024.0).toStringAsFixed(1)} GB';
  }
  return '${mb.round()} MB';
}
