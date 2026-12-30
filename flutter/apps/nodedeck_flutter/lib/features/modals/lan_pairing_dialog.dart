import 'dart:async';
import 'dart:io' show InternetAddressType, NetworkInterface, Platform;

import 'package:flutter/foundation.dart' show kIsWeb;
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:nodedeck_client/nodedeck_client.dart';
import 'package:nodedeck_ui/nodedeck_ui.dart';

/// Opens the Zero-Account LAN Auto-Discovery & 6-Digit Mutual Confirmation
/// Pairing dialog.
Future<bool?> showLanPairingDialog(
  BuildContext context, {
  required NdAppStore store,
  required NdToastController toasts,
  String? initialDeepLink,
}) {
  return showDialog<bool>(
    context: context,
    builder: (ctx) => LanPairingDialog(
      store: store,
      toasts: toasts,
      initialDeepLink: initialDeepLink,
    ),
  );
}

/// Opens the global Incoming LAN Pairing Confirmation dialog when a nearby
/// device initiates a 6-digit pairing request.
Future<bool?> showIncomingLanPairDialog(
  BuildContext context, {
  required NdAppStore store,
  required NdToastController toasts,
  required IncomingLanPairRequest request,
}) {
  return showDialog<bool>(
    context: context,
    barrierDismissible: false,
    builder: (ctx) => IncomingLanPairDialog(
      store: store,
      toasts: toasts,
      request: request,
    ),
  );
}

/// Zero-Account LAN Auto-Discovery & 6-Digit Pairing modal.
class LanPairingDialog extends StatefulWidget {
  const LanPairingDialog({
    super.key,
    required this.store,
    required this.toasts,
    this.initialDeepLink,
    this.pollInterval = const Duration(milliseconds: 1200),
    this.peerRefreshInterval = const Duration(seconds: 4),
  });

  final NdAppStore store;
  final NdToastController toasts;
  final String? initialDeepLink;
  final Duration pollInterval;
  final Duration peerRefreshInterval;

  @override
  State<LanPairingDialog> createState() => _LanPairingDialogState();
}

class _LanPairingDialogState extends State<LanPairingDialog> {
  final TextEditingController _manualIpCtrl = TextEditingController();

  Timer? _peerRefreshTimer;
  Timer? _pollTimer;
  Timer? _countdownTimer;

  String _activeTab = 'peers'; // 'peers' | 'qr'
  String _detectedLocalIp = '';
  LanPairDeepLink? _parsedDeepLink;
  LanPairChallenge? _challenge;
  String _pairStatus = 'idle'; // 'idle' | 'pending' | 'approved' | 'rejected' | 'expired' | 'error'
  int _remainingSec = 0;
  String? _error;
  bool _pollInFlight = false;

  @override
  void initState() {
    super.initState();
    final initial = widget.initialDeepLink?.trim() ?? '';
    if (initial.isNotEmpty) {
      _manualIpCtrl.text = initial;
      _parsedDeepLink = parseLanPairDeepLink(initial);
    }
    _manualIpCtrl.addListener(_onManualInputChanged);
    unawaited(widget.store.refreshLanPeers(silent: true));
    unawaited(_detectLocalLanIp());
    _peerRefreshTimer = Timer.periodic(widget.peerRefreshInterval, (_) {
      if (!mounted || _challenge != null) return;
      unawaited(widget.store.refreshLanPeers(silent: true));
    });
  }

  void _onManualInputChanged() {
    final parsed = parseLanPairDeepLink(_manualIpCtrl.text);
    final changed = parsed?.ip != _parsedDeepLink?.ip ||
        parsed?.port != _parsedDeepLink?.port ||
        parsed?.name != _parsedDeepLink?.name;
    if (changed && mounted) {
      setState(() => _parsedDeepLink = parsed);
    }
  }

