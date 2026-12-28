import 'dart:io' show Platform;

import 'package:flutter/foundation.dart' show kIsWeb;
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:nodedeck_client/nodedeck_client.dart';
import 'package:nodedeck_ui/nodedeck_ui.dart';

import '../mobile_controls/key_layout_editor_view.dart';
import '../mobile_controls/virtual_key_models.dart';

/// Desktop & Network tab inside [HostDetailView]:
/// - Stream Settings card (strict zero-duplicate buttons: never repeats
///   `host.alias` and never duplicates primary Remote Desktop / Side Display
///   launch buttons from the Hero Bar)
/// - Port Forwards card (when `caps.supportsSsh`).
class RemoteNetworkTab extends StatelessWidget {
  const RemoteNetworkTab({
    super.key,
    required this.store,
    required this.toasts,
    required this.host,
    required this.probe,
    required this.caps,
    required this.onPairPin,
    required this.onAddForward,
    required this.onOpenEncoderSettings,
    this.onStartStream,
  });

  final NdAppStore store;
  final NdToastController toasts;
  final HostConfig host;
  final HostProbe? probe;
  final HostCapabilities caps;
  final void Function(HostConfig host) onPairPin;
  final VoidCallback onAddForward;
  final void Function(HostConfig host) onOpenEncoderSettings;
  final Future<void> Function(
    HostConfig host, {
    bool secondaryDisplay,
    String? placement,
  })? onStartStream;

  @override
  Widget build(BuildContext context) {
    final l10n = store.l10n;
    final forwards = store.forwardsForHost(host.id);
    final hostPlat = store.engineState.hostPlatform.toLowerCase();
    final isMobileClient = (!kIsWeb && (Platform.isAndroid || Platform.isIOS)) ||
        hostPlat == 'android' ||
        hostPlat == 'ios';
    final showPortForwards = caps.supportsSsh && !isMobileClient;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (caps.supportsRemoteDesktop) ...[
          _StreamSettingsCard(
            store: store,
            toasts: toasts,
            host: host,
            probe: probe,
            caps: caps,
            l10n: l10n,
            isMobileClient: isMobileClient,
            onPairPin: onPairPin,
            onOpenEncoderSettings: onOpenEncoderSettings,
            onStartStream: onStartStream,
          ),
          if (showPortForwards) const SizedBox(height: 14),
        ],
        if (showPortForwards)
          _PortForwardsCard(
            store: store,
            toasts: toasts,
            forwards: forwards,
            l10n: l10n,
            onAddForward: onAddForward,
          ),
      ],
    );
  }
}

class _StreamSettingsCard extends StatelessWidget {
  const _StreamSettingsCard({
    required this.store,
    required this.toasts,
    required this.host,
    required this.probe,
    required this.caps,
    required this.l10n,
    required this.isMobileClient,
    required this.onPairPin,
    required this.onOpenEncoderSettings,
    this.onStartStream,
  });

  final NdAppStore store;
  final NdToastController toasts;
  final HostConfig host;
  final HostProbe? probe;
  final HostCapabilities caps;
  final NdL10n l10n;
  final bool isMobileClient;
  final void Function(HostConfig host) onPairPin;
  final void Function(HostConfig host) onOpenEncoderSettings;
  final Future<void> Function(
    HostConfig host, {
    bool secondaryDisplay,
    String? placement,
  })? onStartStream;

  Future<void> _updatePrefs({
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
  }) async {
    try {
      await store.updateHostPrefs(
        host.id,
        resolution: resolution,
        fps: fps,
        codec: codec,
        hwaccel: hwaccel,
        autoBitrate: autoBitrate,
        customBitrateKbps: customBitrateKbps,
        clipboardSync: clipboardSync,
        privacyScreen: privacyScreen,
        virtualDisplay: virtualDisplay,
        matchClientAspect: matchClientAspect,
        extendPlacement: extendPlacement,
      );
    } catch (e) {
      toasts.err(e.toString());
    }
  }

