import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:nodedeck_client/nodedeck_client.dart';
import 'package:nodedeck_ui/nodedeck_ui.dart';

/// Opens the Software Update modal dialog displaying version transition,
/// release notes, live download progress bar, and Install & Relaunch / Cancel.
Future<void> showUpdateDialog(
  BuildContext context, {
  required NdAppStore store,
  required NdToastController toasts,
  bool autoCheck = false,
  bool? isIosOverride,
  bool? isAndroidOverride,
}) {
  return showDialog<void>(
    context: context,
    builder: (ctx) => _UpdateDialog(
      store: store,
      toasts: toasts,
      autoCheck: autoCheck,
      isIosOverride: isIosOverride,
      isAndroidOverride: isAndroidOverride,
    ),
  );
}

class _UpdateDialog extends StatefulWidget {
  const _UpdateDialog({
    required this.store,
    required this.toasts,
    required this.autoCheck,
    this.isIosOverride,
    this.isAndroidOverride,
  });

  final NdAppStore store;
  final NdToastController toasts;
  final bool autoCheck;
  final bool? isIosOverride;
  final bool? isAndroidOverride;

  @override
  State<_UpdateDialog> createState() => _UpdateDialogState();
}

class _UpdateDialogState extends State<_UpdateDialog> {
  static const MethodChannel _platformChannel = MethodChannel('com.nodedeck.app/platform');
  String? _autoLaunchedPackagePath;

  bool get _isAndroid => widget.isAndroidOverride ?? (!kIsWeb && Platform.isAndroid);
  bool get _isIos => widget.isIosOverride ?? (!kIsWeb && Platform.isIOS);

