import SwiftUI

struct ArchitectureGuideSheet: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section(L("Unified Architecture", "系统架构")) {
                    guideRow(
                        icon: "network",
                        title: L("Built-in EasyTier P2P Mesh", "内置 EasyTier P2P 组网"),
                        detail: L("Automatic virtual IP allocation, direct UDP hole punching, and low-latency relay fallback across LAN and WAN.", "自动分配虚拟内网 IP，局域网与跨网优先 UDP P2P 直连，受限网络自动中继回退。")
                    )
                    guideRow(
                        icon: "play.display",
                        title: L("Hardware Moonlight Streaming", "原生硬件加速串流"),
                        detail: L("Built-in moonlight-common-c protocol engine with VideoToolbox H.264/HEVC decoding, Opus low-latency audio, and multi-user Sunshine isolation.", "内置 moonlight-common-c 协议栈与 VideoToolbox 硬解，搭配 Opus 低延迟音频与 Linux 多用户独立虚拟屏隔离。")
                    )
                    guideRow(
                        icon: "terminal",
                        title: L("SSH Operations & Telemetry", "SSH 运维与实时监控"),
                        detail: L("Built-in SSH2 engine powering live CPU/Memory/Disk/Multi-GPU/Slurm/Process telemetry, interactive PTY terminal, local port forwarding, SFTP files, and bidirectional clipboard sync.", "内置 SSH2 引擎，提供 CPU/内存/磁盘/多卡 GPU/Slurm/进程监控、交互式终端、本地端口转发、SFTP 文件管理与剪贴板双向同步。")
                    )
                }

                Section(L("Open Source Licenses", "开源许可")) {
                    Text(L(
                        "NodeDeck first-party code is MIT-licensed. Embedded moonlight-common-c and Sunshine (nodedeck-host) are GPL-3.0. EasyTier is LGPL-3.0. libssh2, OpenSSL, and Opus follow their respective open-source licenses.",
                        "NodeDeck 一方代码采用 MIT 协议；内置串流协议 moonlight-common-c 与 Sunshine (nodedeck-host) 采用 GPL-3.0 协议；EasyTier 采用 LGPL-3.0 协议；libssh2、OpenSSL 与 Opus 遵循各自开源许可。"
                    ))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            }
            .navigationTitle(L("About NodeDeck", "关于 NodeDeck"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(L("Done", "完成")) { dismiss() }
                }
            }
        }
    }

    private func guideRow(icon: String, title: String, detail: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: icon)
                .font(.title3)
                .foregroundStyle(AppTheme.accent)
                .frame(width: 28)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.subheadline.weight(.semibold))
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 4)
    }
}
