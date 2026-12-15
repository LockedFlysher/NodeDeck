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
            case .gpu:
                return !(store.probes[host.id]?.metrics?.gpus.isEmpty ?? true)
            }
        }
    }

    var body: some View {
        List(selection: $store.selectedHostId) {
            Section {
                accountHeaderButton
            }

            if let updInfo = store.updateState.availableInfo {
                Section {
                    Button {
                        showingUpdateSheet = true
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: "arrow.down.circle.fill")
                                .font(.title3)
                                .foregroundStyle(AppTheme.accent)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(L("Update Ready · v\(updInfo.latestVersion)", "发现新版本 v\(updInfo.latestVersion)"))
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(AppTheme.accent)
                                Text(L("Tap to download verified IPA", "点击一键下载校验并导入安装"))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(AppTheme.accent)
                        }
                        .padding(.vertical, 2)
                    }
                    .buttonStyle(.plain)
                }
            }

            Section {
                Picker("", selection: $store.sidebarFilter) {
                    Text("\(SidebarFilter.all.title) \(store.hosts.count)").tag(SidebarFilter.all)
                    Text("\(SidebarFilter.online.title) \(store.onlineCount)").tag(SidebarFilter.online)
                    Text("\(SidebarFilter.gpu.title) \(store.gpuHostCount)").tag(SidebarFilter.gpu)
                }
                .pickerStyle(.segmented)
                .listRowInsets(EdgeInsets(top: 6, leading: 10, bottom: 6, trailing: 10))
                .listRowBackground(Color.clear)
            }

            if filteredHosts.isEmpty {
                Section {
                    VStack(spacing: 10) {
                        Image(systemName: "display.trianglebadge.exclamationmark")
                            .font(.system(size: 30))
                            .foregroundStyle(.secondary)
                        Text(store.hosts.isEmpty ? L("No Hosts Yet", "暂无主机") : L("No Matching Hosts", "无匹配主机"))
                            .font(.headline)
                        Text(store.hosts.isEmpty
                            ? L("Sign in to your NodeDeck account to sync devices, or tap + to add a host.", "登录 NodeDeck 账号自动同步设备，或点击右上角 + 添加主机。")
                            : L("Try switching the filter or clearing your search.", "尝试切换筛选条件或清空搜索关键词。"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 20)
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
                                    store.togglePin(id: host.id)
                                } label: {
                                    Label(host.isPinned ? L("Unpin", "取消置顶") : L("Pin to Top", "置顶显示"), systemImage: host.isPinned ? "pin.slash" : "pin")
                                }
                                Button {
                                    UIPasteboard.general.string = host.sshCommandString
                                    store.showFeedback(L("Copied \(host.sshCommandString)", "已复制 \(host.sshCommandString)"))
                                } label: {
                                    Label(L("Copy SSH Command", "复制 SSH 命令"), systemImage: "doc.on.doc")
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
                } header: {
                    HStack(spacing: 8) {
                        Text(L("Hosts (\(filteredHosts.count))", "主机列表 (\(filteredHosts.count))"))
                        HStack(spacing: 3) {
                            Image(systemName: "cloud.fill").font(.system(size: 9))
                            Text(L("Cloud", "云端")).font(.system(size: 10, weight: .semibold))
                        }
                        .foregroundStyle(Color(red: 0.055, green: 0.647, blue: 0.914))
                        HStack(spacing: 3) {
                            Image(systemName: "terminal.fill").font(.system(size: 9))
                            Text("SSH").font(.system(size: 10, weight: .semibold))
                        }
                        .foregroundStyle(Color(red: 0.961, green: 0.620, blue: 0.043))
                        Spacer()
                        Text(L("\(store.onlineCount)/\(store.hosts.count) online", "\(store.onlineCount)/\(store.hosts.count) 在线"))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .searchable(text: $searchText, prompt: L("Search hosts or IPs", "搜索主机名或 IP"))
        .navigationTitle("NodeDeck")
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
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

                    Divider()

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
                    Image(systemName: "gearshape")
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    store.isShowingRemoteAssist = true
                } label: {
                    Image(systemName: "person.2.wave.2.fill")
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    store.isShowingCoopRooms = true
                } label: {
                    Image(systemName: "gamecontroller.fill")
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    showingAddHost = true
                } label: {
                    Image(systemName: "plus")
                }
            }
        }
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
        HStack(spacing: 12) {
            RoundedRectangle(cornerRadius: 2, style: .continuous)
                .fill(sourceAccent)
                .frame(width: 3, height: 34)

            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(sourceAccent.opacity(0.14))
                    .frame(width: 36, height: 36)
                Image(systemName: AppTheme.platformSymbol(host.platform))
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(sourceAccent)
            }

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 5) {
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
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(AppTheme.accent.opacity(0.16), in: Capsule())
                            .foregroundStyle(AppTheme.accent)
                    }
                }

                HStack(spacing: 5) {
                    HStack(spacing: 3) {
                        Image(systemName: isCloud ? "cloud.fill" : "terminal.fill")
                            .font(.system(size: 8))
                        Text(isCloud ? L("Cloud", "云端") : "SSH")
                            .font(.system(size: 9, weight: .semibold))
                            .lineLimit(1)
                    }
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1.5)
                    .background(sourceAccent.opacity(0.16), in: Capsule())
                    .foregroundStyle(sourceAccent)

                    Text(probe?.isMeshTunnel == true ? (host.virtualIP.isEmpty ? host.primaryDisplayAddress : host.virtualIP) : (probe?.activeAddress ?? host.primaryDisplayAddress))
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .layoutPriority(1)

                    if let route = displayRouteTag, !route.isEmpty {
                        Text(route)
                            .font(.system(size: 9.5, weight: .semibold))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(route.contains("LAN") || route == "Direct" ? AppTheme.info.opacity(0.16) : AppTheme.mesh.opacity(0.16), in: Capsule())
                            .foregroundStyle(route.contains("LAN") || route == "Direct" ? AppTheme.info : AppTheme.mesh)
                    }
                }
            }

            Spacer()

            VStack(alignment: .trailing, spacing: 3) {
                Circle()
                    .fill(statusColor)
                    .frame(width: 9, height: 9)
                if let rtt = displayRttMs {
                    Text("\(rtt)ms")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.secondary)
                } else if case .offline = probe?.state, meshPeer == nil {
                    Text(L("Offline", "离线"))
                        .font(.system(size: 9.5, weight: .medium))
                        .foregroundStyle(AppTheme.offline.opacity(0.85))
                }
            }
        }
        .padding(.vertical, 3)
        .saturation(isOffline ? 0.25 : 1.0)
        .opacity(isOffline ? 0.60 : 1.0)
        .listRowBackground(isOffline ? Color.secondary.opacity(0.035) : sourceAccent.opacity(0.055))
    }
}
