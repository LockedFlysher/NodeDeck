import SwiftUI
import UIKit

struct HostListView: View {
    @EnvironmentObject var store: AppStore
    @ObservedObject private var i18n = LocalizationStore.shared

    @Binding var showingAddHost: Bool
    @Binding var showingAccountSheet: Bool
    @State private var searchText = ""
    @State private var showingKeysAndImport = false
    @State private var showingGuide = false
    @State private var showingUpdateSheet = false

    private var filteredHosts: [HostRecord] {
        let base = store.sortedHosts
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        return base.filter { host in
            if !q.isEmpty {
                let hit = host.alias.localizedCaseInsensitiveContains(q)
                    || host.address.localizedCaseInsensitiveContains(q)
                    || host.virtualIP.localizedCaseInsensitiveContains(q)
                    || host.sshUser.localizedCaseInsensitiveContains(q)
                    || host.lanIPs.contains(where: { $0.localizedCaseInsensitiveContains(q) })
                guard hit else { return false }
            }
            switch store.sidebarFilter {
            case .all:
                return true
            case .online:
                return store.isHostOnline(host)
            case .paired:
                if let info = store.probes[host.id]?.serverInfo, info.pairVerified {
                    return info.pairStatus
                }
                return host.isPaired || host.sunshineEnabled
            case .gpu:
                return !(store.probes[host.id]?.metrics?.gpus.isEmpty ?? true)
            }
        }
    }

    private var pairedCount: Int {
        store.hosts.filter { h in
            if let info = store.probes[h.id]?.serverInfo, info.pairVerified {
                return info.pairStatus
            }
            return h.isPaired || h.sunshineEnabled
        }.count
    }

