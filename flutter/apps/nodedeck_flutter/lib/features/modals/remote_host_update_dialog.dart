import 'dart:async';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:nodedeck_client/nodedeck_client.dart';
import 'package:nodedeck_ui/nodedeck_ui.dart';

/// Opens the proactive confirmation prompt shown when an online remote desktop
/// host is running an older NodeDeck version than the controller.
Future<void> showRemoteHostUpdateConfirmDialog(
  BuildContext context, {
  required NdAppStore store,
  required NdToastController toasts,
  required HostConfig host,
  VoidCallback? onProceedAnyway,
  String? proceedAnywayLabel,
}) {
  store.dismissRemoteUpdatePrompt(host.id);
  final probe = store.probeFor(host.id);
  final caps = store.capabilitiesFor(host);
  final l10n = store.l10n;
  final isLegacy = probe?.isLegacyAgent ?? false;
  final remoteVer =
      (probe?.displayAgentVersion.isNotEmpty ?? false) ? probe!.displayAgentVersion : l10n.remoteUpdateLegacyBadge;
  final targetVer = 'v${store.expectedHostVersion}';

  return showDialog<void>(
    context: context,
    barrierDismissible: true,
    builder: (dialogCtx) {
      final p = dialogCtx.nd;
      return NdDialog(
        icon: NdIconData.downloadCircle,
        title: l10n.remoteUpdateConfirmTitle,
        subtitle: '${host.alias} (${caps.platformLabel})',
        maxWidth: 460,
        body: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            NdCard(
              padding: const EdgeInsets.all(12),
              backgroundColor: p.windowBg,
              child: Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          l10n.t('版本对比', 'Version Comparison'),
                          style: NdTextStyles.ui(
                            fontSize: 11.5,
                            color: p.textTertiary,
                          ),
                        ),
                        const SizedBox(height: 4),
                        Text(
                          '$remoteVer → $targetVer',
                          style: NdTextStyles.mono(
                            fontSize: 13.5,
                            fontWeight: FontWeight.w700,
                            color: p.warning,
                          ),
                        ),
                      ],
                    ),
                  ),
                  NdBadge(
                    label: isLegacy
                        ? l10n.remoteUpdateLegacyBadge
                        : l10n.t('需更新', 'Outdated'),
                    tone: NdBadgeTone.warning,
                    compact: true,
                  ),
                ],
              ),
            ),
            const SizedBox(height: 12),
            Text(
              isLegacy
                  ? l10n.remoteUpdateUnsupportedHint
                  : l10n.t(
                      '「${host.alias}」当前版本（$remoteVer）落后于本机版本（$targetVer）。为避免协议不兼容或远程控制异常，建议立即确认并静默更新被控端。',
                      '"${host.alias}" ($remoteVer) is behind your controller ($targetVer). Updating remotely now helps prevent protocol mismatches and control issues.',
                    ),
              style: NdTextStyles.ui(
                fontSize: 12.5,
                color: p.textSecondary,
                height: 1.45,
              ),
            ),
          ],
        ),
        actions: [
          NdButton(
            label: proceedAnywayLabel ?? l10n.remoteUpdateConfirmLater,
            variant: NdButtonVariant.secondary,
            onPressed: () {
              Navigator.of(dialogCtx).pop();
              onProceedAnyway?.call();
            },
          ),
          NdButton(
            key: const ValueKey<String>('remote_update_confirm_btn'),
            label: isLegacy
                ? l10n.t('查看升级指引', 'View Upgrade Guide')
                : l10n.remoteUpdateConfirmAction,
            icon: NdIconData.downloadCircle,
            variant: NdButtonVariant.primary,
            onPressed: () {
              Navigator.of(dialogCtx).pop();
              if (context.mounted) {
                unawaited(
                  showRemoteHostUpdateDialog(
                    context,
                    store: store,
                    toasts: toasts,
                    host: host,
                    autoInstall: !isLegacy,
                  ),
                );
              }
            },
          ),
        ],
      );
    },
  );
}

/// Opens the Controller -> Remote Host one-click update modal.
/// Works identically across macOS, Windows, Linux, iPadOS/iOS, and Android.
Future<void> showRemoteHostUpdateDialog(
  BuildContext context, {
  required NdAppStore store,
  required NdToastController toasts,
  required HostConfig host,
  bool autoInstall = false,
  Duration pollInterval = const Duration(milliseconds: 600),
  Duration restartPollInterval = const Duration(seconds: 2),
  Duration restartTimeout = const Duration(seconds: 90),
}) {
  return showDialog<void>(
    context: context,
    barrierDismissible: true,
    builder: (ctx) => _RemoteHostUpdateDialog(
      store: store,
      toasts: toasts,
      host: host,
      autoInstall: autoInstall,
      pollInterval: pollInterval,
      restartPollInterval: restartPollInterval,
      restartTimeout: restartTimeout,
    ),
  );
}

