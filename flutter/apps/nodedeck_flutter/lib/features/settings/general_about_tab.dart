import 'dart:io' show Platform;

import 'package:flutter/foundation.dart' show kIsWeb;
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show MethodChannel;
import 'package:nodedeck_client/nodedeck_client.dart';
import 'package:nodedeck_ui/nodedeck_ui.dart';

/// Settings sub-tab 3: Startup preferences, Appearance, Language,
/// Software Update, Legal/Open-Source Licenses, and Quit NodeDeck.
class GeneralAboutTab extends StatelessWidget {
  const GeneralAboutTab({
    super.key,
    required this.store,
    required this.toasts,
    required this.onOpenUpdater,
    required this.onOpenAgreement,
    this.onQuitRequested,
  });

  final NdAppStore store;
  final NdToastController toasts;
  final VoidCallback onOpenUpdater;
  final VoidCallback onOpenAgreement;
  final VoidCallback? onQuitRequested;

  String _friendlyError(Object e) {
    if (e is EngineApiException) return e.message;
    return e.toString();
  }

  Future<void> _updateSetting(Future<void> Function() action) async {
    try {
      await action();
    } catch (e) {
      toasts.err(_friendlyError(e));
    }
  }

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    final l10n = store.l10n;
    final settings = store.engineState.settings;
    final update = store.updateInfo;
    final currentVersion =
        (update != null && update.currentVersion.isNotEmpty) ? update.currentVersion : kNdAppVersion;
    final hasUpdate = update?.hasUpdate ?? false;
    final currentTheme = settings.theme.toLowerCase();
    final themeValue = (currentTheme == 'light' || currentTheme == 'dark')
        ? currentTheme
        : 'system';
    final hostPlat = store.engineState.hostPlatform.toLowerCase();
    final isMobileClient = (!kIsWeb && (Platform.isAndroid || Platform.isIOS)) ||
        hostPlat == 'android' ||
        hostPlat == 'ios';

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        NdCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              NdSectionHeader(
                leading: NdIcon(NdIconData.gear, size: 15, color: p.accent),
                title: l10n.t('通用与外观', 'General & Appearance'),
              ),
              if (!isMobileClient) ...[
                _ToggleRow(
                  title: l10n.launchAtLogin,
                  subtitle: l10n.t(
                    '登录系统时自动启动 NodeDeck',
                    'Automatically launch NodeDeck when you sign in',
                  ),
                  value: settings.launchAtLogin,
                  onChanged: (v) => _updateSetting(() => store.updateSettings(launchAtLogin: v)),
                ),
                Divider(height: 16, color: p.divider),
                _ToggleRow(
                  title: l10n.silentStart,
                  subtitle: (!kIsWeb && Platform.isMacOS)
                      ? l10n.t(
                          '启动后静默最小化到顶部菜单栏并在后台保活',
                          'Start minimized to the menu bar and keep services alive',
                        )
                      : l10n.t(
                          '启动后静默最小化到系统托盘并在后台保活',
                          'Start minimized to the system tray and keep services alive',
                        ),
                  value: settings.silentStart,
                  onChanged: (v) => _updateSetting(() => store.updateSettings(silentStart: v)),
                ),
                Divider(height: 16, color: p.divider),
                _ToggleRow(
                  title: l10n.autoStartHost,
                  subtitle: l10n.t(
                    '打开应用时自动拉起本机远程桌面被控端',
                    'Start local remote desktop host service automatically on app launch',
                  ),
                  value: settings.autoStartHost,
                  onChanged: (v) => _updateSetting(() => store.updateSettings(autoStartHost: v)),
                ),
                Divider(height: 18, color: p.divider),
              ],
              Wrap(
                spacing: 12,
                runSpacing: 8,
                alignment: WrapAlignment.spaceBetween,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Text(
                    l10n.themeLabel,
                    style: NdTextStyles.ui(
                      fontSize: 13,
                      fontWeight: FontWeight.w500,
                      color: p.textPrimary,
                    ),
                  ),
                  NdSegmentedBar<String>(
                    compact: true,
                    selected: themeValue,
                    items: <NdSegmentItem<String>>[
                      NdSegmentItem<String>(
                        value: 'system',
                        label: l10n.themeSystem,
                        icon: NdIconData.themeAuto,
                      ),
                      NdSegmentItem<String>(
                        value: 'light',
                        label: l10n.themeLight,
                        icon: NdIconData.sun,
                      ),
                      NdSegmentItem<String>(
                        value: 'dark',
                        label: l10n.themeDark,
                        icon: NdIconData.moon,
                      ),
                    ],
                    onChanged: (v) => _updateSetting(() => store.updateSettings(theme: v)),
                  ),
                ],
              ),
              Divider(height: 18, color: p.divider),
              Wrap(
                spacing: 12,
                runSpacing: 8,
                alignment: WrapAlignment.spaceBetween,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Text(
                    l10n.languageLabel,
                    style: NdTextStyles.ui(
                      fontSize: 13,
                      fontWeight: FontWeight.w500,
                      color: p.textPrimary,
                    ),
                  ),
                  NdSegmentedBar<String>(
                    compact: true,
                    selected: store.locale == NdLocale.en ? 'en' : 'zh',
                    items: const <NdSegmentItem<String>>[
                      NdSegmentItem<String>(value: 'zh', label: '简体中文'),
                      NdSegmentItem<String>(value: 'en', label: 'English'),
                    ],
                    onChanged: (v) => _updateSetting(() => store.updateSettings(language: v)),
                  ),
                ],
              ),
            ],
          ),
        ),
        const SizedBox(height: NdSpacing.md),
        _DiagnosticsPerformanceCard(
          store: store,
          toasts: toasts,
          l10n: l10n,
          friendlyError: _friendlyError,
        ),
        const SizedBox(height: NdSpacing.md),
        NdCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              NdSectionHeader(
                leading: NdIcon(NdIconData.info, size: 15, color: p.accent),
                title: l10n.t('软件更新与关于', 'Software Update & About'),
              ),
              Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          l10n.t('软件更新', 'Software Update'),
                          style: NdTextStyles.ui(
                            fontSize: 13,
                            fontWeight: FontWeight.w500,
                            color: p.textPrimary,
                          ),
                        ),
                        const SizedBox(height: 3),
                        Row(
                          children: [
                            Text(
                              'v$currentVersion',
                              style: NdTextStyles.mono(fontSize: 12, color: p.textSecondary),
                            ),
                            if (hasUpdate && (update?.latestVersion.isNotEmpty ?? false)) ...[
                              Text(
                                ' → ',
                                style: NdTextStyles.ui(fontSize: 12, color: p.textTertiary),
                              ),
                              Text(
                                'v${update!.latestVersion}',
                                style: NdTextStyles.mono(
                                  fontSize: 12,
                                  fontWeight: FontWeight.w700,
                                  color: p.accent,
                                ),
                              ),
                            ],
                          ],
                        ),
                      ],
                    ),
                  ),
                  NdButton(
                    icon: NdIconData.downloadCircle,
                    label: (update != null && update.isReadyToInstall)
                        ? l10n.t('立即安装', 'Install Now')
                        : (update != null && (update.state == 'downloading' || update.state == 'verifying')
                            ? l10n.t('查看进度', 'View Progress')
                            : (hasUpdate
                                ? l10n.t('立即更新', 'Update Now')
                                : l10n.checkUpdate)),
                    variant: (hasUpdate || (update?.isReadyToInstall ?? false))
                        ? NdButtonVariant.primary
                        : NdButtonVariant.secondary,
                    onPressed: onOpenUpdater,
                  ),
                ],
              ),
              if (update != null &&
                  (update.state == 'downloading' ||
                      update.state == 'verifying' ||
                      update.isReadyToInstall)) ...[
                const SizedBox(height: 10),
                if (update.state == 'downloading' && update.totalBytes <= 0)
                  ClipRRect(
                    borderRadius: BorderRadius.circular(4),
                    child: LinearProgressIndicator(
                      minHeight: 5,
                      backgroundColor: p.accent.withValues(alpha: p.isDark ? 0.22 : 0.14),
                      valueColor: AlwaysStoppedAnimation<Color>(p.accent),
                    ),
                  )
                else
                  NdMeterBar(
                    fraction: update.isReadyToInstall || update.state == 'verifying'
                        ? 1.0
                        : update.downloadFraction,
                    baseColor: update.isReadyToInstall ? p.online : p.accent,
                    height: 5,
                    applySeverity: false,
                  ),
                const SizedBox(height: 5),
                Text(
                  update.isReadyToInstall
                      ? l10n.t('安装包已就绪，点击「立即安装」', 'Package ready — tap "Install Now"')
                      : (update.state == 'verifying'
                          ? l10n.t('校验 SHA-256…', 'Verifying SHA-256…')
                          : (update.totalBytes > 0
                              ? '${l10n.t('下载中', 'Downloading')} ${update.downloadPercent}%'
                              : l10n.t('正在下载…', 'Downloading…'))),
                  style: NdTextStyles.ui(
                    fontSize: 11.5,
                    color: update.isReadyToInstall ? p.online : p.textSecondary,
                  ),
                ),
              ],
              Divider(height: 18, color: p.divider),
              Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          l10n.t('安全声明与开源协议', 'Security & Open-Source Licenses'),
                          style: NdTextStyles.ui(
                            fontSize: 13,
                            fontWeight: FontWeight.w500,
                            color: p.textPrimary,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          'Sunshine (GPL-3.0) · Moonlight (GPL-3.0) · EasyTier (LGPL-3.0)',
                          style: NdTextStyles.ui(fontSize: 11.5, color: p.textSecondary),
                        ),
                      ],
                    ),
                  ),
                  NdButton(
                    icon: NdIconData.scale,
                    label: l10n.t('查看', 'View'),
                    onPressed: onOpenAgreement,
                  ),
                ],
              ),
              if (!isMobileClient && !kIsWeb) ...[
                Divider(height: 18, color: p.divider),
                Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            l10n.quitApp,
                            style: NdTextStyles.ui(
                              fontSize: 13,
                              fontWeight: FontWeight.w500,
                              color: p.textPrimary,
                            ),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            l10n.t(
                              '完全退出客户端及后台托管服务',
                              'Shut down NodeDeck and owned background services cleanly',
                            ),
                            style: NdTextStyles.ui(fontSize: 11.5, color: p.textSecondary),
                          ),
                        ],
                      ),
                    ),
                    NdAsyncButton(
                      icon: NdIconData.logOut,
                      label: l10n.quitApp,
                      variant: NdButtonVariant.danger,
                      onPressed: () async {
                        try {
                          await store.quitApp();
                        } catch (_) {
                          // Engine may terminate immediately before replying.
                        }
                        onQuitRequested?.call();
                      },
                    ),
                  ],
                ),
              ],
            ],
          ),
        ),
      ],
    );
  }
}