  Future<void> _startWithPrivacyOption(String action) async {
    try {
      switch (action) {
        case 'privacy_connect':
          if (!host.privacyScreen) {
            await store.updateHostPrefs(host.id, privacyScreen: true);
          }
          final freshPrivacyHost = store.engineState.hosts
                  .where((h) => h.id == host.id)
                  .firstOrNull ??
              host.copyWith(privacyScreen: true);
          if (onStartStream != null) {
            await onStartStream!(freshPrivacyHost);
          } else {
            final res = await store.startStream(host.id);
            if (res.message.isNotEmpty) toasts.ok(res.message);
          }
        case 'vd_connect':
          if (!host.virtualDisplay) {
            await store.updateHostPrefs(host.id, virtualDisplay: true);
          }
          final freshVdHost = store.engineState.hosts
                  .where((h) => h.id == host.id)
                  .firstOrNull ??
              host.copyWith(virtualDisplay: true);
          if (onStartStream != null) {
            await onStartStream!(freshVdHost);
          } else {
            final res = await store.startStream(host.id);
            if (res.message.isNotEmpty) toasts.ok(res.message);
          }
        case 'toggle_privacy':
          final next = !host.privacyScreen;
          final st = await store.toggleRemotePrivacy(host.id, next);
          toasts.ok(
            st.message.isNotEmpty
                ? st.message
                : (next
                    ? l10n.t('已开启远端隐私屏', 'Remote privacy screen enabled')
                    : l10n.t('已关闭远端隐私屏', 'Remote privacy screen disabled')),
          );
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

  Future<void> _handleOverflowAction(String action) async {
    switch (action) {
      case 'pair_pin':
        onPairPin(host);
      case 'web_ui':
        final addr = (probe != null && probe!.activeAddress.isNotEmpty)
            ? probe!.activeAddress
            : host.primaryAddress;
        if (addr.isEmpty) {
          toasts.err(l10n.t('设备地址为空', 'Host address is empty'));
          return;
        }
        // Sunshine Web UI listens on httpPort + 1 (e.g. 47990), whereas httpsPort (47984) is the Moonlight mTLS API.
        final webUiPort = (host.httpPort + 1).clamp(1, 65535);
        final targetUrl = 'https://$addr:$webUiPort';
        try {
          if (!kIsWeb && (Platform.isAndroid || Platform.isIOS)) {
            const ch = MethodChannel('com.nodedeck.app/platform');
            await ch.invokeMethod<void>('openUrl', <String, Object>{'url': targetUrl});
          } else {
            await store.openUrl(targetUrl);
          }
        } catch (e) {
          toasts.err(e.toString());
        }
      case 'lock_remote':
        try {
          final msg = await store.lockRemoteScreen(host.id);
          toasts.ok(msg.isNotEmpty ? msg : l10n.lockRemoteScreenTriggered);
        } catch (e) {
          toasts.err(e is EngineApiException ? e.message : e.toString());
        }
    }
  }

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    final normRes = _normalizeResolution(host.resolution);
    final normFps = _normalizeFps(host.fps);
    final normCodec = _normalizeCodec(host.codec);
    final normHwaccel = _normalizeHwaccel(host.hwaccel);
    final normPlacement = _normalizePlacement(host.extendPlacement);
    final showHostConfig = !isMobileClient && (caps.supportsSsh || caps.platform == 'linux');

    return NdCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // Header: Stream Settings + ONLY specialized non-duplicate actions
          NdSectionHeader(
            leading: NdIcon(NdIconData.sliders, size: 15, color: p.accent),
            title: l10n.t('串流设置', 'Stream Settings'),
            trailing: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (showHostConfig) ...[
                  NdButton(
                    label: l10n.t('主机配置', 'Host Config'),
                    icon: NdIconData.sliders,
                    variant: NdButtonVariant.secondary,
                    size: NdButtonSize.small,
                    onPressed: () => onOpenEncoderSettings(host),
                  ),
                  const SizedBox(width: 6),
                ],
                _OpaquePopupMenuTrigger<String>(
                  tooltip: l10n.t('隐私与虚拟屏选项', 'Privacy & Virtual Display'),
                  onSelected: _startWithPrivacyOption,
                  items: <PopupMenuEntry<String>>[
                    _menuEntry(
                      p,
                      'privacy_connect',
                      NdIconData.eyeOff,
                      l10n.t('隐私屏连接', 'Privacy Screen Connect'),
                    ),
                    _menuEntry(
                      p,
                      'vd_connect',
                      NdIconData.display2,
                      l10n.t('独立虚拟屏连接', 'Isolated Virtual Display Connect'),
                    ),
                    const PopupMenuDivider(height: 6),
                    _menuEntry(
                      p,
                      'toggle_privacy',
                      NdIconData.shield,
                      l10n.t('切换远端隐私屏', 'Toggle Remote Privacy'),
                    ),
                  ],
                  child: _MenuButtonPill(
                    icon: NdIconData.eyeOff,
                    label: l10n.t('隐私', 'Privacy'),
                  ),
                ),
                const SizedBox(width: 6),
                _OpaquePopupMenuTrigger<String>(
                  tooltip: l10n.t('更多操作', 'More Actions'),
                  onSelected: _handleOverflowAction,
                  items: <PopupMenuEntry<String>>[
                    _menuEntry(
                      p,
                      'pair_pin',
                      NdIconData.key,
                      l10n.pairWithPin,
                    ),
                    _menuEntry(
                      p,
                      'web_ui',
                      NdIconData.externalLink,
                      l10n.t('打开 Web UI', 'Open Web UI'),
                    ),
                    if ((probe?.online ?? false) && !caps.isSelf && !caps.isMobile) ...[
                      const PopupMenuDivider(height: 6),
                      _menuEntry(
                        p,
                        'lock_remote',
                        NdIconData.lock,
                        l10n.lockRemoteScreen,
                      ),
                    ],
                  ],
                  child: const _MenuIconSquare(icon: NdIconData.moreHorizontal),
                ),
              ],
            ),
          ),

          // Row 1: Resolution + FPS + Bitrate readout
          Wrap(
            spacing: 12,
            runSpacing: 10,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              _LabeledControl(
                label: l10n.resolution,
                child: NdSegmentedBar<String>(
                  compact: true,
                  selected: normRes,
                  onChanged: (v) => _updatePrefs(resolution: v),
                  items: <NdSegmentItem<String>>[
                    const NdSegmentItem<String>(value: '720p', label: '720p'),
                    const NdSegmentItem<String>(value: '1080p', label: '1080p'),
                    const NdSegmentItem<String>(value: '1440p', label: '1440p'),
                    const NdSegmentItem<String>(value: '4k', label: '4K'),
                    NdSegmentItem<String>(
                      value: 'native',
                      label: l10n.t('原生', 'Native'),
                    ),
                  ],
                ),
              ),
              _LabeledControl(
                label: l10n.refreshRate,
                child: NdSegmentedBar<int>(
                  compact: true,
                  selected: normFps,
                  onChanged: (v) => _updatePrefs(fps: v),
                  items: const <NdSegmentItem<int>>[
                    NdSegmentItem<int>(value: 30, label: '30'),
                    NdSegmentItem<int>(value: 60, label: '60'),
                    NdSegmentItem<int>(value: 120, label: '120'),
                    NdSegmentItem<int>(value: 144, label: '144'),
                    NdSegmentItem<int>(value: 165, label: '165Hz'),
                  ],
                ),
              ),
              Container(
                height: 27,
                padding: const EdgeInsets.symmetric(horizontal: 10),
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: p.accent.withValues(alpha: p.isDark ? 0.16 : 0.10),
                  borderRadius: NdRadii.controlBorder,
                  border: Border.all(
                    color: p.accent.withValues(alpha: 0.34),
                    width: 1,
                  ),
                ),
                child: Text(
                  '${host.effectiveBitrateMbps} Mbps',
                  style: NdTextStyles.mono(
                    fontSize: 12,
                    fontWeight: FontWeight.w700,
                    color: p.accent,
                  ),
                ),
              ),
            ],
          ),

          const SizedBox(height: 12),
          Divider(height: 1, thickness: 1, color: p.divider),
          const SizedBox(height: 12),

          // Row 2: Codec, HW Decode, Side Display Placement
          Wrap(
            spacing: 14,
            runSpacing: 10,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              _LabeledControl(
                label: l10n.codec,
                child: NdSegmentedBar<String>(
                  compact: true,
                  selected: normCodec,
                  onChanged: (v) => _updatePrefs(codec: v),
                  items: <NdSegmentItem<String>>[
                    NdSegmentItem<String>(value: 'auto', label: l10n.auto),
                    const NdSegmentItem<String>(value: 'hevc', label: 'HEVC'),
                    const NdSegmentItem<String>(value: 'h264', label: 'H.264'),
                    const NdSegmentItem<String>(value: 'av1', label: 'AV1'),
                  ],
                ),
              ),
              _LabeledControl(
                label: l10n.t('硬件解码', 'HW Decode'),
                child: NdSegmentedBar<String>(
                  compact: true,
                  selected: normHwaccel,
                  onChanged: (v) => _updatePrefs(hwaccel: v),
                  items: <NdSegmentItem<String>>[
                    NdSegmentItem<String>(value: 'auto', label: l10n.auto),
                    NdSegmentItem<String>(
                      value: 'hw',
                      label: l10n.t('硬解', 'HW'),
                    ),
                    NdSegmentItem<String>(
                      value: 'sw',
                      label: l10n.t('软解', 'SW'),
                    ),
                  ],
                ),
              ),
              _LabeledControl(
                label: l10n.extendPlacement,
                child: NdSegmentedBar<String>(
                  compact: true,
                  selected: normPlacement,
                  onChanged: (v) => _updatePrefs(extendPlacement: v),
                  items: <NdSegmentItem<String>>[
                    NdSegmentItem<String>(
                      value: 'left',
                      label: l10n.t('左', 'L'),
                    ),
                    NdSegmentItem<String>(
                      value: 'right',
                      label: l10n.t('右', 'R'),
                    ),
                    NdSegmentItem<String>(
                      value: 'top',
                      label: l10n.t('上', 'T'),
                    ),
                    NdSegmentItem<String>(
                      value: 'bottom',
                      label: l10n.t('下', 'B'),
                    ),
                  ],
                ),
              ),
            ],
          ),

          const SizedBox(height: 12),

          // Row 3: Preference Toggles + Custom Bitrate control
          Wrap(
            spacing: 8,
            runSpacing: 8,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              _PrefToggleChip(
                label: l10n.t('自动码率', 'Auto Bitrate'),
                value: host.autoBitrate,
                onChanged: (v) => _updatePrefs(autoBitrate: v),
              ),
              if (!host.autoBitrate)
                _CustomBitrateStepper(
                  mbps: (host.customBitrateKbps / 1000).round().clamp(4, 150),
                  onChanged: (mbps) =>
                      _updatePrefs(customBitrateKbps: mbps * 1000),
                ),
              _PrefToggleChip(
                label: l10n.clipboardSync,
                value: host.clipboardSync,
                onChanged: (v) => _updatePrefs(clipboardSync: v),
              ),
              _PrefToggleChip(
                label: l10n.privacyScreen,
                value: host.privacyScreen,
                onChanged: (v) => _updatePrefs(privacyScreen: v),
              ),
              _PrefToggleChip(
                label: l10n.virtualDisplay,
                value: host.virtualDisplay,
                onChanged: (v) => _updatePrefs(virtualDisplay: v),
              ),
              _PrefToggleChip(
                label: l10n.matchClientAspect,
                value: host.matchClientAspect,
                onChanged: (v) => _updatePrefs(matchClientAspect: v),
              ),
              NdButton(
                label: l10n.touchGameKeyLayout,
                icon: NdIconData.gamepad,
                variant: NdButtonVariant.secondary,
                size: NdButtonSize.small,
                onPressed: () async {
                  final initial = VirtualKeyLayoutRegistry.layoutForHost(host.id);
                  final saved = await openKeyLayoutEditor(
                    context,
                    initialLayout: initial,
                    l10n: l10n,
                    hostAlias: host.alias,
                    hostId: host.id,
                  );
                  if (saved != null) {
                    VirtualKeyLayoutRegistry.saveLayoutForHost(host.id, saved);
                    toasts.ok(l10n.keyLayoutSaved);
                  }
                },
              ),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                decoration: BoxDecoration(
                  color: context.nd.segmentedBg,
                  borderRadius: NdRadii.controlBorder,
                  border: Border.all(color: context.nd.divider),
                ),
                child: Text(
                  VirtualKeyLayoutRegistry.layoutForHost(host.id).name,
                  style: NdTextStyles.mono(
                    fontSize: 11,
                    color: context.nd.textSecondary,
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  PopupMenuItem<String> _menuEntry(
    NdPalette p,
    String value,
    NdIconData icon,
    String label,
  ) {
    return PopupMenuItem<String>(
      value: value,
      height: 32,
      padding: const EdgeInsets.symmetric(horizontal: 10),
      child: Row(
        children: [
          NdIcon(icon, size: 14, color: p.textSecondary),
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

  String _normalizeResolution(String raw) {
    final s = raw.trim().toLowerCase();
    return switch (s) {
      '720p' || '1080p' || '1440p' || '4k' || 'native' => s,
      _ => '1080p',
    };
  }

  int _normalizeFps(int raw) {
    return switch (raw) {
      30 || 60 || 120 || 144 || 165 => raw,
      _ => 60,
    };
  }

  String _normalizeCodec(String raw) {
    final s = raw.trim().toLowerCase();
    return switch (s) {
      'auto' || 'hevc' || 'h264' || 'av1' => s,
      _ => 'auto',
    };
  }

  String _normalizeHwaccel(String raw) {
    final s = raw.trim().toLowerCase();
    if (s == 'hw' || s == 'hardware' || s == 'dxva2' || s == 'vaapi' || s == 'videotoolbox') {
      return 'hw';
    }
    if (s == 'sw' || s == 'software' || s == 'off' || s == 'none') {
      return 'sw';
    }
    return 'auto';
  }

  String _normalizePlacement(String raw) {
    final s = raw.trim().toLowerCase();
    return switch (s) {
      'left' || 'right' || 'top' || 'bottom' => s,
      _ => 'right',
    };
  }
}

class _LabeledControl extends StatelessWidget {
  const _LabeledControl({
    required this.label,
    required this.child,
  });

  final String label;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            label,
            style: NdTextStyles.ui(
              fontSize: 12,
              fontWeight: FontWeight.w500,
              color: p.textSecondary,
            ),
          ),
          const SizedBox(width: 7),
          child,
        ],
      ),
    );
  }
}

class _PrefToggleChip extends StatefulWidget {
  const _PrefToggleChip({
    required this.label,
    required this.value,
    required this.onChanged,
  });

  final String label;
  final bool value;
  final ValueChanged<bool> onChanged;

  @override
  State<_PrefToggleChip> createState() => _PrefToggleChipState();
}

class _PrefToggleChipState extends State<_PrefToggleChip> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    final active = widget.value;
    final bg = active
        ? p.accent.withValues(alpha: p.isDark ? 0.16 : 0.10)
        : (_hovered ? p.cardHover : p.segmentedBg);
    final bd = active ? p.accent.withValues(alpha: 0.38) : p.border;

    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () => widget.onChanged(!active),
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 110),
          height: 28,
          padding: const EdgeInsets.symmetric(horizontal: 9),
          decoration: BoxDecoration(
            color: bg,
            borderRadius: NdRadii.controlBorder,
            border: Border.all(color: bd, width: 1),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 14,
                height: 14,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: active ? p.accent : Colors.transparent,
                  borderRadius: BorderRadius.circular(3.5),
                  border: Border.all(
                    color: active ? p.accent : p.textTertiary,
                    width: 1.3,
                  ),
                ),
                child: active
                    ? const NdIcon(
                        NdIconData.check,
                        size: 10,
                        color: Colors.white,
                        strokeWidth: 2.2,
                      )
                    : null,
              ),
              const SizedBox(width: 6),
              Text(
                widget.label,
                style: NdTextStyles.ui(
                  fontSize: 12,
                  fontWeight: active ? FontWeight.w600 : FontWeight.w500,
                  color: active ? p.textPrimary : p.textSecondary,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _CustomBitrateStepper extends StatelessWidget {
  const _CustomBitrateStepper({
    required this.mbps,
    required this.onChanged,
  });

  final int mbps;
  final ValueChanged<int> onChanged;

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    return Container(
      height: 28,
      padding: const EdgeInsets.symmetric(horizontal: 4),
      decoration: BoxDecoration(
        color: p.inputBg,
        borderRadius: NdRadii.controlBorder,
        border: Border.all(color: p.border, width: 1),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          NdButton(
            label: '-',
            variant: NdButtonVariant.ghost,
            size: NdButtonSize.small,
            onPressed: mbps > 4 ? () => onChanged((mbps - 5).clamp(4, 150)) : null,
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 6),
            child: Text(
              '$mbps Mbps',
              style: NdTextStyles.mono(
                fontSize: 11.5,
                fontWeight: FontWeight.w600,
                color: p.textPrimary,
              ),
            ),
          ),
          NdButton(
            label: '+',
            variant: NdButtonVariant.ghost,
            size: NdButtonSize.small,
            onPressed:
                mbps < 150 ? () => onChanged((mbps + 5).clamp(4, 150)) : null,
          ),
        ],
      ),
    );
  }
}

