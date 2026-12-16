import NodeDeckCore
import SwiftUI

struct SidebarView: View {
    @EnvironmentObject private var store: HostMonitor
    @ObservedObject private var l10n = AppLocalization.shared
    @Binding var searchText: String
    var searchFocused: FocusState<Bool>.Binding

    private var filteredHosts: [SSHHost] {
        store.sortedHosts(matching: searchText)
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            searchField
                .padding(.horizontal, 14)
                .padding(.bottom, 8)

            filterBar
                .padding(.horizontal, 14)
                .padding(.bottom, 6)

            HStack(spacing: 10) {
                HStack(spacing: 4) {
                    Image(systemName: "cloud.fill")
                        .font(.system(size: 8.5))
                        .foregroundStyle(Color(red: 0.055, green: 0.647, blue: 0.914))
                    Text(l10n.t("云端设备", "Cloud"))
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(Color(red: 0.055, green: 0.647, blue: 0.914))
                }
                HStack(spacing: 4) {
                    Image(systemName: "terminal.fill")
                        .font(.system(size: 8.5))
                        .foregroundStyle(Color(red: 0.961, green: 0.620, blue: 0.043))
                    Text(l10n.t("本地 SSH", "Local SSH"))
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(Color(red: 0.961, green: 0.620, blue: 0.043))
                }
                Spacer()
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 7)

            if let scanError = store.scanError {
                Text(scanError)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .lineLimit(3)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 8)
            }

            Divider()

            hostList

            if let updateInfo = store.updateState.availableInfo {
                Divider()
                updateQuickBar(info: updateInfo)
            }

