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
                        HostRowView(host: host, probe: store.probes[host.id])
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
                                    Task { await store.probeHost(host) }
                                } label: {
                                    Label(L("Refresh Host", "刷新状态"), systemImage: "arrow.clockwise")
                                }
                                Button {
                                    UIPasteboard.general.string = host.sshCommandString
                                    store.showFeedback(L("Copied \(host.sshCommandString)", "已复制 \(host.sshCommandString)"))
                                } label: {
                                    Label(L("Copy SSH Command", "复制 SSH 命令"), systemImage: "doc.on.doc")
                                }
                                if host.source == .manual {
                                    Divider()
                                    Button(role: .destructive) {
                                        store.deleteHost(id: host.id)
                                    } label: {
                                        Label(L("Delete Host", "删除主机"), systemImage: "trash")
                                    }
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
                                if host.source == .manual {
                                    Button(role: .destructive) {
                                        store.deleteHost(id: host.id)
                                    } label: {
                                        Label(L("Delete", "删除"), systemImage: "trash")
                                    }
                                }
                                Button {
                                    Task { await store.probeHost(host) }
                                } label: {
                                    Label(L("Probe", "探测"), systemImage: "arrow.clockwise")
                                }
                                .tint(AppTheme.accent)
                            }
                    }
                } header: {
                    HStack {
                        Text(L("Hosts (\(filteredHosts.count))", "主机列表 (\(filteredHosts.count))"))
                        Spacer()
                        Text(L("\(store.onlineCount)/\(store.hosts.count) online", "\(store.onlineCount)/\(store.hosts.count) 在线"))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .listStyle(.sidebar)
        .searchable(text: $searchText, prompt: L("Search hosts or IPs", "搜索主机名或 IP"))
        .refreshable {
            if store.account.isLoggedIn {
                await store.syncAccountNow(silent: true)
            }
            await store.probeAllHosts()
        }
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

                    Menu(L("Auto Refresh", "自动刷新周期")) {
                        refreshOption(L("Every 15s", "每 15 秒"), 15)
                        refreshOption(L("Every 30s", "每 30 秒"), 30)
                        refreshOption(L("Every 60s", "每 60 秒"), 60)
                        refreshOption(L("Manual", "仅手动"), 0)
                    }

                    Divider()

                    Button {
                        showingKeysAndImport = true
                    } label: {
                        Label(L("SSH Keys & Config Import", "SSH 密钥与配置导入"), systemImage: "key.fill")
                    }

                    Button {
                        Task { await store.probeAllHosts() }
                    } label: {
                        Label(L("Refresh All Hosts", "刷新全部主机"), systemImage: "arrow.clockwise")
                    }

                    Divider()

                    Button {
                        showingGuide = true
                    } label: {
                        Label(L("About NodeDeck", "关于 NodeDeck"), systemImage: "info.circle")
                    }
                } label: {
                    Image(systemName: "gearshape")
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
    }

    private func refreshOption(_ title: String, _ sec: Int) -> some View {
        Button {
            store.refreshIntervalSeconds = sec
        } label: {
            if store.refreshIntervalSeconds == sec {
                Label(title, systemImage: "checkmark")
            } else {
                Text(title)
            }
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

    private var statusColor: Color {
        switch probe?.state {
        case .online: return AppTheme.online
        case .probing: return AppTheme.warning
        case .offline: return host.controlPlaneOnline ? AppTheme.warning : AppTheme.offline
        default: return host.controlPlaneOnline ? AppTheme.online.opacity(0.65) : .secondary.opacity(0.45)
        }
    }

    var body: some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(AppTheme.avatarColor(for: host.alias).opacity(0.16))
                    .frame(width: 38, height: 38)
                Image(systemName: AppTheme.platformSymbol(host.platform))
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(AppTheme.avatarColor(for: host.alias))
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

                HStack(spacing: 6) {
                    Text(probe?.isMeshTunnel == true ? (host.virtualIP.isEmpty ? host.primaryDisplayAddress : host.virtualIP) : (probe?.activeAddress ?? host.primaryDisplayAddress))
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)

                    if let route = probe?.routeTag, !route.isEmpty {
                        Text(route)
                            .font(.system(size: 10, weight: .semibold))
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
                if let rtt = probe?.probeRttMs {
                    Text("\(rtt)ms")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.secondary)
                } else if host.source == .synced {
                    Image(systemName: "cloud")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(.vertical, 3)
    }
}