class _PortForwardsCard extends StatelessWidget {
  const _PortForwardsCard({
    required this.store,
    required this.toasts,
    required this.forwards,
    required this.l10n,
    required this.onAddForward,
  });

  final NdAppStore store;
  final NdToastController toasts;
  final List<PortForwardRule> forwards;
  final NdL10n l10n;
  final VoidCallback onAddForward;

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    return NdCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          NdSectionHeader(
            leading: NdIcon(NdIconData.link, size: 15, color: p.accent),
            title: l10n.portForwardsTitle,
            detail: forwards.isNotEmpty ? '${forwards.length}' : null,
            trailing: NdButton(
              label: l10n.addForward,
              icon: NdIconData.plus,
              variant: NdButtonVariant.secondary,
              size: NdButtonSize.small,
              onPressed: onAddForward,
            ),
          ),
          if (forwards.isEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 14),
              child: Center(
                child: Text(
                  l10n.t(
                    '暂无端口转发规则，点击「新增转发」映射 Jupyter、TensorBoard、Web 服务或 SOCKS5 代理。',
                    'No port forwards yet. Click Add Forward to expose Jupyter, TensorBoard, web apps, or a SOCKS5 proxy.',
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
            for (var i = 0; i < forwards.length; i++) ...[
              if (i > 0) Divider(height: 1, thickness: 1, color: p.divider),
              _PortForwardRow(
                rule: forwards[i],
                active: store.isForwardActive(forwards[i].id),
                store: store,
                toasts: toasts,
                l10n: l10n,
              ),
            ],
        ],
      ),
    );
  }
}