  @override
  void initState() {
    super.initState();
    final existing = widget.store.updateInfo;
    if (existing != null && existing.isReadyToInstall && existing.downloadedPath.isNotEmpty) {
      _autoLaunchedPackagePath = existing.downloadedPath;
    }
    widget.store.addListener(_onStoreChanged);
    final st = existing?.state ?? 'idle';
    if (widget.autoCheck && st != 'downloading' && st != 'installing' && st != 'verifying') {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) unawaited(_runCheck());
      });
    }
  }

  @override
  void dispose() {
    widget.store.removeListener(_onStoreChanged);
    super.dispose();
  }

  void _onStoreChanged() {
    if (!mounted || (!_isAndroid && !_isIos)) return;
    final info = widget.store.updateInfo;
    if (info != null &&
        info.isReadyToInstall &&
        info.downloadedPath.isNotEmpty &&
        _autoLaunchedPackagePath != info.downloadedPath) {
      _autoLaunchedPackagePath = info.downloadedPath;
      if (_isAndroid) {
        unawaited(_launchAndroidApkInstaller(info.downloadedPath));
      } else {
        unawaited(_launchIosIpaInstaller(info.downloadedPath));
      }
    }
  }

  Future<void> _launchIosIpaInstaller(String ipaPath) async {
    final l10n = widget.store.l10n;
    try {
      final status = await _platformChannel.invokeMethod<String>(
        'installIpa',
        <String, dynamic>{'path': ipaPath},
      );
      if (!mounted) return;
      if (status == 'shared') {
        widget.toasts.ok(
          l10n.t('已将 IPA 交给系统安装程序', 'Handed IPA to iOS installer'),
        );
      } else if (status == 'dismissed') {
        widget.toasts.info(
          l10n.t(
            '可随时点击「安装 / 导入 IPA」或在「文件 → NodeDeck → Updates」中导入',
            'Tap "Install / Import IPA" anytime or open Files → NodeDeck → Updates',
          ),
        );
      }
    } catch (e) {
      if (mounted) {
        final msg = ndFriendlyError(e, fallback: l10n.t('无法调起安装菜单', 'Unable to open install menu'));
        widget.toasts.err(
          l10n.t('调起 IPA 安装菜单失败：$msg', 'Failed to open IPA install menu: $msg'),
        );
      }
    }
  }

  Future<void> _launchAndroidApkInstaller(String apkPath) async {
    final l10n = widget.store.l10n;
    try {
      final status = await _platformChannel.invokeMethod<String>(
        'installApk',
        <String, dynamic>{'path': apkPath},
      );
      if (!mounted) return;
      if (status == 'needs_permission') {
        widget.toasts.info(
          l10n.t(
            '请开启「允许安装未知应用」权限后返回，再点「立即安装 APK」',
            'Enable "Install unknown apps" permission, then return and tap "Install APK"',
          ),
        );
      } else {
        widget.toasts.ok(l10n.t('已调起系统 APK 安装程序', 'Launched Android APK installer'));
      }
    } catch (e) {
      if (mounted) {
        final msg = ndFriendlyError(e, fallback: l10n.t('无法调起安装器', 'Unable to launch installer'));
        widget.toasts.err(
          l10n.t('调起 APK 安装器失败：$msg', 'Failed to launch APK installer: $msg'),
        );
      }
    }
  }

  Future<void> _openReleasePage(String url) async {
    if (url.isEmpty) return;
    final l10n = widget.store.l10n;
    if (_isAndroid || _isIos) {
      try {
        final ok = await _platformChannel.invokeMethod<dynamic>(
          'openUrl',
          <String, dynamic>{'url': url},
        );
        if (ok == false && mounted) {
          widget.toasts.err(l10n.t('无法打开下载页', 'Unable to open release page'));
        }
      } catch (e) {
        if (mounted) {
          widget.toasts.err(
            ndFriendlyError(e, fallback: l10n.t('无法打开下载页', 'Unable to open release page')),
          );
        }
      }
      return;
    }
    try {
      await widget.store.openUrl(url);
    } catch (e) {
      if (mounted) {
        widget.toasts.err(
          ndFriendlyError(e, fallback: l10n.t('无法打开下载页', 'Unable to open release page')),
        );
      }
    }
  }

  Future<void> _runCheck() async {
    try {
      await widget.store.checkUpdate();
    } catch (e) {
      widget.toasts.err(e is EngineApiException ? e.message : e.toString());
    }
  }

  String _formatBytes(int bytes) {
    if (bytes <= 0) return '0 B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(0)} KB';
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: widget.store,
      builder: (context, _) {
        final p = context.nd;
        final l10n = widget.store.l10n;
        final info = widget.store.updateInfo ?? const UpdateInfo();
        final currentVer = info.currentVersion.isNotEmpty ? info.currentVersion : kNdAppVersion;
        final latestVer = info.latestVersion.isNotEmpty ? info.latestVersion : currentVer;
        final isDownloading = info.state == 'downloading';
        final isVerifying = info.state == 'verifying';
        final isInstalling = info.state == 'installing';
        final isChecking = info.state == 'checking' || widget.store.isBusy('checkUpdate');
        final isBusyTransfer = isDownloading || isVerifying || isInstalling;

        final statusBadge = switch (info.state) {
          'available' => NdBadge(
              label: l10n.t('有新版本', 'Update Available'),
              tone: NdBadgeTone.accent,
              compact: true,
            ),
          'downloading' => NdBadge(
              label: info.totalBytes > 0
                  ? '${l10n.t('下载中', 'Downloading')} ${info.downloadPercent}%'
                  : l10n.t('下载中…', 'Downloading…'),
              tone: NdBadgeTone.cloud,
              compact: true,
              mono: info.totalBytes > 0,
            ),
          'verifying' => NdBadge(
              label: l10n.t('校验 SHA-256…', 'Verifying SHA-256…'),
              tone: NdBadgeTone.cloud,
              compact: true,
            ),
          'ready_to_install' => NdBadge(
              label: l10n.t('安装包已就绪', 'Ready to Install'),
              tone: NdBadgeTone.online,
              compact: true,
            ),
          'installing' => NdBadge(
              label: l10n.t('正在安装…', 'Installing…'),
              tone: NdBadgeTone.online,
              compact: true,
            ),
          'up_to_date' => NdBadge(
              label: l10n.upToDate,
              tone: NdBadgeTone.online,
              compact: true,
            ),
          'error' => NdBadge(
              label: l10n.t('检查失败', 'Update Error'),
              tone: NdBadgeTone.critical,
              compact: true,
            ),
          _ => NdBadge(
              label: isChecking ? l10n.t('检查中…', 'Checking…') : 'v$currentVer',
              tone: NdBadgeTone.neutral,
              compact: true,
              mono: true,
            ),
        };

        return NdDialog(
          icon: NdIconData.downloadCircle,
          title: l10n.t('软件更新', 'Software Update'),
          subtitle: info.hasUpdate
              ? 'v$currentVer → v$latestVer'
              : 'NodeDeck v$currentVer',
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
                            info.releaseTitle.isNotEmpty
                                ? info.releaseTitle
                                : (info.hasUpdate
                                    ? 'NodeDeck v$latestVer'
                                    : l10n.t('当前已是最新版本', 'You are up to date')),
                            style: NdTextStyles.ui(
                              fontSize: 13.5,
                              fontWeight: FontWeight.w600,
                              color: p.textPrimary,
                            ),
                          ),
                          const SizedBox(height: 3),
                          Text(
                            info.hasUpdate
                                ? 'v$currentVer → v$latestVer'
                                : 'v$currentVer',
                            style: NdTextStyles.mono(fontSize: 12, color: p.textSecondary),
                          ),
                        ],
                      ),
                    ),
                    statusBadge,
                  ],
                ),
              ),
              if (isBusyTransfer) ...[
                const SizedBox(height: 12),
                if (isDownloading && info.totalBytes <= 0)
                  ClipRRect(
                    borderRadius: BorderRadius.circular(4),
                    child: LinearProgressIndicator(
                      minHeight: 7,
                      backgroundColor: p.accent.withValues(alpha: p.isDark ? 0.22 : 0.14),
                      valueColor: AlwaysStoppedAnimation<Color>(p.accent),
                    ),
                  )
                else
                  NdMeterBar(
                    fraction: (isInstalling || isVerifying) ? 1.0 : info.downloadFraction,
                    baseColor: p.accent,
                    height: 7,
                    applySeverity: false,
                  ),
                const SizedBox(height: 6),
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        isInstalling
                            ? l10n.installingUpdate(latestVer)
                            : (isVerifying
                                ? l10n.t('正在校验安装包完整性…', 'Verifying installer checksum…')
                                : (info.totalBytes > 0
                                    ? l10n.updatingProgress(latestVer, info.downloadPercent)
                                    : l10n.t('正在下载 v$latestVer…', 'Downloading v$latestVer…'))),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: NdTextStyles.ui(fontSize: 12, color: p.textSecondary),
                      ),
                    ),
                    if (info.totalBytes > 0 || info.bytesReceived > 0) ...[
                      const SizedBox(width: 8),
                      Flexible(
                        child: Text(
                          info.totalBytes > 0
                              ? '${_formatBytes(info.bytesReceived)} / ${_formatBytes(info.totalBytes)}'
                              : _formatBytes(info.bytesReceived),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: NdTextStyles.mono(fontSize: 11.5, color: p.textTertiary),
                        ),
                      ),
                    ],
                  ],
                ),
              ],
              if (info.message.isNotEmpty &&
                  (info.state == 'error' || info.state == 'ready_to_install')) ...[
                const SizedBox(height: 10),
                Text(
                  info.message,
                  style: NdTextStyles.ui(
                    fontSize: 12,
                    color: info.state == 'error' ? p.critical : p.online,
                  ),
                ),
              ],
              if (info.releaseNotes.isNotEmpty) ...[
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
                  constraints: const BoxConstraints(maxHeight: 210),
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    color: p.windowBg,
                    borderRadius: NdRadii.cardBorder,
                    border: Border.all(color: p.divider, width: 1),
                  ),
                  child: SingleChildScrollView(
                    child: SelectableText(
                      info.releaseNotes,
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
                onPressed: () async {
                  try {
                    await widget.store.cancelUpdate();
                    widget.toasts.info(l10n.t('已取消下载', 'Download cancelled'));
                  } catch (e) {
                    widget.toasts.err(e is EngineApiException ? e.message : e.toString());
                  }
                },
              )
            else
              NdButton(
                label: l10n.close,
                variant: NdButtonVariant.ghost,
                onPressed: () => Navigator.of(context).pop(),
              ),
            if (!isBusyTransfer && !info.hasUpdate)
              NdAsyncButton(
                icon: NdIconData.refresh,
                label: l10n.checkUpdate,
                variant: NdButtonVariant.secondary,
                enabled: !isChecking,
                onPressed: _runCheck,
              ),
            if (info.isReadyToInstall && (_isAndroid || _isIos))
              NdAsyncButton(
                icon: NdIconData.downloadCircle,
                label: _isAndroid
                    ? l10n.t('立即安装 APK', 'Install APK')
                    : l10n.t('安装 / 导入 IPA', 'Install / Import IPA'),
                variant: NdButtonVariant.primary,
                onPressed: () => _isAndroid
                    ? _launchAndroidApkInstaller(info.downloadedPath)
                    : _launchIosIpaInstaller(info.downloadedPath),
              )
            else if (info.hasUpdate && !isBusyTransfer) ...[
              if (info.state == 'error' && info.releaseUrl.isNotEmpty)
                NdAsyncButton(
                  icon: NdIconData.externalLink,
                  label: l10n.t('打开下载页', 'Release Page'),
                  variant: NdButtonVariant.secondary,
                  onPressed: () => _openReleasePage(info.releaseUrl),
                ),
              NdAsyncButton(
                icon: NdIconData.downloadCircle,
                label: _isAndroid
                    ? l10n.t('下载并安装 APK', 'Download & Install APK')
                    : (_isIos
                        ? l10n.t('下载并安装 IPA', 'Download & Install IPA')
                        : l10n.t('安装并重启', 'Install & Relaunch')),
                variant: NdButtonVariant.primary,
                onPressed: () async {
                  try {
                    _autoLaunchedPackagePath = null;
                    await widget.store.installUpdate();
                    widget.toasts.ok(l10n.t('开始下载更新包…', 'Starting update download…'));
                  } catch (e) {
                    widget.toasts.err(e is EngineApiException ? e.message : e.toString());
                  }
                },
              ),
            ],
          ],
        );
      },
    );
  }
}
