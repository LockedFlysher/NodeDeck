import AppKit
import NodeDeckCore
import SwiftUI

enum UserAgreementPolicy {
    static let currentVersion = "2026-12-v1"
    static let storageKey = "nodedeck.acceptedTermsVersion"
}

struct UserAgreementSheet: View {
    @EnvironmentObject private var store: HostMonitor
    @ObservedObject private var l10n = AppLocalization.shared
    let requireAcceptance: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            // Header
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(AppTheme.accent.opacity(0.16))
                    Image(systemName: "doc.text.magnifyingglass")
                        .font(.system(size: 22, weight: .semibold))
                        .foregroundStyle(AppTheme.accent)
                }
                .frame(width: 44, height: 44)

                VStack(alignment: .leading, spacing: 2) {
                    Text(l10n.t("NodeDeck 用户须知、用户协议与开源致谢", "NodeDeck User Notice, Terms & Open-Source Credits"))
                        .font(.headline)
                    Text(l10n.t(
                        "首次使用前请仔细阅读以下安全合规须知与上游开源项目声明（版本 \(UserAgreementPolicy.currentVersion)）",
                        "Please review our terms of use, security guidelines, and open-source acknowledgments (\(UserAgreementPolicy.currentVersion))."
                    ))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
                Spacer()
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    sectionCard(
                        icon: "heart.text.square.fill",
                        title: l10n.t("一、开源软件借用与合规致谢", "1. Open-Source Acknowledgments & License Compliance"),
                        accent: AppTheme.accent
                    ) {
                        Text(l10n.t(
                            "NodeDeck 是一款开源跨端远程控制与局域网组网工作台。我们怀着诚挚的敬意，借用并集成了以下优秀的开源项目（完整源码与许可声明公开于 GitHub 仓库 LICENSE 与 THIRD_PARTY_LICENSES.md）：",
                            "NodeDeck respectfully builds upon and integrates the following open-source projects (full source code and license notices are published in LICENSE and THIRD_PARTY_LICENSES.md):"
                        ))
                        .font(.caption)
                        .foregroundStyle(.secondary)

                        creditRow(
                            name: "Sunshine (日 · 远程桌面被控端引擎)",
                            license: "GPL-3.0",
                            desc: l10n.t(
                                "NodeDeck 内置的无头远程桌面主机（nodedeck-host）基于 LizardByte/Sunshine 开源项目编译与适配。",
                                "Embedded headless remote desktop host engine built from LizardByte/Sunshine."
                            ),
                            url: "https://github.com/LizardByte/Sunshine"
                        )
                        creditRow(
                            name: "Moonlight / moonlight-common-c (月 · 串流客户端协议)",
                            license: "GPL-3.0",
                            desc: l10n.t(
                                "NodeDeck 五端低延迟硬件加速串流客户端借用并集成 moonlight-stream 开源协议库。",
                                "Low-latency streaming client protocol powered by moonlight-stream/moonlight-common-c."
                            ),
                            url: "https://github.com/moonlight-stream/moonlight-common-c"
                        )
                        creditRow(
                            name: "EasyTier (去中心化 P2P 虚拟局域网组网)",
                            license: "LGPL-3.0",
                            desc: l10n.t(
                                "NodeDeck 跨网 UDP 打洞与朋友联机虚拟局域网能力由纯 Rust 开源项目 EasyTier 驱动。",
                                "Pure-Rust decentralized P2P virtual LAN mesh networking powered by EasyTier."
                            ),
                            url: "https://github.com/EasyTier/EasyTier"
                        )
                        creditRow(
                            name: "FFmpeg / SDL2 / libopus / OpenSSL",
                            license: "GPL/LGPL · zlib · BSD · Apache-2.0",
                            desc: l10n.t(
                                "用于硬件视频解码渲染、低延迟 Opus 音频编解码与 TLS 加密通信。",
                                "Hardware video decoding/rendering, Opus audio codec, and TLS cryptography."
                            ),
                            url: "https://github.com/LockedFlysher/NodeDeck/blob/main/THIRD_PARTY_LICENSES.md"
                        )
                    }

                    sectionCard(
                        icon: "lock.shield.fill",
                        title: l10n.t("二、安全与隐私须知（同账号联机零越权）", "2. Security & Privacy Notice (Zero Auto-Trust)"),
                        accent: .green
                    ) {
                        bulletText(l10n.t(
                            "仅限合法授权设备：你承诺仅在本人拥有或已获得设备所有者明确书面/口头许可的设备上使用远程桌面、文件传输、剪贴板同步与 SSH 功能，严禁任何未经授权的入侵、监控或违法用途。",
                            "Authorized Devices Only: Use remote desktop, file transfer, clipboard sync, and SSH strictly on devices you own or have explicit permission to access."
                        ))
                        bulletText(l10n.t(
                            "同账号联机安全隔离：与朋友登录同一账号组建 MC / 僵尸毁灭工程等局域网联机时，仅共享虚拟局域网通道。每台主机均拥有仅存于本地的独立访问密码（永不上传服务器），请妥善保管该密码，切勿泄露给非信任人员；如需收回权限，可随时在「本机被控端设置」中重置密码或一键撤销全部已授权设备。",
                            "LAN Co-op Isolation: Sharing a mesh account with friends for LAN gaming does NOT grant remote control. Each host enforces a strictly local Access Password (never uploaded). Keep it private and reset/revoke anytime in Local Host Settings."
                        ))
                        bulletText(l10n.t(
                            "本地数据归属：本机访问密码、已记住的远端授权令牌、SSH 私钥均仅保存在你本地设备磁盘中，NodeDeck 不收集你的桌面画面、文件内容或剪贴板数据。",
                            "Local-First Privacy: Host access passwords, remembered tokens, and SSH keys remain strictly on your device. NodeDeck never collects screen video, files, or clipboard contents."
                        ))
                    }

                    sectionCard(
                        icon: "scale.3d",
                        title: l10n.t("三、用户协议与免责条款", "3. Terms of Use & Disclaimer"),
                        accent: .orange
                    ) {
                        bulletText(l10n.t(
                            "本软件按「现状（AS IS）」免费提供，不对因第三方网络波动、操作系统更新、显卡驱动差异或用户误操作引发的直接或间接损失承担责任。",
                            "This software is provided 'AS IS' without warranty of any kind. The authors are not liable for network outages, OS/driver incompatibilities, or data loss."
                        ))
                        bulletText(l10n.t(
                            "继续使用 NodeDeck 即表示你已阅读、理解并同意遵守本用户须知、用户协议以及上述开源项目的对应许可证条款。",
                            "By continuing to use NodeDeck, you agree to these terms and acknowledge the respective open-source licenses."
                        ))
                    }
                }
                .padding(.vertical, 2)
            }
            .frame(maxHeight: 370)

            Divider()

            HStack(spacing: 10) {
                Button {
                    if let url = URL(string: "https://github.com/LockedFlysher/NodeDeck/blob/main/THIRD_PARTY_LICENSES.md") {
                        NSWorkspace.shared.open(url)
                    }
                } label: {
                    Label(l10n.t("查看完整开源许可", "View Licenses"), systemImage: "arrow.up.right.square")
                }
                .buttonStyle(.bordered)

                Spacer()

                if requireAcceptance {
                    Button(role: .destructive) {
                        NSApplication.shared.terminate(nil)
                    } label: {
                        Text(l10n.t("不同意并退出", "Decline & Quit"))
                    }
                    .buttonStyle(.bordered)

                    Button {
                        store.acceptUserAgreement()
                    } label: {
                        Text(l10n.t("我已阅读并同意", "I Agree & Continue"))
                            .fontWeight(.semibold)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(AppTheme.accent)
                    .keyboardShortcut(.defaultAction)
                } else {
                    Button(l10n.t("关闭", "Close")) {
                        store.isShowingUserAgreementSheet = false
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(20)
        .frame(width: 580)
        .interactiveDismissDisabled(requireAcceptance)
    }

    private func sectionCard<Content: View>(
        icon: String,
        title: String,
        accent: Color,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 7) {
                Image(systemName: icon)
                    .foregroundStyle(accent)
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
            }
            content()
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(AppTheme.subtleBorder, lineWidth: 1)
        )
    }

    private func creditRow(name: String, license: String, desc: String, url: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(name)
                        .font(.system(size: 12, weight: .semibold))
                    Text(license)
                        .font(.system(size: 10, weight: .medium, design: .monospaced))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(AppTheme.accent.opacity(0.16)))
                        .foregroundStyle(AppTheme.accent)
                }
                Text(desc)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 6)
            Button {
                if let u = URL(string: url) { NSWorkspace.shared.open(u) }
            } label: {
                Image(systemName: "link")
                    .font(.caption)
            }
            .buttonStyle(.borderless)
            .help(url)
        }
        .padding(.vertical, 3)
    }

    private func bulletText(_ text: String) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Text("•")
                .font(.caption.weight(.bold))
                .foregroundStyle(.secondary)
            Text(text)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
