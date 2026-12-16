import NodeDeckCore
import SwiftUI

struct ContentView: View {
    @EnvironmentObject private var store: HostMonitor
    @ObservedObject private var l10n = AppLocalization.shared
    @State private var searchText = ""
    @FocusState private var searchFocused: Bool

    var body: some View {
        HSplitView {
            SidebarView(searchText: $searchText, searchFocused: $searchFocused)
                .frame(minWidth: 236, idealWidth: 286, maxWidth: 360)

            DetailPane(searchText: searchText)
                .frame(minWidth: 460)
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .background(
            Group {
                Button("") {
                    searchFocused = true
                }
                .keyboardShortcut("f", modifiers: .command)
                .hidden()

                Button("") {
                    store.presentAddHost()
                }
                .keyboardShortcut("n", modifiers: .command)
                .hidden()
            }
        )
        .sheet(isPresented: $store.isShowingHostEditorSheet) {
            if let draft = store.editingHostDraft {
                HostEditorSheet(
                    initialDraft: draft,
                    existingHost: store.editingHostTarget
                )
                .environmentObject(store)
            }
        }
        .sheet(isPresented: $store.isShowingUpdateSheet) {
            UpdateSheet()
                .environmentObject(store)
        }
        .sheet(isPresented: $store.isShowingUserAgreementSheet) {
            UserAgreementSheet(requireAcceptance: !store.hasAcceptedUserAgreement)
                .environmentObject(store)
        }
        .sheet(item: $store.pendingHostAccessRequest) { req in
            HostAccessPromptSheet(request: req)
                .environmentObject(store)
        }
        .alert(
            l10n.t("删除设备 \"\(store.hostPendingDeletion?.alias ?? "")\"？", "Delete Device \"\(store.hostPendingDeletion?.alias ?? "")\"?"),
            isPresented: Binding(
                get: { store.hostPendingDeletion != nil },
                set: { if !$0 { store.hostPendingDeletion = nil } }
            ),
            presenting: store.hostPendingDeletion
        ) { host in
            Button(l10n.t("删除设备", "Delete Device"), role: .destructive) {
                store.confirmDeleteHost(host, removeAssociatedData: true)
            }
            Button(l10n.t("取消", "Cancel"), role: .cancel) {
                store.hostPendingDeletion = nil
            }
        } message: { host in
            let mountCount = store.mountItems(for: host).filter { $0.config != nil }.count
            let forwardCount = store.portForwardItems(for: host).count
            let isCloud = store.isCloudDevice(host)
            let extra = (mountCount > 0 || forwardCount > 0)
                ? l10n.t(
                    " 同时会移除该设备关联的 \(mountCount) 个挂载与 \(forwardCount) 条端口转发配置。",
                    " This will also remove \(mountCount) saved mount(s) and \(forwardCount) port forward(s) for this device."
                )
                : ""
            if isCloud {
                Text(l10n.t(
                    "这是云端账号同步设备。确认后将同时从云端账号设备列表中永久删除（不会再自动同步回来），并移除本地 SSH 配置。\(extra)",
                    "This is a Cloud-synced device. Deleting it will permanently revoke it from your Cloud account (so it won't re-sync) and remove its local entry.\(extra)"
                ))
            } else {
                Text(l10n.t(
                    "此操作将从本地 ~/.ssh/config 中移除 \"Host \(host.allAliases.joined(separator: " "))\" 配置块。\(extra)",
                    "This removes the \"Host \(host.allAliases.joined(separator: " "))\" block from local ~/.ssh/config.\(extra)"
                ))
            }
        }
        .alert(
            {
                guard let p = store.pendingStreamConflictPrompt else { return "" }
                switch p.kind {
                case .localSingleSession(let activeName):
                    return l10n.t("当前 Mac 正在远控「\(activeName)」", "Active Session on \"\(activeName)\"")
                case .remoteHostBusy:
                    return l10n.t("「\(p.targetDisplayName)」正在被远控中", "\"\(p.targetDisplayName)\" Is Already in Use")
                }
            }(),
            isPresented: Binding(
                get: { store.pendingStreamConflictPrompt != nil },
                set: { if !$0 { store.pendingStreamConflictPrompt = nil } }
            ),
            presenting: store.pendingStreamConflictPrompt
        ) { prompt in
            switch prompt.kind {
            case .localSingleSession:
                Button(l10n.t("切换连接", "Switch Session")) {
                    store.confirmStreamConflictPrompt(prompt)
                }
                Button(l10n.t("保留当前连接", "Keep Current"), role: .cancel) {
                    store.pendingStreamConflictPrompt = nil
                }
            case .remoteHostBusy:
                Button(l10n.t("接管并连接", "Take Over & Connect"), role: .destructive) {
                    store.confirmStreamConflictPrompt(prompt)
                }
                Button(l10n.t("取消", "Cancel"), role: .cancel) {
                    store.pendingStreamConflictPrompt = nil
                }
            }
        } message: { prompt in
            switch prompt.kind {
            case .localSingleSession(let activeName):
                Text(l10n.t(
                    "macOS 端同一时间仅支持保持 1 个活跃远控窗口（不同设备间如 1→2、3→4 可并行互不干扰）。\n\n是否断开「\(activeName)」并切换到「\(prompt.targetDisplayName)」？",
                    "NodeDeck on macOS supports 1 active Remote Desktop window at a time (independent pairs such as 1→2 and 3→4 run in parallel).\n\nDisconnect \"\(activeName)\" and switch to \"\(prompt.targetDisplayName)\"?"
                ))
            case .remoteHostBusy:
                Text(l10n.t(
                    "「\(prompt.targetDisplayName)」当前已有其他设备正在远程控制。为保证键鼠焦点与桌面安全，同一主机不支持多人同时控制。\n\n继续连接将接管当前会话并断开原控制端。",
                    "\"\(prompt.targetDisplayName)\" is currently being controlled by another device. A single host cannot be controlled by two clients simultaneously.\n\nContinuing will take over the session and disconnect the previous controller."
                ))
            }
        }
        .onAppear {
            store.start()
        }
    }
}

private struct DetailPane: View {
    @EnvironmentObject private var store: HostMonitor
    @ObservedObject private var l10n = AppLocalization.shared
    let searchText: String