  Future<void> _detectLocalLanIp() async {
    if (kIsWeb) return;
    try {
      final virtualIp = widget.store.engineState.account.virtualIp.trim();
      final interfaces = await NetworkInterface.list(
        type: InternetAddressType.IPv4,
        includeLoopback: false,
      );
      String? preferred;
      String? secondary;
      String? fallback;
      const skipIface = <String>[
        'lo', 'tun', 'utun', 'wg', 'et', 'rmnet', 'ccmni', 'v4-', 'clat', 'p2p', 'dummy', 'docker',
      ];
      for (final iface in interfaces) {
        final ifaceName = iface.name.toLowerCase();
        if (skipIface.any((p) => ifaceName.startsWith(p))) {
          continue;
        }
        final isWifiOrEth = ifaceName.startsWith('wlan') ||
            ifaceName.startsWith('eth') ||
            ifaceName.startsWith('en');
        for (final addr in iface.addresses) {
          final ip = addr.address.trim();
          if (ip.isEmpty ||
              ip.startsWith('127.') ||
              ip.startsWith('169.254.') ||
              ip.startsWith('198.18.') ||
              ip.startsWith('198.19.') ||
              ip.startsWith('10.99.') ||
              ip.startsWith('10.100.')) {
            continue;
          }
          if (virtualIp.isNotEmpty && ip == virtualIp) {
            fallback ??= ip;
            continue;
          }
          final isPrivate = ip.startsWith('192.168.') ||
              ip.startsWith('10.') ||
              _is172Private(ip);
          if (isWifiOrEth && isPrivate) {
            preferred ??= ip;
          } else if (isPrivate) {
            secondary ??= ip;
          } else {
            fallback ??= ip;
          }
        }
      }
      final resolved = preferred ?? secondary ?? fallback ?? '';
      if (mounted && resolved.isNotEmpty) {
        setState(() => _detectedLocalIp = resolved);
      }
    } catch (_) {
      // Best-effort LAN IP detection; falls back cleanly to store metadata.
    }
  }

  static bool _is172Private(String ip) {
    final parts = ip.split('.');
    if (parts.length != 4 || parts[0] != '172') return false;
    final second = int.tryParse(parts[1]) ?? -1;
    return second >= 16 && second <= 31;
  }

  String _resolveLocalIp() {
    final fromEngine = widget.store.lanLocalIp.trim();
    if (fromEngine.isNotEmpty) return fromEngine;
    if (_detectedLocalIp.isNotEmpty) return _detectedLocalIp;
    for (final h in widget.store.engineState.hosts) {
      if (widget.store.capabilitiesFor(h).isSelf && h.lanIp.isNotEmpty) {
        return h.lanIp;
      }
    }
    final vip = widget.store.engineState.account.virtualIp.trim();
    if (vip.isNotEmpty) return vip;
    return '';
  }

  String _resolveLocalDeviceName() {
    final fromEngine = widget.store.lanLocalName.trim();
    if (fromEngine.isNotEmpty) return fromEngine;
    final fromAccount = widget.store.engineState.account.deviceName.trim();
    if (fromAccount.isNotEmpty) return fromAccount;
    for (final h in widget.store.engineState.hosts) {
      if (widget.store.capabilitiesFor(h).isSelf && h.alias.isNotEmpty) {
        return h.alias;
      }
    }
    if (!kIsWeb) {
      try {
        final host = Platform.localHostname.trim();
        if (host.isNotEmpty) return host;
      } catch (_) {}
    }
    return 'NodeDeck';
  }

  @override
  void dispose() {
    _peerRefreshTimer?.cancel();
    _stopChallengeTimers();
    _manualIpCtrl.removeListener(_onManualInputChanged);
    _manualIpCtrl.dispose();
    super.dispose();
  }

  void _stopChallengeTimers() {
    _pollTimer?.cancel();
    _pollTimer = null;
    _countdownTimer?.cancel();
    _countdownTimer = null;
    _pollInFlight = false;
  }

