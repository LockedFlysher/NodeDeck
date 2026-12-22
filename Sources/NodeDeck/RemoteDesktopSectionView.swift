import AppKit
import NodeDeckCore
import SwiftUI

struct RemoteDesktopSectionView: View {
    @EnvironmentObject private var store: HostMonitor
    @ObservedObject private var l10n = AppLocalization.shared
    let snapshot: HostSnapshot

    private var nativeSunshine: SunshineHostConfig? {
        store.sunshineConfig(for: snapshot.host)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 10) {
                SectionTitle(
                    title: l10n.t("远程桌面", "Remote Desktop"),
                    detail: nativeSunshine != nil
                        ? l10n.t("已就绪，点击即可直连", "Ready to connect")
                        : l10n.t("尚未配对", "Not paired yet")
                )

                Button {
                    store.presentHostProfile(for: snapshot.host)
                } label: {
                    Label(l10n.t("主机配置", "Host Settings"), systemImage: "server.rack")
                        .font(.caption.weight(.medium))
                        .lineLimit(1)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .fixedSize(horizontal: true, vertical: false)
                .help(l10n.t("高级设置：配置 Linux 多用户虚拟屏、GPU 与端口", "Advanced: configure Linux multi-user display, GPU, and port"))
            }

            if let native = nativeSunshine {
                nativeSunshineBanner(native)
            } else {
                unpairedSunshineBanner
            }
        }
        .sheet(isPresented: $store.isShowingSunshinePairSheet) {
            if let pairHost = store.sunshinePairTargetHost {
                SunshinePairSheet(host: pairHost)
                    .environmentObject(store)
            }
        }
        .sheet(isPresented: $store.isShowingHostProfileSheet) {
            if let targetHost = store.editingHostProfileTarget {
                HostProfileSheet(
                    host: targetHost,
                    initialProfile: store.hostProfile(for: targetHost)
                )
                .environmentObject(store)
            }
        }
    }

    private func nativeSunshineBanner(_ config: SunshineHostConfig) -> some View {
        let activeRes = store.streamResolution
        let activeRate = store.streamRefreshRate
        let autoBitrateMbps = StreamQualityMath.recommendedBitrateKbps(
            width: activeRes.width,
            height: activeRes.height,
            fps: activeRate.fps
        ) / 1_000

        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 14) {
                ZStack {
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(AppTheme.accent.opacity(0.14))
                    Image(systemName: "sun.max.fill")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(AppTheme.accent)
                }
                .frame(width: 38, height: 38)

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(snapshot.host.alias)
                            .font(.system(size: 13.5, weight: .semibold))
                        readyPill
                    }
                    Text("\(config.address):\(config.httpPort)")
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 8)

                HStack(spacing: 6) {
                    Menu {
                        ForEach(StreamResolutionPreset.allCases) { preset in
                            Button(l10n.t(
                                "\(preset.label) @ \(activeRate.label) 串流",
                                "Stream \(preset.label) @ \(activeRate.label)"
                            )) {
                                store.launchNativeMoonlightStream(
                                    hostAlias: snapshot.host.alias,
                                    address: config.address,
                                    httpPort: config.httpPort,
                                    width: preset.width,
                                    height: preset.height,
                                    fps: activeRate.fps
                                )
                            }
                        }
                        Button(l10n.t(
                            "\(activeRes.label) @ \(activeRate.label) + 匹配客户端比例（铺满屏幕）",
                            "Stream \(activeRes.label) @ \(activeRate.label) + Match Client Aspect (Fill)"
                        )) {
                            store.launchNativeMoonlightStream(
                                hostAlias: snapshot.host.alias,
                                address: config.address,
                                httpPort: config.httpPort,
                                width: activeRes.width,
                                height: activeRes.height,
                                fps: activeRate.fps,
                                enablePrivacyScreen: false,
                                enableVirtualDisplay: true,
                                virtualDisplayMode: .matchClient
                            )
                        }
                        Button(l10n.t(
                            "\(activeRes.label) @ \(activeRate.label) + 隐私屏模式",
                            "Stream \(activeRes.label) @ \(activeRate.label) + Privacy Screen"
                        )) {
                            store.launchNativeMoonlightStream(
                                hostAlias: snapshot.host.alias,
                                address: config.address,
                                httpPort: config.httpPort,
                                width: activeRes.width,
                                height: activeRes.height,
                                fps: activeRate.fps,
                                enablePrivacyScreen: true
                            )
                        }
                        Button(l10n.t(
                            "\(activeRes.label) @ \(activeRate.label) + 独立虚拟显示器",
                            "Stream \(activeRes.label) @ \(activeRate.label) + Isolated Virtual Display"
                        )) {
                            store.launchNativeMoonlightStream(
                                hostAlias: snapshot.host.alias,
                                address: config.address,
                                httpPort: config.httpPort,
                                width: activeRes.width,
                                height: activeRes.height,
                                fps: activeRate.fps,
                                enablePrivacyScreen: true,
                                enableVirtualDisplay: true
                            )
                        }
                        Menu(l10n.t("刷新率串流", "Stream Refresh Rate")) {
                            ForEach(StreamRefreshRate.allCases) { rate in
                                Button("\(activeRes.label) @ \(rate.label)") {
                                    store.launchNativeMoonlightStream(
                                        hostAlias: snapshot.host.alias,
                                        address: config.address,
                                        httpPort: config.httpPort,
                                        width: activeRes.width,
                                        height: activeRes.height,
                                        fps: rate.fps
                                    )
                                }
                            }
                        }
                        Divider()
                        Button(l10n.t("打开宿主机 Web 管理台", "Open Host Web UI")) {
                            if let url = URL(string: config.webUIURLString) {
                                NSWorkspace.shared.open(url)
                            }
                        }
                        Button(l10n.t("取消配对", "Unpair Host"), role: .destructive) {
                            store.removeSunshineHostConfig(config)
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                            .font(.system(size: 13))
                            .foregroundStyle(.secondary)
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()

                    Menu {
                        ForEach(VirtualDisplayPlacement.allCases, id: \.self) { pos in
                            Button {
                                store.secondaryDisplayPlacement = pos
                                store.launchWirelessSecondaryDisplay(
                                    hostAlias: snapshot.host.alias,
                                    address: config.address,
                                    httpPort: config.httpPort,
                                    placement: pos
                                )
                            } label: {
                                Label(
                                    l10n.t("扩展到主屏\(pos.zhLabel)", "Extend to \(pos.enLabel)"),
                                    systemImage: store.secondaryDisplayPlacement == pos ? "checkmark" : "display.2"
                                )
                            }
                        }
                    } label: {
                        Label(l10n.t("无线副屏", "Side Display"), systemImage: "display.2")
                            .lineLimit(1)
                    } primaryAction: {
                        store.launchWirelessSecondaryDisplay(
                            hostAlias: snapshot.host.alias,
                            address: config.address,
                            httpPort: config.httpPort
                        )
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help(l10n.t(
                        "将本机作为远端主机的无线扩展副屏（主屏\(store.secondaryDisplayPlacement.zhLabel)，自动匹配本屏分辨率与刷新率）",
                        "Use this Mac as a wireless extended secondary display (\(store.secondaryDisplayPlacement.enLabel) of host main display)"
                    ))

                    Button {
                        store.launchNativeMoonlightStream(
                            hostAlias: snapshot.host.alias,
                            address: config.address,
                            httpPort: config.httpPort
                        )
                    } label: {
                        Label(l10n.t("连接桌面", "Stream Desktop"), systemImage: "play.display")
                            .lineLimit(1)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(AppTheme.accent)
                    .controlSize(.small)
                    .help(l10n.t(
                        "打开内置硬件加速远程桌面窗口 (\(activeRes.label) @ \(activeRate.label))",
                        "Open built-in hardware-accelerated desktop stream (\(activeRes.label) @ \(activeRate.label))"
                    ))
                }
                .fixedSize(horizontal: true, vertical: false)
            }

            Divider()

            HStack(spacing: 12) {
                HStack(spacing: 6) {
                    Text(l10n.t("分辨率", "Res"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize()
                    Picker(l10n.t("分辨率", "Resolution"), selection: $store.streamResolution) {
                        ForEach(StreamResolutionPreset.allCases) { preset in
                            Text(preset.label).tag(preset)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .controlSize(.small)
                    .frame(maxWidth: 268)
                }

                HStack(spacing: 6) {
                    Text(l10n.t("帧率", "FPS"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize()
                    Picker(l10n.t("刷新率", "Refresh Rate"), selection: $store.streamRefreshRate) {
                        ForEach(StreamRefreshRate.allCases) { rate in
                            Text(rate.label).tag(rate)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .controlSize(.small)
                    .frame(maxWidth: 228)
                }

                Spacer(minLength: 4)

                Text("\(autoBitrateMbps) Mbps")
                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .fixedSize()
                    .help(l10n.t(
                        "根据分辨率与刷新率自动匹配推荐串流码率",
                        "Recommended video bitrate auto-scaled for resolution and refresh rate"
                    ))
            }
        }
        .padding(13)
        .cardBackground()
    }

    private var readyPill: some View {
        let color = AppTheme.statusColor(.online)
        return Text(l10n.t("已配对", "Ready"))
            .font(.system(size: 9.5, weight: .semibold))
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .foregroundStyle(color)
            .padding(.horizontal, 6)
            .padding(.vertical, 1.5)
            .background(
                Capsule(style: .continuous)
                    .fill(color.opacity(0.14))
            )
    }

    private var unpairedSunshineBanner: some View {
        HStack(spacing: 12) {
            Image(systemName: "sun.max")
                .font(.system(size: 18))
                .foregroundStyle(.secondary)

            VStack(alignment: .leading, spacing: 2) {
                Text(l10n.t("同账号设备一键直连", "One-Click Direct Connect"))
                    .font(.system(size: 12.5, weight: .medium))
                Text(l10n.t(
                    "点击「连接桌面」自动完成加密证书配对并直连（若对方开启了二级访问密码，将自动提示验证）。",
                    "Click Stream Desktop to pair and connect automatically (prompts only if the host enabled a secondary password)."
                ))
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(2)
            }

            Spacer(minLength: 8)

            Button(l10n.t("连接桌面", "Stream Desktop")) {
                let targetAddr = snapshot.host.hostName.isEmpty ? snapshot.host.alias : snapshot.host.hostName
                store.launchNativeMoonlightStream(
                    hostAlias: snapshot.host.alias,
                    address: targetAddr,
                    httpPort: 47989
                )
            }
            .buttonStyle(.borderedProminent)
            .tint(AppTheme.accent)
            .controlSize(.small)
        }
        .padding(13)
        .cardBackground()
    }
}
