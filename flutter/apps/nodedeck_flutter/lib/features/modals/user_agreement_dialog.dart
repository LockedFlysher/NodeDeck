import 'dart:io' show Platform;

import 'package:flutter/foundation.dart' show kIsWeb;
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:nodedeck_client/nodedeck_client.dart';
import 'package:nodedeck_ui/nodedeck_ui.dart';

/// First-run User Agreement & Open-Source Attribution dialog (ZERO emoji —
/// pure crisp vector [NdIcon] glyphs).
Future<bool?> showUserAgreementDialog(
  BuildContext context, {
  required NdAppStore store,
  required NdToastController toasts,
  bool requireAcceptance = false,
  VoidCallback? onDeclineQuit,
}) {
  return showDialog<bool>(
    context: context,
    barrierDismissible: !requireAcceptance,
    builder: (ctx) => PopScope(
      canPop: !requireAcceptance,
      child: _UserAgreementDialog(
        store: store,
        toasts: toasts,
        requireAcceptance: requireAcceptance,
        onDeclineQuit: onDeclineQuit,
      ),
    ),
  );
}

class _UserAgreementDialog extends StatelessWidget {
  const _UserAgreementDialog({
    required this.store,
    required this.toasts,
    required this.requireAcceptance,
    this.onDeclineQuit,
  });

  final NdAppStore store;
  final NdToastController toasts;
  final bool requireAcceptance;
  final VoidCallback? onDeclineQuit;

  static const String _licensesUrl =
      'https://github.com/LockedFlysher/NodeDeck/blob/main/THIRD_PARTY_LICENSES.md';

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    final l10n = store.l10n;