  Future<void> _startPairing(String lanIpOrLink, {int peerFsPort = 48025}) async {
    final l10n = widget.store.l10n;
    final raw = lanIpOrLink.trim();
    if (raw.isEmpty) {
      setState(() {
        _error = l10n.t(
          '请输入目标设备的局域网 IP 地址或粘贴配对链接',
          'Please enter a target LAN IP address or pairing link',
        );
      });
      return;
    }

    var resolvedIp = raw;
    var resolvedPort = peerFsPort;

    final parsedLink = parseLanPairDeepLink(raw);
    if (parsedLink != null) {
      resolvedIp = parsedLink.ip;
      resolvedPort = parsedLink.port;
    } else if (raw.contains(':') && !raw.contains('://')) {
      final idx = raw.lastIndexOf(':');
      final hostPart = raw.substring(0, idx).trim();
      final portPart = int.tryParse(raw.substring(idx + 1).trim());
      if (hostPart.isNotEmpty && portPart != null && portPart >= 1024 && portPart <= 65535) {
        resolvedIp = hostPart;
        resolvedPort = portPart;
      }
    }

    _stopChallengeTimers();
    setState(() {
      _error = null;
    });

    try {
      final challenge = await widget.store.requestLanPair(
        lanIp: resolvedIp,
        peerFsPort: resolvedPort,
      );
      if (!mounted) return;
      setState(() {
        _challenge = challenge;
        _pairStatus = 'pending';
        _remainingSec = challenge.expiresInSec > 0 ? challenge.expiresInSec : 90;
        _error = null;
      });
      _startChallengeTimers();
    } catch (e) {
      if (!mounted) return;
      final msg = e is EngineApiException ? e.message : e.toString();
      setState(() => _error = msg);
    }
  }