class _PortForwardRow extends StatelessWidget {
  const _PortForwardRow({
    required this.rule,
    required this.active,
    required this.store,
    required this.toasts,
    required this.l10n,
  });

  final PortForwardRule rule;
  final bool active;
  final NdAppStore store;
  final NdToastController toasts;
  final NdL10n l10n;

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    final dir = rule.direction.toLowerCase();
    final (String dirBadge, String mapping) = switch (dir) {
      'remote' => (
          'Remote',
          '${rule.remoteHost}:${rule.remotePort} -> 127.0.0.1:${rule.localPort}',
        ),
      'socks' => ('SOCKS5', '127.0.0.1:${rule.localPort}'),
      _ => (
          'Local',
          '127.0.0.1:${rule.localPort} -> ${rule.remoteHost}:${rule.remotePort}',
        ),
    };

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: Row(
        children: [
          NdStatusDot(
            status: active ? NdStatusKind.online : NdStatusKind.checking,
            size: 7,
            glow: active,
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
                        rule.name.isNotEmpty ? rule.name : mapping,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: NdTextStyles.ui(
                          fontSize: 12.5,
                          fontWeight: FontWeight.w600,
                          color: p.textPrimary,
                        ),
                      ),
                    ),
                    const SizedBox(width: 6),
                    NdBadge(
                      label: dirBadge,
                      tone: active ? NdBadgeTone.online : NdBadgeTone.neutral,
                      compact: true,
                    ),
                  ],
                ),
                const SizedBox(height: 3),
                Text(
                  mapping,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: NdTextStyles.mono(
                    fontSize: 11,
                    color: p.textSecondary,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          if (active && dir == 'local') ...[
            NdButton(
              label: l10n.t('打开', 'Open'),
              icon: NdIconData.externalLink,
              variant: NdButtonVariant.ghost,
              size: NdButtonSize.small,
              onPressed: () async {
                try {
                  await store.openUrl('http://127.0.0.1:${rule.localPort}');
                } catch (e) {
                  toasts.err(e.toString());
                }
              },
            ),
            const SizedBox(width: 4),
          ],
          NdAsyncButton(
            label: active ? l10n.t('停止', 'Stop') : l10n.t('启动', 'Start'),
            variant:
                active ? NdButtonVariant.secondary : NdButtonVariant.primary,
            size: NdButtonSize.small,
            onPressed: () async {
              try {
                await store.toggleForward(rule.id);
              } catch (e) {
                toasts.err(e.toString());
              }
            },
          ),
          const SizedBox(width: 4),
          NdButton(
            icon: NdIconData.trash,
            variant: NdButtonVariant.iconOnly,
            size: NdButtonSize.small,
            tooltip: l10n.delete,
            onPressed: () async {
              try {
                await store.deleteForward(rule.id);
                toasts.ok(l10n.t('已删除端口转发规则', 'Port forward deleted'));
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

class _OpaquePopupMenuTrigger<T> extends StatelessWidget {
  const _OpaquePopupMenuTrigger({
    required this.items,
    required this.onSelected,
    required this.child,
    this.tooltip,
  });

  final List<PopupMenuEntry<T>> items;
  final PopupMenuItemSelected<T> onSelected;
  final Widget child;
  final String? tooltip;

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    return PopupMenuButton<T>(
      tooltip: tooltip ?? '',
      padding: EdgeInsets.zero,
      color: p.modalBg,
      surfaceTintColor: Colors.transparent,
      elevation: 10,
      offset: const Offset(0, 28),
      shape: RoundedRectangleBorder(
        borderRadius: NdRadii.cardBorder,
        side: BorderSide(color: p.border, width: 1),
      ),
      onSelected: onSelected,
      itemBuilder: (_) => items,
      child: child,
    );
  }
}

class _MenuButtonPill extends StatelessWidget {
  const _MenuButtonPill({
    required this.icon,
    required this.label,
  });

  final NdIconData icon;
  final String label;

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    return Container(
      height: 24,
      padding: const EdgeInsets.symmetric(horizontal: 8),
      decoration: BoxDecoration(
        color: p.cardBg,
        borderRadius: NdRadii.buttonBorder,
        border: Border.all(color: p.border, width: 1),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          NdIcon(icon, size: 13, color: p.textSecondary),
          const SizedBox(width: 5),
          Text(
            label,
            style: NdTextStyles.ui(
              fontSize: 11.5,
              fontWeight: FontWeight.w500,
              color: p.textPrimary,
            ),
          ),
        ],
      ),
    );
  }
}

class _MenuIconSquare extends StatelessWidget {
  const _MenuIconSquare({required this.icon});

  final NdIconData icon;

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    return Container(
      width: 24,
      height: 24,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: p.cardBg,
        borderRadius: NdRadii.buttonBorder,
        border: Border.all(color: p.border, width: 1),
      ),
      child: NdIcon(icon, size: 13, color: p.textSecondary),
    );
  }
}