            Divider()
            coopRoomsQuickBar
            Divider()
            remoteAssistQuickBar
            Divider()
            localHostQuickBar
            Divider()
            footer
        }
        .background(.ultraThinMaterial)
    }

    private var header: some View {
        HStack(spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(AppTheme.accent)
                Image(systemName: "terminal.fill")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(.white)
            }
            .frame(width: 34, height: 34)

            VStack(alignment: .leading, spacing: 2) {
                Text("NodeDeck")
                    .font(.system(size: 16, weight: .semibold))
                HStack(spacing: 5) {
                    StatusDot(state: store.onlineCount > 0 ? .online : .idle, size: 6)
                    Text(l10n.t(
                        "\(store.onlineCount)/\(store.hosts.count) 在线 · \(store.mountedHostCount) 挂载",
                        "\(store.onlineCount)/\(store.hosts.count) online · \(store.mountedHostCount) mounted"
                    ))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 4)

            Button {
                store.activeDestination = .account
            } label: {
                Image(systemName: store.accountSession.isLoggedIn ? "person.crop.circle.badge.checkmark" : "person.crop.circle")
                    .foregroundStyle((store.activeDestination == .account || store.accountSession.isLoggedIn) ? AppTheme.accent : .secondary)
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(.borderless)
            .help(store.accountSession.isLoggedIn
                ? l10n.t("账号: \(store.accountSession.username) (\(store.accountSession.virtualIp))", "Account: \(store.accountSession.username) (\(store.accountSession.virtualIp))")
                : l10n.t("账号与组网", "Account & Mesh"))

            Button {
                store.presentAddHost()
            } label: {
                Image(systemName: "plus")
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(.borderless)
            .help(l10n.t("添加设备 (⌘N)", "Add Device (⌘N)"))
        }
        .padding(.top, 32)
        .padding(.horizontal, 14)
        .padding(.bottom, 12)
    }

    private var searchField: some View {
        HStack(spacing: 7) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
            TextField(l10n.t("搜索主机、挂载或 IP (⌘F)", "Search hosts, mounts, or IPs (⌘F)"), text: $searchText)
                .textFieldStyle(.plain)
                .focused(searchFocused)
            if !searchText.isEmpty {
                Button {
                    searchText = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.tertiary)
                }
                .buttonStyle(.borderless)
            }
        }
        .padding(.horizontal, 9)
        .frame(height: 30)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(Color(nsColor: .textBackgroundColor).opacity(0.72))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .stroke(AppTheme.subtleBorder, lineWidth: 1)
        )
    }

    private var filterBar: some View {
        HStack(spacing: 4) {
            ForEach(SidebarFilter.allCases) { filter in
                let count = filterCount(filter)
                let isSelected = store.sidebarFilter == filter
                Button {
                    store.sidebarFilter = filter
                } label: {
                    Text("\(filter.localizedTitle) \(count)")
                        .font(.system(size: 10.5, weight: isSelected ? .semibold : .regular))
                        .foregroundStyle(isSelected ? .primary : .secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 4)
                        .background(
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .fill(isSelected ? AppTheme.accent.opacity(0.16) : Color.clear)
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(2)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(Color(nsColor: .textBackgroundColor).opacity(0.55))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .stroke(AppTheme.subtleBorder, lineWidth: 1)
        )
    }

    private func filterCount(_ filter: SidebarFilter) -> Int {
        switch filter {
        case .all: return store.hosts.count
        case .online: return store.onlineCount
        case .mounted: return store.mountedHostCount
        case .gpu: return store.gpuHostCount
        }
    }

    private var hostList: some View {
        ScrollView {
            LazyVStack(spacing: 3) {
                ForEach(filteredHosts) { host in
                    if let snapshot = store.snapshots[host.alias] {
                        Button {
                            store.activeDestination = .host
                            store.selectedAlias = host.alias
                        } label: {
                            HostRow(
                                snapshot: snapshot,
                                isSelected: store.activeDestination == .host && store.selectedAlias == host.alias,
                                isPinned: store.isPinned(host.alias),
                                isCloud: store.isCloudDevice(host),
                                mountedCount: store.mountedItemsCount(for: host),
                                openVSCodeCount: store.openVSCodeWorkspaceCount(for: host)
                            )
                        }
                        .buttonStyle(.plain)
                        .contextMenu {
                            hostContextMenu(for: host)
                        }
                    }
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 8)
        }
    }

    @ViewBuilder
    private func hostContextMenu(for host: SSHHost) -> some View {
        let snap = store.snapshots[host.alias]
        if snap?.isCurrentDevice == true {
            Button(l10n.t("本机被控设置…", "Local Host Settings…")) {
                store.activeDestination = .localHost
            }
        } else {
            if snap?.supportsRemoteDesktop ?? true {
                Button(l10n.t("连接远程桌面", "Connect Remote Desktop")) {
                    store.launchMoonlightDesktop(for: host)
                }
            }
            if snap?.supportsSSH ?? true {
                Button(l10n.t("在终端中打开", "Open in Terminal")) {
                    store.openSSHInTerminal(for: host)
                }
            }
            let isMobile = {
                let p = store.resolvedPlatform(for: host)
                return p == .ios || p == .android
            }()
            if (snap?.supportsFileTransfer ?? true) && !isMobile {
                Button(l10n.t("文件传输", "File Transfer")) {
                    store.selectedAlias = host.alias
                    store.activeDestination = .host
                    store.openFileTransfer(for: host)
                }
            }

            let wsItems = store.vscodeItems(for: host)
            if !wsItems.isEmpty {
                Menu(l10n.t("VS Code 工作区", "VS Code Workspaces")) {
                    ForEach(wsItems) { item in
                        let suffix = item.isOpenInWindow ? l10n.t(" (已打开)", " (Open)") : ""
                        Button("\(item.name)\(suffix) — \(item.remotePath)") {
                            store.openVSCodeWorkspace(item, for: host)
                        }
                    }
                    Divider()
                    Button(l10n.t("打开远程路径…", "Open Remote Path…")) {
                        store.selectedAlias = host.alias
                        store.presentOpenVSCodePath(for: host)
                    }
                }
            } else if snap?.supportsSSH ?? true {
                Button(l10n.t("在 VS Code 中打开…", "Open in VS Code…")) {
                    store.selectedAlias = host.alias
                    store.presentOpenVSCodePath(for: host)
                }
            }

            if snap?.supportsRemoteDesktop ?? true {
                Button(l10n.t("配对码认证…", "Pair with Code…")) {
                    store.selectedAlias = host.alias
                    store.activeDestination = .host
                    store.presentPairSunshine(for: host)
                }
            }

            if !isMobile {
                Button(l10n.t("唤醒主机", "Wake Host")) {
                    Task {
                        do {
                            _ = try await store.activateDeviceViaAccount(for: host)
                            store.showFeedback(.info, l10n.t("已发送唤醒指令给 \(host.alias)", "Wake signal sent to \(host.alias)"))
                        } catch {
                            store.showFeedback(.error, error.localizedDescription)
                        }
                    }
                }
            }

            let mounted = store.mountItems(for: host).filter(\.isMounted)
            if let firstMounted = mounted.first {
                Button(l10n.t("在访达中打开 \(firstMounted.label)", "Open \(firstMounted.label) in Finder")) {
                    store.openMountInFinder(firstMounted)
                }
            }

            Divider()

            Button(store.isPinned(host.alias) ? l10n.t("取消置顶", "Unpin Host") : l10n.t("置顶显示", "Pin to Top")) {
                store.togglePin(host.alias)
            }

            Divider()

            if snap?.supportsSSH ?? true {
                Button(l10n.t("复制 SSH 命令", "Copy SSH Command")) {
                    TerminalLauncher.copyCommand(for: host)
                    store.showFeedback(.info, l10n.t("已复制 \(host.terminalCommand)", "Copied \(host.terminalCommand)"))
                }
            }

            Button(l10n.t("复制主机地址", "Copy Host Address")) {
                TerminalLauncher.copyText(host.endpoint)
                store.showFeedback(.info, l10n.t("已复制 \(host.endpoint)", "Copied \(host.endpoint)"))
            }

            Divider()

            Button(l10n.t("编辑设备…", "Edit Device…")) {
                store.presentEditHost(host)
            }

            Button(l10n.t("删除设备…", "Delete Device…"), role: .destructive) {
                store.requestDeleteHost(host)
            }
        }
    }

    private func updateQuickBar(info: ReleaseUpdateInfo) -> some View {
        Button {
            store.isShowingUpdateSheet = true
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "arrow.down.circle.fill")
                    .font(.caption)
                    .foregroundStyle(AppTheme.accent)
                VStack(alignment: .leading, spacing: 1) {
                    Text(l10n.t("发现新版本 v\(info.latestVersion)", "Update Ready · v\(info.latestVersion)"))
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(AppTheme.accent)
                        .lineLimit(1)
                    if case .downloading(_, let rec, let tot) = store.updateState, tot > 0 {
                        Text(l10n.t("下载中 \(Int((Double(rec) / Double(tot) * 100).rounded()))%…", "Downloading \(Int((Double(rec) / Double(tot) * 100).rounded()))%…"))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    } else {
                        Text(l10n.t("点击一键更新", "Click for 1-click update"))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(AppTheme.accent.opacity(0.75))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(AppTheme.accent.opacity(0.08))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var coopRoomsQuickBar: some View {
        let activeName = store.activeCoopRoomName
        let isActive = activeName != nil && !(activeName?.isEmpty ?? true)
        let isSelected = store.activeDestination == .coopRooms
        return Button {
            store.activeDestination = .coopRooms
        } label: {
            HStack(spacing: 8) {
                Circle()
                    .fill(isActive ? Color.green : Color.secondary.opacity(0.45))
                    .frame(width: 8, height: 8)
                Image(systemName: "gamecontroller.fill")
                    .font(.caption)
                    .foregroundStyle(isActive ? Color.green : AppTheme.accent)
                Text(isActive
                     ? l10n.t("联机中 · \(activeName ?? "")", "Co-op · \(activeName ?? "")")
                     : l10n.t("游戏联机", "Co-op Rooms"))
                    .font(.system(size: 12, weight: isSelected ? .semibold : .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(isSelected ? AnyShapeStyle(AppTheme.accent) : AnyShapeStyle(.tertiary))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(isSelected ? AppTheme.accent.opacity(0.14) : Color.clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var remoteAssistQuickBar: some View {
        let activeName = store.activeRemoteAssistName
        let isActive = activeName != nil && !(activeName?.isEmpty ?? true)
        let isSelected = store.activeDestination == .remoteAssist
        return Button {
            store.activeDestination = .remoteAssist
        } label: {
            HStack(spacing: 8) {
                Circle()
                    .fill(isActive ? Color.green : Color.secondary.opacity(0.45))
                    .frame(width: 8, height: 8)
                Image(systemName: "person.2.wave.2.fill")
                    .font(.caption)
                    .foregroundStyle(isActive ? Color.green : AppTheme.accent)
                Text(isActive
                     ? l10n.t("协助中 · \(activeName ?? "")", "Assisting · \(activeName ?? "")")
                     : l10n.t("远程协助", "Remote Assistance"))
                    .font(.system(size: 12, weight: isSelected ? .semibold : .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(isSelected ? AnyShapeStyle(AppTheme.accent) : AnyShapeStyle(.tertiary))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(isSelected ? AppTheme.accent.opacity(0.14) : Color.clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var localHostQuickBar: some View {
        let running = store.localSunshineHostState == .running
        let needsPerm = running && (!store.localHostPermissions.screenRecording || store.localHostPermissions.lastLogHint == "TCC_DENIED")
        let isSelected = store.activeDestination == .localHost
        return Button {
            store.activeDestination = .localHost
        } label: {
            HStack(spacing: 8) {
                Circle()
                    .fill(running ? (needsPerm ? Color.orange : Color.green) : Color.secondary.opacity(0.45))
                    .frame(width: 8, height: 8)
                Image(systemName: "desktopcomputer")
                    .font(.caption)
                    .foregroundStyle(running ? (needsPerm ? Color.orange : AppTheme.accent) : .secondary)
                VStack(alignment: .leading, spacing: 1) {
                    Text(running
                        ? (needsPerm
                            ? l10n.t("本机被控 · 需授权录屏", "Local Host · Grant Screen")
                            : l10n.t("本机被控 · 运行中", "Local Host · On"))
                        : l10n.t("本机被控", "Local Host"))
                        .font(.system(size: 12, weight: isSelected ? .semibold : .medium))
                        .foregroundStyle(needsPerm ? Color.orange : .primary)
                        .lineLimit(1)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(isSelected ? AnyShapeStyle(AppTheme.accent) : AnyShapeStyle(.tertiary))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(isSelected ? AppTheme.accent.opacity(0.14) : Color.clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var footer: some View {
        HStack(spacing: 6) {
            HStack(spacing: 5) {
                Circle()
                    .fill(AppTheme.statusColor(.online))
                    .frame(width: 6, height: 6)
                Text(l10n.t("实时监测", "Live Sync"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            Button {
                l10n.cycleAppearance()
            } label: {
                Image(systemName: l10n.appearance.symbolName)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.borderless)
            .help(l10n.t("外观模式：\(l10n.appearance.menuTitle)", "Appearance: \(l10n.appearance.menuTitle)"))

            Button {
                l10n.toggleChineseEnglish()
            } label: {
                Text(l10n.isChinese ? "EN" : "中")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(Color(nsColor: .controlBackgroundColor))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .stroke(AppTheme.subtleBorder, lineWidth: 1)
                    )
            }
            .buttonStyle(.plain)
            .help(l10n.t("切换为 English", "Switch to 简体中文"))

            Menu {
                Picker(l10n.t("外观模式", "Appearance"), selection: $l10n.appearance) {
                    ForEach(AppAppearance.allCases) { mode in
                        Text(mode.menuTitle).tag(mode)
                    }
                }
                Picker(l10n.t("界面语言", "Language"), selection: $l10n.language) {
                    ForEach(AppLanguage.allCases) { lang in
                        Text(lang.menuTitle).tag(lang)
                    }
                }
                Divider()
                Toggle(
                    l10n.t("开机自启动", "Launch at Login"),
                    isOn: Binding(
                        get: { store.launchAtLogin },
                        set: { store.setLaunchAtLogin($0) }
                    )
                )
                Toggle(
                    l10n.t("静默启动（驻留菜单栏）", "Silent Start (Menu Bar)"),
                    isOn: Binding(
                        get: { store.silentStart },
                        set: { store.setSilentStart($0) }
                    )
                )
                Divider()
                Button(l10n.t("检查更新… (v\(AppUpdaterCore.currentAppVersion()))", "Check for Updates… (v\(AppUpdaterCore.currentAppVersion()))")) {
                    store.checkForUpdates(userInitiated: true)
                }
                Button(l10n.t("安全声明与开源协议…", "Security & Open-Source Licenses…")) {
                    store.isShowingUserAgreementSheet = true
                }
                Divider()
                Button(l10n.t("重载 SSH 配置与挂载", "Reload SSH Config & Mounts")) {
                    store.reloadConfiguration()
                }
                Button(l10n.t("打开 ~/.ssh/config", "Open ~/.ssh/config")) {
                    store.openSSHConfigInEditor()
                }
                Divider()
                Button(
                    store.localSunshineHostState == .running
                        ? l10n.t("停止本机被控端服务", "Stop Local Host Service")
                        : l10n.t("启动本机被控端服务", "Start Local Host Service")
                ) {
                    store.toggleLocalSunshineHost()
                }
                Divider()
                Button(l10n.t("退出 NodeDeck", "Quit NodeDeck"), role: .destructive) {
                    store.shutdownAndQuit()
                }
            } label: {
                Image(systemName: "gearshape")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help(l10n.t("设置、语言与本机被控端", "Settings, Language & Local Host"))
        }
        .padding(.horizontal, 12)
        .frame(height: 38)
    }
}

private struct HostRow: View {
    let snapshot: HostSnapshot
    let isSelected: Bool
    let isPinned: Bool
    let isCloud: Bool
    let mountedCount: Int
    let openVSCodeCount: Int

    private var isOffline: Bool {
        !snapshot.isCurrentDevice && snapshot.state != .online && snapshot.state != .checking
    }

    private var sourceAccent: Color {
        if isOffline {
            return Color.secondary.opacity(0.45)
        }
        return isCloud
            ? Color(red: 0.055, green: 0.647, blue: 0.914) // Sky Blue (#0ea5e9) for Cloud-synced devices
            : Color(red: 0.961, green: 0.620, blue: 0.043) // Warm Amber (#f59e0b) for Local SSH config devices
    }

    var body: some View {
        HStack(spacing: 10) {
            HostAvatar(host: snapshot.host, size: 34)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 5) {
                    if isPinned {
                        Image(systemName: "pin.fill")
                            .font(.system(size: 9))
                            .foregroundStyle(AppTheme.accent)
                    }
                    Text(snapshot.host.alias)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(isOffline ? .secondary : .primary)
                        .lineLimit(1)
                    if snapshot.isCurrentDevice {
                        Text(AppLocalization.shared.t("本设备", "This Device"))
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(AppTheme.accent)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(
                                Capsule(style: .continuous)
                                    .fill(AppTheme.accent.opacity(0.16))
                            )
                    }
                    if snapshot.sunshineBusy {
                        HStack(spacing: 3) {
                            Image(systemName: "play.display")
                                .font(.system(size: 8, weight: .semibold))
                            Text(AppLocalization.shared.t("控制中", "In Use"))
                                .font(.system(size: 9, weight: .semibold))
                        }
                        .fixedSize(horizontal: true, vertical: false)
                        .foregroundStyle(AppTheme.warning)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(
                            Capsule(style: .continuous)
                                .fill(AppTheme.warning.opacity(0.16))
                        )
                        .help(AppLocalization.shared.t("该主机正在被远程控制（同一主机仅允许单端控制）", "Host is currently in an active Remote Desktop session"))
                    }
                    StatusDot(state: snapshot.state, size: 6)
                    if mountedCount > 0 {
                        HStack(spacing: 2) {
                            Image(systemName: "externaldrive.fill")
                                .font(.system(size: 8.5))
                            if mountedCount > 1 {
                                Text("\(mountedCount)")
                                    .font(.system(size: 8.5, weight: .semibold).monospacedDigit())
                            }
                        }
                        .foregroundStyle(AppTheme.mountColor(.mounted))
                        .help("\(mountedCount) directory mount(s) active")
                    }
                    if openVSCodeCount > 0 {
                        HStack(spacing: 1.5) {
                            Image(systemName: "chevron.left.forwardslash.chevron.right")
                                .font(.system(size: 8, weight: .bold))
                            if openVSCodeCount > 1 {
                                Text("\(openVSCodeCount)")
                                    .font(.system(size: 8.5, weight: .semibold).monospacedDigit())
                            }
                        }
                        .foregroundStyle(AppTheme.disk)
                        .help("\(openVSCodeCount) VS Code workspace window(s) currently open")
                    }
                }

                HStack(spacing: 5) {
                    HStack(spacing: 3) {
                        Image(systemName: isCloud ? "cloud.fill" : "terminal.fill")
                            .font(.system(size: 7.5))
                        Text(isCloud ? AppLocalization.shared.t("云端", "Cloud") : "SSH")
                            .font(.system(size: 9, weight: .semibold))
                    }
                    .foregroundStyle(sourceAccent)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1.5)
                    .background(
                        Capsule(style: .continuous)
                            .fill(sourceAccent.opacity(0.14))
                    )
                    RouteBadge(route: snapshot.host.routeKind, compact: true)
                    Text(snapshot.host.shortEndpoint)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 4)

            VStack(alignment: .trailing, spacing: 3) {
                if snapshot.isCurrentDevice {
                    Text(AppLocalization.shared.t("本机", "Local"))
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(AppTheme.accent)
                } else if snapshot.state == .checking {
                    ProgressView()
                        .controlSize(.mini)
                } else if snapshot.state == .online {
                    Text(DisplayFormat.latency(snapshot.latencyMilliseconds))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                } else if snapshot.state == .offline {
                    Text("Offline")
                        .font(.caption2)
                        .foregroundStyle(AppTheme.statusColor(.offline))
                }

                if let metrics = snapshot.metrics {
                    HStack(spacing: 5) {
                        if !metrics.gpus.isEmpty {
                            let maxGPU = Int(metrics.gpus.compactMap(\.utilization).max() ?? 0)
                            Text("GPU \(maxGPU)%")
                                .font(.system(size: 9.5, weight: .medium).monospacedDigit())
                                .foregroundStyle(AppTheme.cpu)
                        } else {
                            Text("CPU \(Int(metrics.cpuUsage))%")
                                .font(.system(size: 9.5).monospacedDigit())
                                .foregroundStyle(.tertiary)
                        }
                    }
                } else if snapshot.state == .online && !snapshot.isCurrentDevice {
                    if snapshot.sunshineReachable {
                        Text(AppLocalization.shared.t("桌面就绪", "Desktop"))
                            .font(.system(size: 9.5, weight: .medium))
                            .foregroundStyle(AppTheme.accent)
                    } else if snapshot.platform != .unknown {
                        Text(snapshot.platform.displayName)
                            .font(.system(size: 9.5))
                            .foregroundStyle(.tertiary)
                    }
                }
            }
        }
        .padding(.leading, 12)
        .padding(.trailing, 9)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(isSelected ? sourceAccent.opacity(0.18) : sourceAccent.opacity(0.055))
        )
        .overlay(alignment: .leading) {
            RoundedRectangle(cornerRadius: 2, style: .continuous)
                .fill(sourceAccent)
                .frame(width: 3)
                .padding(.vertical, 5)
                .padding(.leading, 2)
        }
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .stroke(isSelected ? sourceAccent.opacity(0.45) : sourceAccent.opacity(0.14), lineWidth: 1)
        )
        .saturation(isOffline ? 0.25 : 1.0)
        .opacity(isOffline ? (isSelected ? 0.85 : 0.58) : 1.0)
        .contentShape(Rectangle())
    }
}