class _ToggleRow extends StatelessWidget {
  const _ToggleRow({
    required this.title,
    required this.subtitle,
    required this.value,
    required this.onChanged,
  });

  final String title;
  final String subtitle;
  final bool value;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    return Row(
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
        const SizedBox(width: 12),
        Switch(value: value, onChanged: onChanged),
      ],
    );
  }
}

class _DiagnosticsPerformanceCard extends StatelessWidget {
  const _DiagnosticsPerformanceCard({
    required this.store,
    required this.toasts,
    required this.l10n,
    required this.friendlyError,
  });

  final NdAppStore store;
  final NdToastController toasts;
  final NdL10n l10n;
  final String Function(Object e) friendlyError;

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    return NdCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          NdSectionHeader(
            leading: NdIcon(NdIconData.gauge, size: 15, color: p.accent),
            title: l10n.diagnosticsTitle,
            trailing: NdAsyncButton(
              icon: NdIconData.downloadCircle,
              label: l10n.exportDiagnostics,
              busyLabel: l10n.exportingDiagnostics,
              variant: NdButtonVariant.secondary,
              size: NdButtonSize.small,
              onPressed: () async {
                try {
                  final result = await store.exportDiagnostics();
                  final savedPath = result.path.isNotEmpty
                      ? result.path
                      : l10n.t('默认诊断目录', 'diagnostics folder');
                  toasts.ok(l10n.diagnosticsExported(savedPath));
                  final hostPlat = store.engineState.hostPlatform.toLowerCase();
                  final isMobileClient =
                      (!kIsWeb && (Platform.isAndroid || Platform.isIOS)) ||
                      hostPlat == 'android' ||
                      hostPlat == 'ios';
                  if (isMobileClient && result.path.isNotEmpty) {
                    try {
                      await const MethodChannel('com.nodedeck.app/platform')
                          .invokeMethod<dynamic>(
                        'shareFile',
                        <String, dynamic>{'path': result.path},
                      );
                    } catch (_) {
                      // Best-effort share sheet handoff on mobile.
                    }
                  }
                } catch (e) {
                  toasts.err(friendlyError(e));
                }
              },
            ),
          ),
          ListenableBuilder(
            listenable: store.jankMonitor,
            builder: (context, _) {
              final snap = store.jankMonitor.snapshot;
              final fpsLabel = snap.totalFrames > 0
                  ? snap.estimatedFps.toStringAsFixed(0)
                  : '60';
              final p95Label = '${snap.p95Ms.toStringAsFixed(1)} ms';
              final slowLabel = '${snap.slowFrames} / ${snap.totalFrames}';

              return Container(
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                decoration: BoxDecoration(
                  color: p.segmentedBg,
                  borderRadius: NdRadii.controlBorder,
                  border: Border.all(color: p.divider, width: 1),
                ),
                child: Wrap(
                  spacing: 16,
                  runSpacing: 8,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        NdStatusDot(
                          status: snap.isHealthy ? NdStatusKind.online : NdStatusKind.warning,
                          size: 7,
                        ),
                        const SizedBox(width: 6),
                        Text(
                          l10n.uiFrameHealth,
                          style: NdTextStyles.ui(
                            fontSize: 12,
                            fontWeight: FontWeight.w500,
                            color: p.textSecondary,
                          ),
                        ),
                      ],
                    ),
                    _DiagMetricChip(label: 'FPS', value: fpsLabel),
                    _DiagMetricChip(label: l10n.uiFramesSlow, value: slowLabel),
                    _DiagMetricChip(label: l10n.uiFrameP95, value: p95Label),
                  ],
                ),
              );
            },
          ),
        ],
      ),
    );
  }
}

class _DiagMetricChip extends StatelessWidget {
  const _DiagMetricChip({
    required this.label,
    required this.value,
  });

  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          '$label ',
          style: NdTextStyles.ui(fontSize: 11.5, color: p.textTertiary),
        ),
        Text(
          value,
          style: NdTextStyles.mono(
            fontSize: 12,
            fontWeight: FontWeight.w600,
            color: p.textPrimary,
          ),
        ),
      ],
    );
  }
}
