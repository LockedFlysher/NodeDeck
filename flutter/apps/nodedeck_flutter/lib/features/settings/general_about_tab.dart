// ignore: deprecated_member_use
import 'package:flutter/material.dart';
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
        (update != null && update.currentVersion.isNotEmpty) ? update.currentVersion : '4.0.0';
    final hasUpdate = update?.hasUpdate ?? false;
    final currentTheme = settings.theme.toLowerCase();
    final themeValue = (currentTheme == 'light' || currentTheme == 'dark')
        ? currentTheme
        : 'system';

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
                subtitle: l10n.t(
                  '启动后静默最小化到系统托盘并在后台保活',
                  'Start minimized to system tray and keep services alive',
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
              Row(
                children: [
                  Expanded(
                    child: Text(
                      l10n.themeLabel,
                      style: NdTextStyles.ui(
                        fontSize: 13,
                        fontWeight: FontWeight.w500,
                        color: p.textPrimary,
                      ),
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
              Row(
                children: [
                  Expanded(
                    child: Text(
                      l10n.languageLabel,
                      style: NdTextStyles.ui(
                        fontSize: 13,
                        fontWeight: FontWeight.w500,
                        color: p.textPrimary,
                      ),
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
                    label: hasUpdate
                        ? l10n.t('立即更新', 'Update Now')
                        : l10n.checkUpdate,
                    variant: hasUpdate ? NdButtonVariant.primary : NdButtonVariant.secondary,
                    onPressed: onOpenUpdater,
                  ),
                ],
              ),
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