  void _startChallengeTimers() {
    _stopChallengeTimers();
    _countdownTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!mounted) return;
      if (_remainingSec <= 1) {
        _stopChallengeTimers();
        if (_pairStatus == 'pending') {
          setState(() {
            _remainingSec = 0;
            _pairStatus = 'expired';
          });
        }
      } else {
        setState(() => _remainingSec -= 1);
      }
    });

    _pollTimer = Timer.periodic(widget.pollInterval, (_) {
      unawaited(_pollOnce());
    });
  }

  Future<void> _pollOnce() async {
    if (!mounted || _pollInFlight || _challenge == null || _pairStatus != 'pending') {
      return;
    }
    final ch = _challenge!;
    _pollInFlight = true;
    try {
      final res = await widget.store.pollLanPair(
        lanIp: ch.lanIp,
        requestId: ch.requestId,
        peerFsPort: ch.peerFsPort,
      );
      if (!mounted || _challenge?.requestId != ch.requestId) return;

      if (res.isApproved) {
        _stopChallengeTimers();
        setState(() => _pairStatus = 'approved');
        widget.toasts.ok(widget.store.l10n.lanPairApproved);
        Navigator.of(context).pop(true);
      } else if (res.isRejected) {
        _stopChallengeTimers();
        setState(() => _pairStatus = 'rejected');
      } else if (res.isExpired) {
        _stopChallengeTimers();
        setState(() {
          _remainingSec = 0;
          _pairStatus = 'expired';
        });
      }
    } catch (e) {
      if (!mounted) return;
      final msg = e is EngineApiException ? e.message : e.toString();
      setState(() => _error = msg);
    } finally {
      _pollInFlight = false;
    }
  }

  void _resetToDiscovery() {
    _stopChallengeTimers();
    setState(() {
      _challenge = null;
      _pairStatus = 'idle';
      _remainingSec = 0;
      _error = null;
    });
    unawaited(widget.store.refreshLanPeers(silent: true));
  }

  @override
  Widget build(BuildContext context) {
    final l10n = widget.store.l10n;

    return ListenableBuilder(
      listenable: widget.store,
      builder: (context, _) {
        final challenge = _challenge;
        return NdDialog(
          icon: challenge != null ? NdIconData.shield : NdIconData.wave,
          title: l10n.lanPairing,
          subtitle: challenge != null
              ? '${challenge.displayName} · ${challenge.lanIp}'
              : l10n.lanPairingSubtitle,
          maxWidth: 560,
          maxHeight: 640,
          body: challenge != null
              ? _buildChallengeBody(context, challenge, l10n)
              : _buildDiscoveryBody(context, l10n),
          actions: challenge != null
              ? _buildChallengeActions(context, challenge, l10n)
              : <Widget>[
                  NdButton(
                    label: l10n.close,
                    variant: NdButtonVariant.secondary,
                    onPressed: () => Navigator.of(context).pop(false),
                  ),
                ],
        );
      },
    );
  }

  Widget _buildDiscoveryBody(BuildContext context, NdL10n l10n) {
    final p = context.nd;
    final peers = widget.store.lanPeers;
    final refreshing = widget.store.isBusy('refreshLanPeers');

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        // Tab switcher: Nearby LAN Peers | This Device QR Code
        Wrap(
          spacing: 8,
          runSpacing: 8,
          alignment: WrapAlignment.spaceBetween,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            NdSegmentedBar<String>(
              compact: true,
              selected: _activeTab,
              onChanged: (v) => setState(() => _activeTab = v),
              items: <NdSegmentItem<String>>[
                NdSegmentItem<String>(
                  value: 'peers',
                  label: l10n.lanPeersTabLabel,
                  icon: NdIconData.network,
                  count: peers.length,
                ),
                NdSegmentItem<String>(
                  value: 'qr',
                  label: l10n.lanQrTabLabel,
                  icon: NdIconData.link,
                ),
              ],
            ),
            if (_activeTab == 'peers')
              NdButton(
                label: l10n.refresh,
                icon: NdIconData.refresh,
                variant: NdButtonVariant.secondary,
                size: NdButtonSize.small,
                loading: refreshing,
                onPressed: () => unawaited(widget.store.refreshLanPeers()),
              ),
          ],
        ),
        const SizedBox(height: 12),

        if (_activeTab == 'qr')
          _buildQrPairingCard(context, l10n)
        else ...[
          // Peer list or empty discovery hint
          if (peers.isEmpty)
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 18),
              decoration: BoxDecoration(
                color: p.segmentedBg,
                borderRadius: NdRadii.cardBorder,
                border: Border.all(color: p.border, width: 1),
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  NdIcon(NdIconData.wave, size: 22, color: p.textTertiary),
                  const SizedBox(height: 8),
                  Text(
                    l10n.lanNoPeersTitle,
                    style: NdTextStyles.ui(
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                      color: p.textPrimary,
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    l10n.lanNoPeersSub,
                    textAlign: TextAlign.center,
                    style: NdTextStyles.ui(
                      fontSize: 12,
                      color: p.textSecondary,
                      height: 1.45,
                    ),
                  ),
                ],
              ),
            )
          else
            Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                for (var i = 0; i < peers.length; i++) ...[
                  if (i > 0) const SizedBox(height: 7),
                  _LanPeerRow(
                    peer: peers[i],
                    l10n: l10n,
                    onPair: () => _startPairing(
                      peers[i].lanIp,
                      peerFsPort: peers[i].peerFsPort,
                    ),
                  ),
                ],
              ],
            ),
        ],

        const SizedBox(height: 16),
        Divider(height: 1, thickness: 1, color: p.divider),
        const SizedBox(height: 14),

        // Direct LAN IP or nodedeck://lan-pair?... deep-link input row
        if (_parsedDeepLink != null) ...[
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
            decoration: BoxDecoration(
              color: p.accent.withValues(alpha: p.isDark ? 0.14 : 0.08),
              borderRadius: NdRadii.controlBorder,
              border: Border.all(
                color: p.accent.withValues(alpha: p.isDark ? 0.40 : 0.30),
                width: 1,
              ),
            ),
            child: Row(
              children: [
                NdIcon(NdIconData.link, size: 14, color: p.accent),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    _parsedDeepLink!.name.isNotEmpty
                        ? '${_parsedDeepLink!.name} · ${_parsedDeepLink!.ip}:${_parsedDeepLink!.port}'
                        : '${_parsedDeepLink!.ip}:${_parsedDeepLink!.port}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: NdTextStyles.mono(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      color: p.textPrimary,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                NdBadge(
                  label: l10n.t('已解析链接', 'Parsed Link'),
                  tone: NdBadgeTone.accent,
                  compact: true,
                ),
              ],
            ),
          ),
          const SizedBox(height: 10),
        ],
        Text(
          l10n.lanDirectIpOrLinkLabel,
          style: NdTextStyles.ui(
            fontSize: 12,
            fontWeight: FontWeight.w600,
            color: p.textSecondary,
          ),
        ),
        const SizedBox(height: 7),
        Row(
          children: [
            Expanded(
              child: SizedBox(
                height: 32,
                child: TextField(
                  controller: _manualIpCtrl,
                  style: NdTextStyles.mono(fontSize: 12.5, color: p.textPrimary),
                  decoration: InputDecoration(
                    hintText: l10n.lanDirectIpOrLinkHint,
                    hintStyle: NdTextStyles.ui(fontSize: 12, color: p.textTertiary),
                    contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                  ),
                  onSubmitted: (value) => unawaited(_startPairing(value)),
                ),
              ),
            ),
            const SizedBox(width: 8),
            NdAsyncButton(
              label: l10n.lanPairByIpAction,
              icon: NdIconData.key,
              variant: NdButtonVariant.primary,
              onPressed: () => _startPairing(_manualIpCtrl.text),
            ),
          ],
        ),

        if (_error != null && _error!.isNotEmpty) ...[
          const SizedBox(height: 10),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
            decoration: BoxDecoration(
              color: p.critical.withValues(alpha: p.isDark ? 0.16 : 0.09),
              borderRadius: NdRadii.controlBorder,
              border: Border.all(
                color: p.critical.withValues(alpha: p.isDark ? 0.40 : 0.30),
                width: 1,
              ),
            ),
            child: Row(
              children: [
                NdIcon(NdIconData.warning, size: 14, color: p.critical),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    _error!,
                    style: NdTextStyles.ui(fontSize: 12, color: p.critical),
                  ),
                ),
              ],
            ),
          ),
        ],
      ],
    );
  }

  Widget _buildQrPairingCard(BuildContext context, NdL10n l10n) {
    final p = context.nd;
    final localIp = _resolveLocalIp();
    final hasValidIp = localIp.isNotEmpty && localIp != '127.0.0.1';
    final deviceName = _resolveLocalDeviceName();
    final pairPort = widget.store.lanLocalPeerFsPort;
    final pairUri = hasValidIp
        ? buildLanPairDeepLink(
            ip: localIp,
            port: pairPort,
            name: deviceName,
          )
        : '';

    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: p.segmentedBg,
        borderRadius: NdRadii.cardBorder,
        border: Border.all(color: p.border, width: 1),
      ),
      child: LayoutBuilder(
        builder: (context, constraints) {
          final qrSize = constraints.maxWidth < 380 ? 156.0 : 148.0;
          final qrWidget = hasValidIp
              ? NdQrCode(
                  data: pairUri,
                  size: qrSize,
                  quietZone: 4,
                  semanticLabel: l10n.lanQrCardTitle,
                )
              : Container(
                  width: qrSize,
                  height: qrSize,
                  alignment: Alignment.center,
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: p.cardBg,
                    borderRadius: NdRadii.cardBorder,
                    border: Border.all(color: p.divider, width: 1),
                  ),
                  child: Text(
                    l10n.t('正在获取局域网地址…', 'Resolving LAN IP…'),
                    textAlign: TextAlign.center,
                    style: NdTextStyles.ui(fontSize: 11.5, color: p.textTertiary),
                  ),
                );
          final details = Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                l10n.lanQrCardTitle,
                style: NdTextStyles.ui(
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                  color: p.textPrimary,
                ),
              ),
              const SizedBox(height: 5),
              Text(
                l10n.lanQrCardSubtitle,
                style: NdTextStyles.ui(
                  fontSize: 11.5,
                  color: p.textSecondary,
                  height: 1.45,
                ),
              ),
              const SizedBox(height: 10),
              Container(
                width: double.infinity,
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
                decoration: BoxDecoration(
                  color: p.cardBg,
                  borderRadius: NdRadii.controlBorder,
                  border: Border.all(color: p.divider, width: 1),
                ),
                child: SelectableText(
                  pairUri,
                  style: NdTextStyles.mono(
                    fontSize: 10.5,
                    color: p.textSecondary,
                  ),
                ),
              ),
              const SizedBox(height: 10),
              NdBriefBusyButton(
                icon: NdIconData.copy,
                label: l10n.lanCopyPairLink,
                feedbackLabel: l10n.copied,
                variant: NdButtonVariant.secondary,
                size: NdButtonSize.small,
                onPressed: () {
                  unawaited(Clipboard.setData(ClipboardData(text: pairUri)));
                  widget.toasts.ok(l10n.lanPairLinkCopied);
                },
              ),
            ],
          );

          if (constraints.maxWidth < 400) {
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: [
                Center(child: qrWidget),
                const SizedBox(height: 14),
                details,
              ],
            );
          }
          return Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              qrWidget,
              const SizedBox(width: 14),
              Expanded(child: details),
            ],
          );
        },
      ),
    );
  }

  Widget _buildChallengeBody(
    BuildContext context,
    LanPairChallenge challenge,
    NdL10n l10n,
  ) {
    final p = context.nd;
    final isPending = _pairStatus == 'pending';
    final isRejected = _pairStatus == 'rejected';
    final isExpired = _pairStatus == 'expired';

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        // Target host summary card
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
          decoration: BoxDecoration(
            color: p.segmentedBg,
            borderRadius: NdRadii.controlBorder,
            border: Border.all(color: p.border, width: 1),
          ),
          child: Row(
            children: [
              HostAvatar(
                alias: challenge.displayName,
                platform: challenge.hostOs,
                size: 36,
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Row(
                      children: [
                        Flexible(
                          child: Text(
                            challenge.displayName,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: NdTextStyles.ui(
                              fontSize: 13.5,
                              fontWeight: FontWeight.w600,
                              color: p.textPrimary,
                            ),
                          ),
                        ),
                        if (challenge.osLabel.isNotEmpty) ...[
                          const SizedBox(width: 6),
                          NdBadge(
                            label: challenge.osLabel,
                            tone: NdBadgeTone.neutral,
                            compact: true,
                          ),
                        ],
                      ],
                    ),
                    const SizedBox(height: 2),
                    Text(
                      '${challenge.lanIp}:${challenge.peerFsPort}',
                      style: NdTextStyles.mono(fontSize: 11.5, color: p.textSecondary),
                    ),
                  ],
                ),
              ),
              if (isPending)
                NdBadge(
                  label: l10n.lanExpiresIn(_remainingSec),
                  tone: _remainingSec <= 15 ? NdBadgeTone.warning : NdBadgeTone.accent,
                  mono: true,
                ),
            ],
          ),
        ),
        const SizedBox(height: 16),

        Text(
          l10n.lanConfirmCodeHint,
          textAlign: TextAlign.center,
          style: NdTextStyles.ui(
            fontSize: 12.5,
            color: p.textSecondary,
            height: 1.45,
          ),
        ),
        const SizedBox(height: 14),

        // Prominent 6-digit mutual confirmation code
        _SixDigitCodeBox(
          formattedCode: challenge.formattedCode,
          dimmed: isRejected || isExpired,
        ),
        const SizedBox(height: 14),

        if (isPending)
          Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              SizedBox(
                width: 13,
                height: 13,
                child: CircularProgressIndicator(
                  strokeWidth: 1.8,
                  valueColor: AlwaysStoppedAnimation<Color>(p.accent),
                ),
              ),
              const SizedBox(width: 8),
              Text(
                l10n.lanWaitingApproval,
                style: NdTextStyles.ui(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w500,
                  color: p.textSecondary,
                ),
              ),
            ],
          )
        else if (isRejected || isExpired)
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
            decoration: BoxDecoration(
              color: (isRejected ? p.critical : p.warning)
                  .withValues(alpha: p.isDark ? 0.16 : 0.10),
              borderRadius: NdRadii.controlBorder,
              border: Border.all(
                color: (isRejected ? p.critical : p.warning)
                    .withValues(alpha: p.isDark ? 0.40 : 0.30),
                width: 1,
              ),
            ),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                NdIcon(
                  NdIconData.warning,
                  size: 14,
                  color: isRejected ? p.critical : p.warning,
                ),
                const SizedBox(width: 8),
                Flexible(
                  child: Text(
                    isRejected ? l10n.lanPairRejected : l10n.lanPairExpired,
                    style: NdTextStyles.ui(
                      fontSize: 12.5,
                      fontWeight: FontWeight.w500,
                      color: isRejected ? p.critical : p.warning,
                    ),
                  ),
                ),
              ],
            ),
          ),

        if (_error != null && _error!.isNotEmpty) ...[
          const SizedBox(height: 10),
          Text(
            _error!,
            textAlign: TextAlign.center,
            style: NdTextStyles.ui(fontSize: 12, color: p.critical),
          ),
        ],
      ],
    );
  }

  List<Widget> _buildChallengeActions(
    BuildContext context,
    LanPairChallenge challenge,
    NdL10n l10n,
  ) {
    final isFailed = _pairStatus == 'rejected' || _pairStatus == 'expired';
    return <Widget>[
      NdButton(
        label: l10n.lanBackToList,
        variant: NdButtonVariant.secondary,
        onPressed: _resetToDiscovery,
      ),
      if (isFailed)
        NdAsyncButton(
          label: l10n.lanRetryPair,
          icon: NdIconData.refresh,
          variant: NdButtonVariant.primary,
          onPressed: () => _startPairing(
            challenge.lanIp,
            peerFsPort: challenge.peerFsPort,
          ),
        )
      else
        NdButton(
          label: l10n.cancel,
          variant: NdButtonVariant.ghost,
          onPressed: () => Navigator.of(context).pop(false),
        ),
    ];
  }
}