    private var filteredHosts: [SSHHost] {
        store.sortedHosts(matching: searchText)
    }

    private var visibleSnapshot: HostSnapshot? {
        if let selected = store.selectedSnapshot,
           filteredHosts.contains(where: { $0.alias == selected.host.alias }) {
            return selected
        }
        guard let first = filteredHosts.first else { return nil }
        return store.snapshots[first.alias]
    }

    var body: some View {
        Group {
            switch store.activeDestination {
            case .coopRooms:
                CoopRoomsSheet()
            case .remoteAssist:
                RemoteAssistSheet()
            case .localHost:
                LocalHostSheet()
            case .account:
                AccountSheet()
            case .host:
                if let snapshot = visibleSnapshot {
                    HostDetailView(snapshot: snapshot)
                } else if store.isScanning {
                    EmptyStateView(
                        symbol: "terminal",
                        title: l10n.t("正在读取 SSH 配置", "Reading SSH config"),
                        message: nil,
                        showsProgress: true
                    )
                } else if let scanError = store.scanError {
                    EmptyStateView(
                        symbol: "exclamationmark.triangle",
                        title: l10n.t("尚未配置设备", "No Devices Configured"),
                        message: scanError,
                        showsProgress: false,
                        actionTitle: l10n.t("添加设备", "Add Device"),
                        action: { store.presentAddHost() }
                    )
                } else {
                    EmptyStateView(
                        symbol: "magnifyingglass",
                        title: l10n.t("无匹配主机", "No matching hosts"),
                        message: store.sidebarFilter != .all
                            ? l10n.t("没有符合「\(store.sidebarFilter.localizedTitle)」筛选条件的主机。", "No hosts match the \"\(store.sidebarFilter.localizedTitle)\" filter.")
                            : nil,
                        showsProgress: false,
                        actionTitle: store.sidebarFilter != .all ? l10n.t("显示全部主机", "Show All Hosts") : nil,
                        action: store.sidebarFilter != .all ? { store.sidebarFilter = .all } : nil
                    )
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct EmptyStateView: View {
    let symbol: String
    let title: String
    let message: String?
    let showsProgress: Bool
    var actionTitle: String?
    var action: (() -> Void)?

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: symbol)
                .font(.system(size: 34, weight: .light))
                .foregroundStyle(.secondary)

            Text(title)
                .font(.title3.weight(.semibold))

            if showsProgress {
                ProgressView()
                    .controlSize(.small)
            }

            if let message {
                Text(message)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 420)
            }

            if let actionTitle, let action {
                Button(actionTitle, action: action)
                    .buttonStyle(.borderedProminent)
                    .tint(AppTheme.accent)
            }
        }
        .padding(40)
    }
}