    return NdDialog(
      icon: NdIconData.scale,
      title: l10n.t(
        'NodeDeck 用户须知、用户协议与开源致谢',
        'NodeDeck User Notice, Terms & Open-Source Credits',
      ),
      subtitle: 'Version ${NdAppStore.currentTermsVersion}',
      maxWidth: 560,
      maxHeight: 620,
      showCloseButton: !requireAcceptance,
      body: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          NdCard(
            padding: const EdgeInsets.all(12),
            borderColor: p.accent.withValues(alpha: 0.38),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    NdIcon(NdIconData.heartCode, size: 15, color: p.accent),
                    const SizedBox(width: 7),
                    Expanded(
                      child: Text(
                        l10n.t(
                          '一、开源软件集成与合规致谢',
                          '1. Open-Source Acknowledgments & License Compliance',
                        ),
                        style: NdTextStyles.ui(
                          fontSize: 13,
                          fontWeight: FontWeight.w600,
                          color: p.textPrimary,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 6),
                Text(
                  l10n.t(
                    'NodeDeck 怀着诚挚的敬意借用并集成了以下优秀开源项目（完整源码与许可声明详见仓库 LICENSE 与 THIRD_PARTY_LICENSES.md）：',
                    'NodeDeck respectfully builds upon and integrates the following open-source projects (see LICENSE and THIRD_PARTY_LICENSES.md):',
                  ),
                  style: NdTextStyles.ui(fontSize: 12, color: p.textSecondary, height: 1.45),
                ),
                const SizedBox(height: 10),
                _LicenseItem(
                  name: l10n.t('Sunshine（远程桌面被控端引擎）', 'Sunshine (Remote Desktop Host Engine)'),
                  license: 'GPL-3.0',
                  tone: NdBadgeTone.online,
                  description: l10n.t(
                    '内置无头被控端 nodedeck-host 基于开源 LizardByte/Sunshine 编译与适配。',
                    'Embedded headless remote desktop host engine built from LizardByte/Sunshine.',
                  ),
                ),
                const SizedBox(height: 8),
                _LicenseItem(
                  name: l10n.t('Moonlight / moonlight-common-c（串流协议）', 'Moonlight / moonlight-common-c'),
                  license: 'GPL-3.0',
                  tone: NdBadgeTone.online,
                  description: l10n.t(
                    '低延迟硬件加速串流协议集成开源 moonlight-stream 协议库。',
                    'Low-latency hardware-accelerated streaming protocol powered by moonlight-stream.',
                  ),
                ),
                const SizedBox(height: 8),
                _LicenseItem(
                  name: l10n.t('EasyTier（去中心化 P2P 虚拟局域网组网）', 'EasyTier (Decentralized P2P Mesh)'),
                  license: 'LGPL-3.0',
                  tone: NdBadgeTone.online,
                  description: l10n.t(
                    '跨网 UDP 打洞与朋友开黑虚拟局域网组网能力由纯 Rust 开源项目 EasyTier 驱动。',
                    'Pure-Rust P2P virtual LAN mesh networking and NAT traversal powered by EasyTier.',
                  ),
                ),
                const SizedBox(height: 8),
                _LicenseItem(
                  name: 'FFmpeg / SDL2 / libopus / OpenSSL',
                  license: 'GPL / LGPL · zlib · BSD · Apache-2.0',
                  tone: NdBadgeTone.neutral,
                  description: l10n.t(
                    '用于硬件视频编解码渲染、低延迟 Opus 语音与 TLS 加密通信。',
                    'Used for hardware video decode/render, low-latency Opus audio, and TLS encryption.',
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 10),
          NdCard(
            padding: const EdgeInsets.all(12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    NdIcon(NdIconData.shield, size: 15, color: p.accent),
                    const SizedBox(width: 7),
                    Expanded(
                      child: Text(
                        l10n.t(
                          '二、安全与隐私须知（同账号联机零越权）',
                          '2. Security & Privacy Notice (Zero Auto-Trust)',
                        ),
                        style: NdTextStyles.ui(
                          fontSize: 13,
                          fontWeight: FontWeight.w600,
                          color: p.textPrimary,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                _BulletPoint(
                  lead: l10n.t('合法授权使用：', 'Authorized Use Only: '),
                  body: l10n.t(
                    '仅限在本人拥有或已获设备所有者明确许可的设备上使用远程控制、文件传输、剪贴板同步与 SSH 功能，严禁任何未授权远程访问或违规用途。',
                    'Use remote desktop, file transfer, clipboard sync, and SSH strictly on devices you own or are explicitly authorized to access.',
                  ),
                ),
                const SizedBox(height: 6),
                _BulletPoint(
                  lead: l10n.t('联机零越权与本地访问密码：', 'Zero Auto-Trust & Local Access Password: '),
                  body: l10n.t(
                    '联机开黑仅共享 P2P 虚拟局域网通道。开启二次密码保护后，每台主机均强制校验仅存于本地的独立访问密码（永不上传服务器），随时可重置密码或撤销全部已授权设备。',
                    'LAN co-op shares only the P2P mesh channel. Secondary access passwords remain strictly local (never uploaded) and can be rotated or revoked anytime.',
                  ),
                ),
                const SizedBox(height: 6),
                _BulletPoint(
                  lead: l10n.t('本地隐私归属：', 'Local-First Privacy: '),
                  body: l10n.t(
                    '访问密码、已记住令牌与 SSH 私钥仅存于你本地设备，NodeDeck 不收集画面、文件或剪贴板数据。',
                    'Access passwords, remembered tokens, and SSH keys stay strictly on your device. NodeDeck never collects screen, file, or clipboard data.',
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 10),
          NdCard(
            padding: const EdgeInsets.all(12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    NdIcon(NdIconData.scale, size: 15, color: p.accent),
                    const SizedBox(width: 7),
                    Text(
                      l10n.t('三、用户协议与免责条款', '3. Terms of Use & Disclaimer'),
                      style: NdTextStyles.ui(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                        color: p.textPrimary,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 6),
                Text(
                  l10n.t(
                    '本软件按「现状（AS IS）」免费提供，不对因网络波动、系统/驱动差异或误操作造成的损失承担责任。点击同意即表示你已阅读并接受本用户须知、用户协议及上述开源软件许可证条款。',
                    'Provided "AS IS" without warranty of any kind. Clicking Accept confirms you accept these terms and acknowledge all upstream open-source licenses.',
                  ),
                  style: NdTextStyles.ui(fontSize: 12, color: p.textSecondary, height: 1.5),
                ),
              ],
            ),
          ),
        ],
      ),
      actions: [
        NdButton(
          icon: NdIconData.externalLink,
          label: l10n.t('查看开源许可', 'View Licenses'),
          variant: NdButtonVariant.secondary,
          onPressed: () {
            if (!kIsWeb && (Platform.isAndroid || Platform.isIOS)) {
              const MethodChannel('com.nodedeck.app/platform')
                  .invokeMethod<void>('openUrl', <String, Object>{'url': _licensesUrl})
                  .catchError((_) {});
            } else {
              store.openUrl(_licensesUrl).catchError((_) {});
            }
          },
        ),
        if (requireAcceptance) ...[
          if (kIsWeb || !Platform.isIOS)
            NdAsyncButton(
              label: l10n.t('不同意并退出', 'Decline & Quit'),
              variant: NdButtonVariant.danger,
              onPressed: () async {
                try {
                  await store.quitApp();
                } catch (_) {}
                onDeclineQuit?.call();
              },
            ),
          NdAsyncButton(
            icon: NdIconData.check,
            label: l10n.termsAccept,
            variant: NdButtonVariant.primary,
            onPressed: () async {
              try {
                await store.acceptTerms();
                toasts.ok(
                  l10n.t('已确认用户须知与开源合规声明，欢迎使用 NodeDeck', 'Terms accepted. Welcome to NodeDeck!'),
                );
                if (context.mounted) Navigator.of(context).pop(true);
              } catch (e) {
                toasts.err(e is EngineApiException ? e.message : e.toString());
              }
            },
          ),
        ] else
          NdButton(
            label: l10n.close,
            variant: NdButtonVariant.primary,
            onPressed: () => Navigator.of(context).pop(true),
          ),
      ],
    );
  }
}

class _LicenseItem extends StatelessWidget {
  const _LicenseItem({
    required this.name,
    required this.license,
    required this.tone,
    required this.description,
  });

  final String name;
  final String license;
  final NdBadgeTone tone;
  final String description;

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Wrap(
          spacing: 6,
          runSpacing: 4,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            Text(
              name,
              style: NdTextStyles.ui(
                fontSize: 12.5,
                fontWeight: FontWeight.w600,
                color: p.textPrimary,
              ),
            ),
            NdBadge(label: license, tone: tone, compact: true),
          ],
        ),
        const SizedBox(height: 2),
        Text(
          description,
          style: NdTextStyles.ui(fontSize: 11.5, color: p.textSecondary, height: 1.4),
        ),
      ],
    );
  }
}

class _BulletPoint extends StatelessWidget {
  const _BulletPoint({required this.lead, required this.body});

  final String lead;
  final String body;

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.only(top: 6, right: 7),
          child: Container(
            width: 4,
            height: 4,
            decoration: BoxDecoration(color: p.accent, shape: BoxShape.circle),
          ),
        ),
        Expanded(
          child: Text.rich(
            TextSpan(
              children: [
                TextSpan(
                  text: lead,
                  style: NdTextStyles.ui(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: p.textPrimary,
                    height: 1.45,
                  ),
                ),
                TextSpan(
                  text: body,
                  style: NdTextStyles.ui(
                    fontSize: 12,
                    color: p.textSecondary,
                    height: 1.45,
                  ),
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }
}