class _LanPeerRow extends StatelessWidget {
  const _LanPeerRow({
    required this.peer,
    required this.l10n,
    required this.onPair,
  });

  final LanPeer peer;
  final NdL10n l10n;
  final Future<void> Function() onPair;

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 9),
      decoration: BoxDecoration(
        color: p.cardBg,
        borderRadius: NdRadii.controlBorder,
        border: Border.all(color: p.border, width: 1),
      ),
      child: Row(
        children: [
          HostAvatar(
            alias: peer.displayName,
            platform: peer.os,
            size: 34,
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  peer.displayName,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: NdTextStyles.ui(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    color: p.textPrimary,
                  ),
                ),
                const SizedBox(height: 4),
                Wrap(
                  spacing: 5,
                  runSpacing: 4,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    if (peer.osLabel.isNotEmpty)
                      NdBadge(
                        label: peer.osLabel,
                        tone: NdBadgeTone.neutral,
                        compact: true,
                      ),
                    if (peer.version.isNotEmpty)
                      NdBadge(
                        label: 'v${peer.version}',
                        tone: NdBadgeTone.accent,
                        compact: true,
                        mono: true,
                      ),
                    Text(
                      '${peer.lanIp}:${peer.peerFsPort}',
                      style: NdTextStyles.mono(fontSize: 11, color: p.textSecondary),
                    ),
                  ],
                ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          NdAsyncButton(
            label: l10n.lanPairAction,
            icon: NdIconData.key,
            variant: NdButtonVariant.primary,
            size: NdButtonSize.small,
            onPressed: onPair,
          ),
        ],
      ),
    );
  }
}