class _RemoteHostUpdateDialog extends StatefulWidget {
  const _RemoteHostUpdateDialog({
    required this.store,
    required this.toasts,
    required this.host,
    required this.autoInstall,
    required this.pollInterval,
    required this.restartPollInterval,
    required this.restartTimeout,
  });

  final NdAppStore store;
  final NdToastController toasts;
  final HostConfig host;
  final bool autoInstall;
  final Duration pollInterval;
  final Duration restartPollInterval;
  final Duration restartTimeout;

  @override
  State<_RemoteHostUpdateDialog> createState() =>
      _RemoteHostUpdateDialogState();
}

class _RemoteHostUpdateDialogState extends State<_RemoteHostUpdateDialog> {
  UpdateInfo? _info;
  String? _initialVersion;
  String? _targetVersion;
  String _error = '';
  bool _unsupported = false;
  bool _checking = false;
  bool _startingInstall = false;
  bool _waitingRestart = false;
  bool _completed = false;
  bool _autoInstallTriggered = false;
  Timer? _pollTimer;
  DateTime? _restartStartedAt;
  bool _pollInFlight = false;

  @override
  void initState() {
    super.initState();
    final knownVer = widget.store.probeFor(widget.host.id)?.agentVersion ?? '';
    if (knownVer.isNotEmpty) {
      _initialVersion = knownVer;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        unawaited(_runCheck());
      }
    });
  }

  @override
  void dispose() {
    _pollTimer?.cancel();
    super.dispose();
  }

  void _stopPolling() {
    _pollTimer?.cancel();
    _pollTimer = null;
  }

  void _startDownloadPolling() {
    _stopPolling();
    _pollTimer = Timer.periodic(widget.pollInterval, (_) {
      if (!mounted) return;
      unawaited(_pollStatusTick());
    });
  }

  void _enterRestartWait() {
    if (_waitingRestart || _completed) return;
    setState(() {
      _waitingRestart = true;
      _error = '';
      _restartStartedAt = DateTime.now();
    });
    _stopPolling();
    _pollTimer = Timer.periodic(widget.restartPollInterval, (_) {
      if (!mounted) return;
      unawaited(_pollRestartTick());
    });
  }

  Future<void> _runCheck() async {
    _stopPolling();
    setState(() {
      _checking = true;
      _error = '';
      _unsupported = false;
      _waitingRestart = false;
      _completed = false;
    });
    try {
      final info = await widget.store.checkHostUpdate(widget.host.id);
      if (!mounted) return;
      setState(() {
        _info = info;
        _checking = false;
        if (_initialVersion == null || _initialVersion!.isEmpty) {
          _initialVersion = info.currentVersion;
        }
        if (info.hasUpdate && info.latestVersion.isNotEmpty) {
          _targetVersion = info.latestVersion;
        }
      });
      if (info.state == 'downloading' || info.state == 'verifying') {
        _startDownloadPolling();
      } else if (info.state == 'installing') {
        _enterRestartWait();
      } else if (widget.autoInstall &&
          !_autoInstallTriggered &&
          info.hasUpdate &&
          !_unsupported) {
        _autoInstallTriggered = true;
        unawaited(_startInstall());
      }
    } on EngineApiException catch (e) {
      if (!mounted) return;
      setState(() {
        _checking = false;
        _unsupported = e.isRemoteUpdateUnsupported;
        _error = e.message;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _checking = false;
        _error = ndFriendlyError(
          e,
          fallback: widget.store.l10n.t('检查远程更新失败', 'Failed to check remote update'),
        );
      });
    }
  }

  Future<void> _startInstall() async {
    setState(() {
      _startingInstall = true;
      _error = '';
      _completed = false;
    });
    try {
      final info = await widget.store.installHostUpdate(widget.host.id);
      if (!mounted) return;
      setState(() {
        _startingInstall = false;
        _info = info;
        if (info.latestVersion.isNotEmpty) {
          _targetVersion = info.latestVersion;
        }
        if ((_initialVersion == null || _initialVersion!.isEmpty) &&
            info.currentVersion.isNotEmpty) {
          _initialVersion = info.currentVersion;
        }
      });
      if (info.state == 'up_to_date') {
        widget.toasts.ok(widget.store.l10n.upToDate);
      } else if (info.state == 'installing') {
        _enterRestartWait();
      } else {
        _startDownloadPolling();
      }
    } on EngineApiException catch (e) {
      if (!mounted) return;
      setState(() {
        _startingInstall = false;
        _unsupported = e.isRemoteUpdateUnsupported;
        _error = e.message;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _startingInstall = false;
        _error = ndFriendlyError(
          e,
          fallback: widget.store.l10n.t('启动远程更新失败', 'Failed to start remote update'),
        );
      });
    }
  }

  Future<void> _pollStatusTick() async {
    if (_pollInFlight || !mounted) return;
    _pollInFlight = true;
    try {
      final info = await widget.store.getHostUpdateStatus(widget.host.id);
      if (!mounted) return;
      setState(() {
        _info = info;
        if (info.latestVersion.isNotEmpty) {
          _targetVersion = info.latestVersion;
        }
      });
      if (info.state == 'installing') {
        _enterRestartWait();
      } else if (info.state == 'error') {
        _stopPolling();
        setState(() {
          _error = info.message.isNotEmpty
              ? info.message
              : widget.store.l10n.t('被控端更新失败', 'Remote host update failed');
        });
      } else if (info.state == 'up_to_date') {
        _stopPolling();
        setState(() {
          _completed = true;
          _waitingRestart = false;
        });
      } else if (info.state == 'available') {
        _stopPolling();
      }
    } catch (_) {
      // A transient drop while downloading/installing usually means the host
      // just entered silent install and restarted its service.
      if (mounted) {
        _enterRestartWait();
      }
    } finally {
      _pollInFlight = false;
    }
  }

  Future<void> _pollRestartTick() async {
    if (_pollInFlight || !mounted) return;
    _pollInFlight = true;
    try {
      final elapsed = _restartStartedAt == null
          ? Duration.zero
          : DateTime.now().difference(_restartStartedAt!);
      if (elapsed >= widget.restartTimeout) {
        _stopPolling();
        if (mounted) {
          setState(() {
            _waitingRestart = false;
            _error = widget.store.l10n.t(
              '等待被控端重启超时，请稍后刷新查看版本状态。',
              'Timed out waiting for host restart. Refresh shortly to verify version.',
            );
          });
        }
        return;
      }

      try {
        await widget.store.probeHost(widget.host.id);
      } catch (_) {}
      final info = await widget.store.getHostUpdateStatus(widget.host.id);
      if (!mounted) return;

      final probedVer =
          widget.store.probeFor(widget.host.id)?.agentVersion ?? '';
      final liveVer =
          info.currentVersion.isNotEmpty ? info.currentVersion : probedVer;
      final upgraded = liveVer.isNotEmpty &&
          ((_targetVersion != null &&
                  _targetVersion!.isNotEmpty &&
                  liveVer == _targetVersion) ||
              (_initialVersion != null &&
                  _initialVersion!.isNotEmpty &&
                  isVersionOlderThan(_initialVersion!, liveVer)));
      if (upgraded) {
        _stopPolling();
        setState(() {
          _info = info;
          _waitingRestart = false;
          _completed = true;
          _error = '';
        });
        widget.toasts.ok(widget.store.l10n.remoteUpdateCompleted(liveVer));
      } else if (info.state == 'error') {
        _stopPolling();
        setState(() {
          _waitingRestart = false;
          _info = info;
          _error = info.message;
        });
      }
    } catch (_) {
      // Expected while dpkg / msiexec / ditto restarts the remote service.
    } finally {
      _pollInFlight = false;
    }
  }

  Future<void> _cancelDownload() async {
    try {
      final info = await widget.store.cancelHostUpdate(widget.host.id);
      if (!mounted) return;
      _stopPolling();
      setState(() {
        _info = info;
      });
      widget.toasts.info(widget.store.l10n.t('已取消远程下载', 'Remote download cancelled'));
    } catch (e) {
      widget.toasts.err(ndFriendlyError(e));
    }
  }

  String _formatBytes(int bytes) {
    if (bytes <= 0) return '0 B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(0)} KB';
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  }

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    final l10n = widget.store.l10n;
    final info = _info;
    final probe = widget.store.probeFor(widget.host.id);
    final caps = widget.store.capabilitiesFor(widget.host);
    final curVer = (info != null && info.currentVersion.isNotEmpty)
        ? info.currentVersion
        : (probe?.agentVersion.isNotEmpty == true
            ? probe!.agentVersion
            : (_initialVersion ?? '—'));
    final targetVer = (info != null && info.latestVersion.isNotEmpty)
        ? info.latestVersion
        : (_targetVersion ?? curVer);
    final isDownloading = info?.state == 'downloading' && !_waitingRestart;
    final isVerifying = info?.state == 'verifying' && !_waitingRestart;
    final isBusy = _checking || _startingInstall || isDownloading || isVerifying || _waitingRestart;

    final badge = _completed
        ? NdBadge(
            label: l10n.t('更新完成', 'Updated'),
            tone: NdBadgeTone.online,
            compact: true,
          )
        : _waitingRestart
            ? NdBadge(
                label: l10n.t('重启上线中…', 'Restarting…'),
                tone: NdBadgeTone.cloud,
                compact: true,
              )
            : isDownloading
                ? NdBadge(
                    label: (info?.totalBytes ?? 0) > 0
                        ? '${l10n.t('下载中', 'Downloading')} ${info!.downloadPercent}%'
                        : l10n.t('下载中…', 'Downloading…'),
                    tone: NdBadgeTone.cloud,
                    compact: true,
                    mono: (info?.totalBytes ?? 0) > 0,
                  )
                : isVerifying
                    ? NdBadge(
                        label: l10n.t('校验 SHA-256…', 'Verifying…'),
                        tone: NdBadgeTone.cloud,
                        compact: true,
                      )
                    : _unsupported
                        ? NdBadge(
                            label: l10n.t('需先升至 v4.0.17', 'Requires v4.0.17+'),
                            tone: NdBadgeTone.warning,
                            compact: true,
                          )
                        : _error.isNotEmpty
                            ? NdBadge(
                                label: l10n.t('操作失败', 'Error'),
                                tone: NdBadgeTone.critical,
                                compact: true,
                              )
                            : (info?.hasUpdate ?? false)
                                ? NdBadge(
                                    label: l10n.t('可远程更新', 'Update Available'),
                                    tone: NdBadgeTone.accent,
                                    compact: true,
                                  )
                                : info?.state == 'up_to_date'
                                    ? NdBadge(
                                        label: l10n.upToDate,
                                        tone: NdBadgeTone.online,
                                        compact: true,
                                      )
                                    : NdBadge(
                                        label: _checking
                                            ? l10n.t('检查中…', 'Checking…')
                                            : caps.platformLabel,
                                        tone: NdBadgeTone.neutral,
                                        compact: true,
                                      );

    return NdDialog(
      icon: NdIconData.downloadCircle,
      title: l10n.remoteUpdateTitle,
      subtitle: '${widget.host.alias} (${caps.platformLabel})',
      maxWidth: 500,
      body: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          NdCard(
            padding: const EdgeInsets.all(12),
            backgroundColor: p.windowBg,
            child: Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        widget.host.alias,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: NdTextStyles.ui(
                          fontSize: 13.5,
                          fontWeight: FontWeight.w600,
                          color: p.textPrimary,
                        ),
                      ),
                      const SizedBox(height: 3),
                      Text(
                        (_completed || (info?.hasUpdate ?? false)) &&
                                curVer != '—' &&
                                targetVer != '—'
                            ? (_completed
                                ? 'v$targetVer'
                                : 'v$curVer → v$targetVer')
                            : (curVer == '—' ? '—' : 'v$curVer'),
                        style: NdTextStyles.mono(
                          fontSize: 12,
                          color: _completed ? p.online : p.textSecondary,
                        ),
                      ),
                    ],
                  ),
                ),
                badge,
              ],
            ),
          ),
          if (_unsupported) ...[
            const SizedBox(height: 12),
            Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: p.warning.withValues(alpha: p.isDark ? 0.14 : 0.10),
                borderRadius: NdRadii.cardBorder,
                border: Border.all(
                  color: p.warning.withValues(alpha: 0.40),
                  width: 1,
                ),
              ),
              child: Text(
                l10n.remoteUpdateUnsupportedHint,
                style: NdTextStyles.ui(
                  fontSize: 12.5,
                  color: p.textPrimary,
                  height: 1.45,
                ),
              ),
            ),
          ] else if (_completed) ...[
            const SizedBox(height: 12),
            Container(
              key: const ValueKey<String>('remote_update_completed_banner'),
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: p.online.withValues(alpha: p.isDark ? 0.14 : 0.10),
                borderRadius: NdRadii.cardBorder,
                border: Border.all(
                  color: p.online.withValues(alpha: 0.40),
                  width: 1,
                ),
              ),
              child: Text(
                l10n.remoteUpdateCompleted(
                  (info?.currentVersion.isNotEmpty ?? false)
                      ? info!.currentVersion
                      : targetVer,
                ),
                style: NdTextStyles.ui(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w500,
                  color: p.online,
                ),
              ),
            ),
          ] else if (_waitingRestart || isDownloading || isVerifying) ...[
            const SizedBox(height: 12),
            if (_waitingRestart || (isDownloading && (info?.totalBytes ?? 0) <= 0))
              ClipRRect(
                borderRadius: BorderRadius.circular(4),
                child: LinearProgressIndicator(
                  minHeight: 7,
                  backgroundColor: p.accent.withValues(alpha: p.isDark ? 0.22 : 0.14),
                  valueColor: AlwaysStoppedAnimation<Color>(
                    _waitingRestart ? p.cloud : p.accent,
                  ),
                ),
              )
            else
              NdMeterBar(
                fraction: isVerifying ? 1.0 : (info?.downloadFraction ?? 0.0),
                baseColor: p.accent,
                height: 7,
                applySeverity: false,
              ),
            const SizedBox(height: 7),
            Row(
              children: [
                Expanded(
                  child: Text(
                    _waitingRestart
                        ? l10n.remoteUpdateRestarting
                        : (isVerifying
                            ? l10n.t('被控端正在校验安装包完整性…', 'Host is verifying SHA-256 checksum…')
                            : l10n.t(
                                '被控端正在下载 v$targetVer…',
                                'Host is downloading v$targetVer…',
                              )),
                    style: NdTextStyles.ui(fontSize: 12, color: p.textSecondary),
                  ),
                ),
                if (!_waitingRestart &&
                    ((info?.totalBytes ?? 0) > 0 || (info?.bytesReceived ?? 0) > 0)) ...[
                  const SizedBox(width: 8),
                  Text(
                    (info?.totalBytes ?? 0) > 0
                        ? '${_formatBytes(info!.bytesReceived)} / ${_formatBytes(info.totalBytes)}'
                        : _formatBytes(info!.bytesReceived),
                    style: NdTextStyles.mono(fontSize: 11.5, color: p.textTertiary),
                  ),
                ],
              ],
            ),
          ] else if (_error.isNotEmpty) ...[
            const SizedBox(height: 12),
            Text(
              _error,
              style: NdTextStyles.ui(fontSize: 12, color: p.critical),
            ),
          ],
          if ((info?.releaseNotes.isNotEmpty ?? false) &&
              !_unsupported &&
              !_completed) ...[
            const SizedBox(height: 12),
            Text(
              l10n.t('更新日志', 'Release Notes'),
              style: NdTextStyles.ui(
                fontSize: 12,
                fontWeight: FontWeight.w600,
                color: p.textSecondary,
              ),
            ),
            const SizedBox(height: 6),
            Container(
              constraints: const BoxConstraints(maxHeight: 180),
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: p.windowBg,
                borderRadius: NdRadii.cardBorder,
                border: Border.all(color: p.divider, width: 1),
              ),
              child: SingleChildScrollView(
                child: SelectableText(
                  info!.releaseNotes,
                  style: NdTextStyles.ui(
                    fontSize: 12,
                    color: p.textSecondary,
                    height: 1.5,
                  ),
                ),
              ),
            ),
          ],
        ],
      ),
      actions: [
        if (isDownloading)
          NdAsyncButton(
            label: l10n.cancelUpdate,
            variant: NdButtonVariant.danger,
            onPressed: _cancelDownload,
          )
        else
          NdButton(
            label: l10n.close,
            variant: NdButtonVariant.secondary,
            onPressed: () => Navigator.of(context).pop(),
          ),
        if (!_waitingRestart && !isDownloading && !isVerifying && !_completed)
          NdButton(
            label: l10n.t('重新检查', 'Re-check'),
            icon: NdIconData.refresh,
            variant: NdButtonVariant.secondary,
            loading: _checking,
            onPressed: _checking ? null : () => unawaited(_runCheck()),
          ),
        if (!_unsupported &&
            !_completed &&
            !isBusy &&
            (info?.hasUpdate ?? false))
          NdAsyncButton(
            key: const ValueKey<String>('remote_update_install_btn'),
            label: l10n.remoteUpdateInstallBtn,
            icon: NdIconData.downloadCircle,
            variant: NdButtonVariant.primary,
            onPressed: _startInstall,
          ),
      ],
    );
  }
}
