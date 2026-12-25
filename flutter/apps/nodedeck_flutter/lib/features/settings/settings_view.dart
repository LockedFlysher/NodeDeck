import 'dart:io';

import 'package:flutter/foundation.dart';
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:nodedeck_client/nodedeck_client.dart';
import 'package:nodedeck_ui/nodedeck_ui.dart';

import 'account_mesh_tab.dart';
import 'general_about_tab.dart';
import 'local_host_tab.dart';

/// Unified inline Settings destination:
/// Desktop: `Local Host` | `Account & Mesh` | `General & About`.
/// Mobile (Android/iOS): `Account & Mesh` | `General & About` (Local Host hidden).
class SettingsView extends StatelessWidget {
  const SettingsView({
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

  bool _isMobileClient() {
    final plat = store.engineState.hostPlatform.toLowerCase();
    if (plat == 'android' || plat == 'ios') return true;
    return !kIsWeb && (Platform.isAndroid || Platform.isIOS);
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: store,
      builder: (context, _) {
        final p = context.nd;
        final l10n = store.l10n;
        final isMobile = _isMobileClient();
        final activeTab = (isMobile && store.activeSettingsTab == NdSettingsTab.host)
            ? NdSettingsTab.account
            : store.activeSettingsTab;

        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Container(
              padding: const EdgeInsets.fromLTRB(20, 14, 20, 12),
              decoration: BoxDecoration(
                color: p.windowBg,
                border: Border(bottom: BorderSide(color: p.divider, width: 1)),
              ),
              child: Wrap(
                spacing: 16,
                runSpacing: 10,
                alignment: WrapAlignment.spaceBetween,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      NdIcon(NdIconData.gear, size: 18, color: p.accent),
                      const SizedBox(width: 8),
                      Text(
                        isMobile ? l10n.t('设置', 'Settings') : l10n.hostAndSettings,
                        style: NdTextStyles.ui(
                          fontSize: 16,
                          fontWeight: FontWeight.w600,
                          color: p.textPrimary,
                        ),
                      ),
                    ],
                  ),
                  SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    child: NdSegmentedBar<NdSettingsTab>(
                      selected: activeTab,
                      items: <NdSegmentItem<NdSettingsTab>>[
                        if (!isMobile)
                          NdSegmentItem<NdSettingsTab>(
                            value: NdSettingsTab.host,
                            label: l10n.settingsTabHost,
                            icon: NdIconData.desktop,
                          ),
                        NdSegmentItem<NdSettingsTab>(
                          value: NdSettingsTab.account,
                          label: l10n.settingsTabAccount,
                          icon: NdIconData.network,
                        ),
                        NdSegmentItem<NdSettingsTab>(
                          value: NdSettingsTab.general,
                          label: l10n.settingsTabGeneral,
                          icon: NdIconData.gear,
                        ),
                      ],
                      onChanged: store.selectSettingsTab,
                    ),
                  ),
                ],
              ),
            ),
            Expanded(
              child: SingleChildScrollView(
                padding: const EdgeInsets.all(20),
                child: Align(
                  alignment: Alignment.topCenter,
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 780),
                    child: switch (activeTab) {
                      NdSettingsTab.host => LocalHostTab(store: store, toasts: toasts),
                      NdSettingsTab.account => AccountMeshTab(store: store, toasts: toasts),
                      NdSettingsTab.general => GeneralAboutTab(
                          store: store,
                          toasts: toasts,
                          onOpenUpdater: onOpenUpdater,
                          onOpenAgreement: onOpenAgreement,
                          onQuitRequested: onQuitRequested,
                        ),
                    },
                  ),
                ),
              ),
            ),
          ],
        );
      },
    );
  }
}