/// Global Incoming LAN Pairing Confirmation dialog showing requester identity
/// and the prominent 6-digit confirmation code with Approve / Decline actions.
class IncomingLanPairDialog extends StatefulWidget {
  const IncomingLanPairDialog({
    super.key,
    required this.store,
    required this.toasts,
    required this.request,
  });

  final NdAppStore store;
  final NdToastController toasts;
  final IncomingLanPairRequest request;

  @override
  State<IncomingLanPairDialog> createState() => _IncomingLanPairDialogState();
}

class _IncomingLanPairDialogState extends State<IncomingLanPairDialog> {
  Timer? _countdownTimer;
  late int _remainingSec;
  String? _error;

  @override
  void initState() {
    super.initState();
    _remainingSec = widget.request.expiresInSec > 0 ? widget.request.expiresInSec : 90;
    _countdownTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!mounted) return;
      if (_remainingSec <= 1) {
        _countdownTimer?.cancel();
        setState(() => _remainingSec = 0);
      } else {
        setState(() => _remainingSec -= 1);
      }
    });
  }

  @override
  void dispose() {
    _countdownTimer?.cancel();
    super.dispose();
  }

  Future<void> _respond(bool approve) async {
    final l10n = widget.store.l10n;
    setState(() => _error = null);
    try {
      await widget.store.respondLanPair(
        requestId: widget.request.requestId,
        approve: approve,
      );
      if (approve) {
        widget.toasts.ok(
          l10n.t(
            '已同意与「${widget.request.displayName}」配对',
            'Approved pairing with "${widget.request.displayName}"',
          ),
        );
      } else {
        widget.toasts.info(
          l10n.t(
            '已拒绝来自「${widget.request.displayName}」的配对请求',
            'Declined pairing request from "${widget.request.displayName}"',
          ),
        );
      }
      if (mounted) Navigator.of(context).pop(approve);
    } catch (e) {
      if (!mounted) return;
      final msg = e is EngineApiException ? e.message : e.toString();
      // If the request already expired or disappeared on the engine and the user
      // clicked Decline (or the countdown hit 0), dismiss cleanly instead of trapping the UI.
      if (!approve || _remainingSec == 0 || msg.toLowerCase().contains('expired')) {
        unawaited(widget.store.refreshLanPeers(silent: true));
        widget.toasts.info(l10n.t('配对请求已过期或已关闭', 'Pairing request expired or dismissed'));
        Navigator.of(context).pop(false);
        return;
      }
      setState(() => _error = msg);
    }
  }

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    final l10n = widget.store.l10n;
    final req = widget.request;

    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) unawaited(_respond(false));
      },
      child: NdDialog(
        icon: NdIconData.shield,
        title: l10n.lanIncomingTitle,
        subtitle: '${req.displayName} · ${req.requesterIp}',
        maxWidth: 440,
        showCloseButton: false,
        body: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            decoration: BoxDecoration(
              color: p.segmentedBg,
              borderRadius: NdRadii.controlBorder,
              border: Border.all(color: p.border, width: 1),
            ),
            child: Row(
              children: [
                HostAvatar(
                  alias: req.displayName,
                  platform: req.requesterOs,
                  size: 36,
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Row(
                        children: [
                          Flexible(
                            child: Text(
                              req.displayName,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: NdTextStyles.ui(
                                fontSize: 13.5,
                                fontWeight: FontWeight.w600,
                                color: p.textPrimary,
                              ),
                            ),
                          ),
                          if (req.osLabel.isNotEmpty) ...[
                            const SizedBox(width: 6),
                            NdBadge(
                              label: req.osLabel,
                              tone: NdBadgeTone.neutral,
                              compact: true,
                            ),
                          ],
                        ],
                      ),
                      const SizedBox(height: 2),
                      Text(
                        req.requesterIp,
                        style: NdTextStyles.mono(fontSize: 11.5, color: p.textSecondary),
                      ),
                    ],
                  ),
                ),
                NdBadge(
                  label: l10n.lanExpiresIn(_remainingSec),
                  tone: _remainingSec <= 15 ? NdBadgeTone.warning : NdBadgeTone.accent,
                  mono: true,
                ),
              ],
            ),
          ),
          const SizedBox(height: 14),
          Text(
            l10n.lanIncomingBody,
            textAlign: TextAlign.center,
            style: NdTextStyles.ui(
              fontSize: 12.5,
              color: p.textSecondary,
              height: 1.45,
            ),
          ),
          const SizedBox(height: 14),
          _SixDigitCodeBox(
            formattedCode: req.formattedCode,
            dimmed: _remainingSec == 0,
          ),
          if (_error != null && _error!.isNotEmpty) ...[
            const SizedBox(height: 10),
            Text(
              _error!,
              textAlign: TextAlign.center,
              style: NdTextStyles.ui(fontSize: 12, color: p.critical),
            ),
          ],
        ],
      ),
      actions: [
        if (_remainingSec == 0)
          NdAsyncButton(
            label: l10n.close,
            variant: NdButtonVariant.secondary,
            onPressed: () async {
              final nav = Navigator.of(context);
              try {
                await widget.store.respondLanPair(
                  requestId: widget.request.requestId,
                  approve: false,
                );
              } catch (_) {}
              unawaited(widget.store.refreshLanPeers(silent: true));
              if (mounted) nav.pop(false);
            },
          )
        else ...[
          NdAsyncButton(
            label: l10n.lanRejectPair,
            icon: NdIconData.close,
            variant: NdButtonVariant.danger,
            onPressed: () => _respond(false),
          ),
          NdAsyncButton(
            label: l10n.lanApprovePair,
            icon: NdIconData.check,
            variant: NdButtonVariant.primary,
            onPressed: () => _respond(true),
          ),
        ],
      ],
      ),
    );
  }
}

class _SixDigitCodeBox extends StatelessWidget {
  const _SixDigitCodeBox({
    required this.formattedCode,
    this.dimmed = false,
  });

  final String formattedCode;
  final bool dimmed;

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    return Opacity(
      opacity: dimmed ? 0.45 : 1.0,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 18),
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: p.accent.withValues(alpha: p.isDark ? 0.14 : 0.08),
          borderRadius: NdRadii.cardBorder,
          border: Border.all(
            color: p.accent.withValues(alpha: p.isDark ? 0.42 : 0.30),
            width: 1.2,
          ),
        ),
        child: SelectableText(
          formattedCode,
          textAlign: TextAlign.center,
          style: NdTextStyles.mono(
            fontSize: 30,
            fontWeight: FontWeight.w700,
            color: p.isDark ? const Color(0xFF5EEAD4) : p.accent,
            letterSpacing: 3.0,
          ),
        ),
      ),
    );
  }
}