    var body: some View {
        VStack(spacing: 0) {
            // Compact Brand Header (1:1 macOS SidebarView & Windows/Linux desktop)
            HStack(spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(AppTheme.accent)
                        .frame(width: 28, height: 28)
                    Image(systemName: "terminal.fill")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(.white)
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text("NodeDeck")
                        .font(.system(size: 15, weight: .bold))
                    HStack(spacing: 4) {
                        Circle()
                            .fill(store.onlineCount > 0 ? AppTheme.online : AppTheme.offline)
                            .frame(width: 6, height: 6)
                        Text(L("\(store.onlineCount)/\(store.hosts.count) online", "\(store.onlineCount)/\(store.hosts.count) 在线"))
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                Button {
                    showingAccountSheet = true
                } label: {
                    Image(systemName: store.account.isLoggedIn ? "person.crop.circle.badge.checkmark" : "person.crop.circle")
                        .font(.system(size: 17))
                        .foregroundStyle(store.account.isLoggedIn ? AppTheme.accent : .secondary)
                }
                .buttonStyle(.plain)
                .frame(width: 30, height: 30)
                .contentShape(Rectangle())

                Button {
                    showingAddHost = true
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .frame(width: 30, height: 30)
                .contentShape(Rectangle())
            }
            .padding(.horizontal, 14)
            .padding(.top, 10)
            .padding(.bottom, 8)

            // Always-visible compact search field (1:1 macOS / Windows)
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                TextField(L("Search hosts or IPs", "搜索主机名或 IP"), text: $searchText)
                    .font(.system(size: 13))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                if !searchText.isEmpty {
                    Button {
                        searchText = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 13))
                            .foregroundStyle(.tertiary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(AppTheme.cardBackground, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(AppTheme.subtleBorder, lineWidth: 0.6))
            .padding(.horizontal, 12)
            .padding(.bottom, 8)

            // 4-Pill Unified Filter Bar (All / Online / Paired / GPU)
            HStack(spacing: 4) {
                sidebarFilterChip(.all, count: store.hosts.count)
                sidebarFilterChip(.online, count: store.onlineCount)
                sidebarFilterChip(.paired, count: pairedCount)
                sidebarFilterChip(.gpu, count: store.gpuHostCount)
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 6)

            // Compact Source Legend (1:1 macOS)
            HStack(spacing: 10) {
                HStack(spacing: 3) {
                    Image(systemName: "cloud.fill").font(.system(size: 9))
                    Text(L("Cloud", "云端设备")).font(.system(size: 10.5, weight: .medium))
                }
                .foregroundStyle(Color(red: 0.055, green: 0.647, blue: 0.914))
                HStack(spacing: 3) {
                    Image(systemName: "terminal.fill").font(.system(size: 9))
                    Text(L("Local SSH", "本地 SSH")).font(.system(size: 10.5, weight: .medium))
                }
                .foregroundStyle(Color(red: 0.961, green: 0.620, blue: 0.043))
                Spacer()
                if store.account.isLoggedIn {
                    meshMiniPill
                }
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 6)

            Divider()

            // Main Host List
            List(selection: $store.selectedHostId) {
                if let updInfo = store.updateState.availableInfo {
                    Section {
                        Button {
                            showingUpdateSheet = true
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: "arrow.down.circle.fill")
                                    .foregroundStyle(AppTheme.accent)
                                Text(L("Update v\(updInfo.latestVersion)", "发现新版本 v\(updInfo.latestVersion)"))
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(AppTheme.accent)
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .font(.caption2)
                                    .foregroundStyle(AppTheme.accent)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }

                if filteredHosts.isEmpty {
                    Section {
                        VStack(spacing: 8) {
                            Image(systemName: "display.trianglebadge.exclamationmark")
                                .font(.system(size: 26))
                                .foregroundStyle(.secondary)
                            Text(store.hosts.isEmpty ? L("No Hosts Yet", "暂无主机") : L("No Matching Hosts", "无匹配主机"))
                                .font(.subheadline.weight(.semibold))
                            Text(store.hosts.isEmpty
                                ? L("Sign in or tap + to add a host.", "登录账号自动同步设备，或点击右上角 + 添加主机。")
                                : L("Try switching the filter or clearing your search.", "尝试切换筛选条件或清空搜索关键词。"))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 16)
                    }
                } else {
                    Section {
                        ForEach(filteredHosts) { host in
                            HostRowView(
                                host: host,
                                probe: store.probes[host.id],
                                meshPeer: store.mesh.peer(forVirtualIP: host.virtualIP, alias: host.alias)
                            )
                                .contentShape(Rectangle())
                                .onTapGesture {
                                    store.selectedHostId = host.id
                                }
                                .tag(host.id)
                                .contextMenu {
                                    Button {
                                        store.selectedHostId = host.id
                                        store.startStream(for: host)
                                    } label: {
                                        Label(L("Connect Remote Desktop", "连接远程桌面"), systemImage: "play.display")
                                    }
                                    Button {
                                        store.selectedHostId = host.id
                                        Task { _ = try? await store.activateRemoteHost(host) }
                                    } label: {
                                        Label(L("Wake Host", "唤醒主机"), systemImage: "bolt.fill")
                                    }
                                    Divider()
                                    Button {
                                        store.togglePin(id: host.id)
                                    } label: {
                                        Label(host.isPinned ? L("Unpin", "取消置顶") : L("Pin to Top", "置顶显示"), systemImage: host.isPinned ? "pin.slash" : "pin")
                                    }
                                    Divider()
                                    Button {
                                        UIPasteboard.general.string = host.sshCommandString
                                        store.showFeedback(L("Copied \(host.sshCommandString)", "已复制 \(host.sshCommandString)"))
                                    } label: {
                                        Label(L("Copy SSH Command", "复制 SSH 命令"), systemImage: "doc.on.doc")
                                    }
                                    Button {
                                        UIPasteboard.general.string = host.primaryDisplayAddress
                                        store.showFeedback(L("Copied \(host.primaryDisplayAddress)", "已复制 \(host.primaryDisplayAddress)"))
                                    } label: {
                                        Label(L("Copy Host Address", "复制主机地址"), systemImage: "network")
                                    }
                                    Divider()
                                    Button(role: .destructive) {
                                        store.deleteHost(id: host.id)
                                    } label: {
                                        Label(
                                            host.source == .synced
                                                ? L("Delete (Sync to Cloud)", "删除设备（同步云端）")
                                                : L("Delete Host", "删除本地主机"),
                                            systemImage: "trash"
                                        )
                                    }
                                }
                                .swipeActions(edge: .leading, allowsFullSwipe: true) {
                                    Button {
                                        store.togglePin(id: host.id)
                                    } label: {
                                        Label(
                                            host.isPinned ? L("Unpin", "取消置顶") : L("Pin", "置顶"),
                                            systemImage: host.isPinned ? "pin.slash" : "pin"
                                        )
                                    }
                                    .tint(AppTheme.warning)
                                }
                                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                    Button(role: .destructive) {
                                        store.deleteHost(id: host.id)
                                    } label: {
                                        Label(
                                            host.source == .synced ? L("Delete Cloud", "删云端") : L("Delete", "删除"),
                                            systemImage: "trash"
                                        )
                                    }
                                }
                        }
                    }
                }
            }
            .listStyle(.plain)

            // Bottom Primary Navigation Bar (1:1 macOS SidebarView & Windows/Linux desktop!)
            Divider()
            VStack(spacing: 0) {
                sidebarBottomNavButton(
                    icon: "gamecontroller.fill",
                    title: L("Co-op Rooms", "游戏联机"),
                    dotColor: nil
                ) {
                    store.isShowingCoopRooms = true
                }
                Divider().padding(.leading, 36)
                sidebarBottomNavButton(
                    icon: "person.2.wave.2.fill",
                    title: L("Remote Assistance", "远程协助"),
                    dotColor: nil
                ) {
                    store.isShowingRemoteAssist = true
                }
                Divider().padding(.leading, 36)
                Menu {
                    Picker(L("Appearance", "外观模式"), selection: $i18n.appearance) {
                        ForEach(AppAppearance.allCases) { mode in
                            Text(mode.displayName).tag(mode)
                        }
                    }
                    Picker(L("Language", "语言"), selection: $i18n.language) {
                        ForEach(AppLanguage.allCases) { lang in
                            Text(lang.displayName).tag(lang)
                        }
                    }
                    Divider()
                    Button {
                        showingKeysAndImport = true
                    } label: {
                        Label(L("SSH Keys & Config Import", "SSH 密钥与配置导入"), systemImage: "key.fill")
                    }
                    Button {
                        showingUpdateSheet = true
                        if store.updateState.availableInfo == nil && !store.updateState.isBusy {
                            store.checkForUpdates(userInitiated: true)
                        }
                    } label: {
                        Label(
                            L("Check for Updates (v\(AppUpdaterCore.currentAppVersion()))", "检查更新 (v\(AppUpdaterCore.currentAppVersion()))"),
                            systemImage: "arrow.down.circle"
                        )
                    }
                    Button {
                        showingGuide = true
                    } label: {
                        Label(L("About NodeDeck", "关于 NodeDeck"), systemImage: "info.circle")
                    }
                    Button {
                        store.isShowingUserAgreement = true
                    } label: {
                        Label(L("Terms & Open-Source Credits", "用户须知与开源致谢"), systemImage: "doc.text.magnifyingglass")
                    }
                } label: {
                    HStack(spacing: 9) {
                        Image(systemName: "gearshape.fill")
                            .font(.system(size: 13))
                            .foregroundStyle(.secondary)
                            .frame(width: 18)
                        Text(L("Settings & Updates", "设置与更新"))
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(.primary)
                        Spacer()
                        Text("v\(AppUpdaterCore.currentAppVersion())")
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(.tertiary)
                        Image(systemName: "chevron.right")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.tertiary)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .background(AppTheme.groupedBackground.opacity(0.6))
        }
        .navigationBarHidden(true)
        .sheet(isPresented: $showingKeysAndImport) {
            SSHKeysAndImportSheet()
        }
        .sheet(isPresented: $showingGuide) {
            ArchitectureGuideSheet()
        }
        .sheet(isPresented: $showingUpdateSheet) {
            UpdateSheet()
        }
    }

    private func sidebarFilterChip(_ filter: SidebarFilter, count: Int) -> some View {
        let active = store.sidebarFilter == filter
        return Button {
            store.sidebarFilter = filter
        } label: {
            Text("\(filter.title) \(count)")
                .font(.system(size: 11, weight: active ? .semibold : .medium))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 5)
                .background(
                    active ? AppTheme.accent.opacity(0.16) : Color.secondary.opacity(0.08),
                    in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                )
                .foregroundStyle(active ? AppTheme.accent : .secondary)
        }
        .buttonStyle(.plain)
    }

    private func sidebarBottomNavButton(icon: String, title: String, dotColor: Color?, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 9) {
                Image(systemName: icon)
                    .font(.system(size: 13))
                    .foregroundStyle(AppTheme.accent)
                    .frame(width: 18)
                Text(title)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.primary)
                Spacer()
                if let dotColor {
                    Circle().fill(dotColor).frame(width: 7, height: 7)
                }
                Image(systemName: "chevron.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var accountHeaderButton: some View {
        Button {
            showingAccountSheet = true
        } label: {
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(store.account.isLoggedIn ? AppTheme.accent : Color.secondary.opacity(0.2))
                        .frame(width: 38, height: 38)
                    Image(systemName: store.account.isLoggedIn ? "person.crop.circle.badge.checkmark" : "person.crop.circle")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(store.account.isLoggedIn ? .white : .secondary)
                }

                VStack(alignment: .leading, spacing: 2) {
                    if store.account.isLoggedIn {
                        HStack(spacing: 6) {
                            Text(store.account.username)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.primary)
                            meshMiniPill
                        }
                        Text(store.account.virtualIp.isEmpty ? L("Controller", "主控端") : "Mesh \(store.account.virtualIp)")
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                    } else {
                        Text(L("Account", "账号"))
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                        Text(L("Sign in to sync hosts & mesh", "登录同步主机与组网"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Spacer()

                if store.isSyncingAccount {
                    ProgressView()
                        .scaleEffect(0.8)
                } else {
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
            }
            .padding(.vertical, 4)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private var meshMiniPill: some View {
        switch store.mesh.state {
        case .connected(let count):
            Text(L("\(count) peers", "\(count) 节点"))
                .font(.system(size: 10, weight: .semibold))
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(AppTheme.online.opacity(0.16), in: Capsule())
                .foregroundStyle(AppTheme.online)
        case .connecting:
            Text(L("Mesh…", "组网中…"))
                .font(.system(size: 10, weight: .semibold))
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(AppTheme.warning.opacity(0.16), in: Capsule())
                .foregroundStyle(AppTheme.warning)
        case .error:
            Text(L("Mesh Err", "组网异常"))
                .font(.system(size: 10, weight: .semibold))
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(AppTheme.offline.opacity(0.16), in: Capsule())
                .foregroundStyle(AppTheme.offline)
        case .stopped:
            EmptyView()
        }
    }
}

private struct HostRowView: View {
    let host: HostRecord
    let probe: HostProbeSnapshot?
    let meshPeer: MeshPeerTransport?

    private var isCloud: Bool {
        host.source == .synced
    }

    private var isOffline: Bool {
        if isOnline { return false }
        if case .probing = probe?.state { return false }
        return true
    }

    private var sourceAccent: Color {
        if isOffline {
            return Color.secondary.opacity(0.45)
        }
        return isCloud
            ? Color(red: 0.055, green: 0.647, blue: 0.914) // Sky Blue (#0ea5e9) for Cloud devices
            : Color(red: 0.961, green: 0.620, blue: 0.043) // Warm Amber (#f59e0b) for Local SSH devices
    }

    private var isOnline: Bool {
        if case .online = probe?.state { return true }
        return meshPeer != nil
    }

    private var statusColor: Color {
        if isOnline { return AppTheme.online }
        if case .probing = probe?.state { return AppTheme.warning }
        if case .offline = probe?.state { return AppTheme.offline }
        return .secondary.opacity(0.45)
    }

    private var displayRouteTag: String? {
        if let route = probe?.routeTag, !route.isEmpty { return route }
        return meshPeer?.shortBadge
    }

    private var displayRttMs: Int? {
        if let rtt = probe?.probeRttMs { return rtt }
        if let lat = meshPeer?.latencyMs, lat > 0 { return max(1, Int(lat.rounded())) }
        return nil
    }

    var body: some View {
        HStack(spacing: 9) {
            RoundedRectangle(cornerRadius: 2, style: .continuous)
                .fill(sourceAccent)
                .frame(width: 3, height: 32)

            ZStack {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(sourceAccent.opacity(0.14))
                    .frame(width: 32, height: 32)
                Image(systemName: AppTheme.platformSymbol(host.platform))
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(sourceAccent)
            }

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 4) {
                    if host.isPinned {
                        Image(systemName: "pin.fill")
                            .font(.system(size: 10))
                            .foregroundStyle(AppTheme.warning)
                    }
                    Text(host.alias)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(isOffline ? .secondary : .primary)
                        .lineLimit(1)
                    if let gpus = probe?.metrics?.gpus, !gpus.isEmpty {
                        Text("\(gpus.count) GPU")
                            .font(.system(size: 9, weight: .semibold))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(AppTheme.accent.opacity(0.16), in: Capsule())
                            .foregroundStyle(AppTheme.accent)
                    }
                    if let info = probe?.serverInfo, info.currentGame != 0 {
                        Text(L("In Use", "控制中"))
                            .font(.system(size: 9, weight: .semibold))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(AppTheme.warning.opacity(0.18), in: Capsule())
                            .foregroundStyle(AppTheme.warning)
                    }
                }

                HStack(spacing: 4) {
                    HStack(spacing: 2) {
                        Image(systemName: isCloud ? "cloud.fill" : "terminal.fill")
                            .font(.system(size: 7.5))
                        Text(isCloud ? L("Cloud", "云端") : "SSH")
                            .font(.system(size: 8.5, weight: .semibold))
                            .lineLimit(1)
                    }
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
                    .background(sourceAccent.opacity(0.16), in: Capsule())
                    .foregroundStyle(sourceAccent)

                    Text(probe?.isMeshTunnel == true ? (host.virtualIP.isEmpty ? host.primaryDisplayAddress : host.virtualIP) : (probe?.activeAddress ?? host.primaryDisplayAddress))
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.82)
                        .layoutPriority(1)

                    if let route = displayRouteTag, !route.isEmpty {
                        Text(route)
                            .font(.system(size: 8.5, weight: .semibold))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(route.contains("LAN") || route == "Direct" ? AppTheme.info.opacity(0.16) : AppTheme.mesh.opacity(0.16), in: Capsule())
                            .foregroundStyle(route.contains("LAN") || route == "Direct" ? AppTheme.info : AppTheme.mesh)
                    }
                }
            }

            Spacer(minLength: 4)

            VStack(alignment: .trailing, spacing: 3) {
                Circle()
                    .fill(statusColor)
                    .frame(width: 8, height: 8)
                if let rtt = displayRttMs {
                    Text("\(rtt)ms")
                        .font(.system(size: 9.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: true, vertical: false)
                } else if case .offline = probe?.state, meshPeer == nil {
                    Text(L("Offline", "离线"))
                        .font(.system(size: 9.5, weight: .medium))
                        .foregroundStyle(AppTheme.offline.opacity(0.85))
                        .fixedSize(horizontal: true, vertical: false)
                }
            }
        }
        .padding(.vertical, 3)
        .saturation(isOffline ? 0.25 : 1.0)
        .opacity(isOffline ? 0.60 : 1.0)
        .listRowBackground(isOffline ? Color.secondary.opacity(0.035) : sourceAccent.opacity(0.055))
    }
}
