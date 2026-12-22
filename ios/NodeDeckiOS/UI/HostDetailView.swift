import SwiftUI
import UIKit

private enum HostDetailTab: String, CaseIterable, Identifiable {
    case overview
    case desktopAndNetwork
    case tools

    var id: String { rawValue }
}

struct HostDetailView: View {
    @EnvironmentObject var store: AppStore
    @ObservedObject private var i18n = LocalizationStore.shared

    let host: HostRecord

    @State private var selectedTab: HostDetailTab = .overview
    @State private var slurmFilter: String = "idle"
    @State private var showingEditSheet = false
    @State private var showingPairSheet = false
    @State private var showingProfileSheet = false
    @State private var showingTerminal = false
    @State private var showingSFTP = false
    @State private var showingAddForward = false
    @State private var editingForward: SSHPortForwardConfig?
    @State private var isWakingRemote = false
    @State private var showAdvancedStreamOptions = false

    private var probe: HostProbeSnapshot? {
        store.probes[host.id]
    }

    private var meshPeer: MeshPeerTransport? {
        store.mesh.peer(forVirtualIP: host.virtualIP, alias: host.alias)
    }

    private var isReachable: Bool {
        if case .online = probe?.state { return true }
        return meshPeer != nil
    }

    private var isPaired: Bool {
        if let info = probe?.serverInfo, info.pairVerified {
            return info.pairStatus
        }
        return host.isPaired || host.sunshineEnabled
    }

    private var isSunshineActive: Bool {
        probe?.sunshineReachable == true
            || probe?.metrics?.sunshineRunning == true
            || (isReachable && host.sunshineEnabled)
    }

    private var canConnectDesktop: Bool {
        isReachable && isPaired && isSunshineActive
    }

    private var activeAddress: String {
        if probe?.isMeshTunnel == true {
            return host.virtualIP.isEmpty ? host.primaryDisplayAddress : host.virtualIP
        }
        return probe?.activeAddress ?? host.primaryDisplayAddress
    }

    private var pairConnectAddress: String {
        probe?.activeAddress ?? (store.mesh.probeEndpoints[host.id] != nil ? "127.0.0.1" : host.primaryDisplayAddress)
    }

    private var pairHttpPort: Int {
        if let p = probe?.probeHttpPort, probe?.isMeshTunnel == true { return p }
        if pairConnectAddress == "127.0.0.1", let ep = store.mesh.probeEndpoints[host.id] { return ep.localHttpPort }
        return host.httpPort
    }

    private var pairHttpsPortOverride: Int? {
        if let p = probe?.probeHttpsPort, probe?.isMeshTunnel == true { return p }
        if pairConnectAddress == "127.0.0.1", let ep = store.mesh.probeEndpoints[host.id] { return ep.localHttpsPort }
        return nil
    }

    private var sshConnectAddress: String {
        store.resolvedSSHConnection(for: host).host
    }

    private var sshConnectPort: Int {
        store.resolvedSSHConnection(for: host).port
    }

    private var hostForwards: [SSHPortForwardConfig] {
        store.portForwards(for: host)
    }

    private var activeForwardsCount: Int {
        hostForwards.filter { store.activeForwardIds.contains($0.id) }.count
    }

    private var normalizedPlatform: String {
        host.platform.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private var isCurrentDevice: Bool {
        if !store.account.deviceId.isEmpty, host.id == store.account.deviceId { return true }
        if !store.account.virtualIp.isEmpty, !host.virtualIP.isEmpty,
           host.virtualIP.caseInsensitiveCompare(store.account.virtualIp) == .orderedSame {
            return true
        }
        return false
    }

    private var isMobileTarget: Bool {
        normalizedPlatform == "ios" || normalizedPlatform == "android" || normalizedPlatform == "ipad"
    }

    private var isWindowsTarget: Bool {
        normalizedPlatform.contains("win")
    }

    private var supportsSSH: Bool {
        guard !isCurrentDevice, !isMobileTarget else { return false }
        if isWindowsTarget {
            return probe?.sshReachable == true || probe?.metrics != nil
        }
        return true
    }

    private var supportsFileTransfer: Bool {
        guard !isCurrentDevice, !isMobileTarget else { return false }
        return supportsSSH || probe?.fileAgentReachable == true
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                heroCard
                if !isCurrentDevice && !isMobileTarget {
                    tabPickerBar
                }

                if let msg = store.feedbackMessage {
                    feedbackBanner(msg, isError: store.feedbackIsError)
                }

                if isCurrentDevice {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(L("Current Device (This iPad / iPhone)", "当前设备（本机）"))
                            .font(.headline)
                        Text(L("No need to connect remotely to yourself.", "无需向自身发起远程桌面或 SSH 连接。"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(16)
                    .background(AppTheme.cardBackground, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                } else if isMobileTarget {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(L("Mobile Client Peer", "移动客户端设备"))
                            .font(.headline)
                        Text(L("This mobile device joins your mesh as a client only and does not expose Remote Desktop host or SSH services.", "该设备仅作为移动控制端加入组网，不提供远程桌面被控端或 SSH 服务。"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(16)
                    .background(AppTheme.cardBackground, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                } else {
                    switch selectedTab {
                    case .overview:
                        overviewTabContent
                    case .desktopAndNetwork:
                        desktopAndNetworkTabContent
                    case .tools:
                        if supportsSSH {
                            toolsTabContent
                        } else {
                            desktopAndNetworkTabContent
                        }
                    }
                }
            }
            .padding()
        }
        .onAppear {
            if isWindowsTarget && !supportsSSH {
                selectedTab = .desktopAndNetwork
            }
        }
        .onChange(of: supportsSSH) { _, ok in
            if !ok && selectedTab == .tools {
                selectedTab = .desktopAndNetwork
            }
        }
        .background(AppTheme.groupedBackground)
        .navigationTitle(host.alias)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button {
                    store.togglePin(id: host.id)
                } label: {
                    Image(systemName: host.isPinned ? "pin.fill" : "pin")
                        .foregroundStyle(host.isPinned ? AppTheme.warning : .primary)
                }
                Menu {
                    Button {
                        UIPasteboard.general.string = host.sshCommandString
                        store.showFeedback(L("Copied \(host.sshCommandString)", "已复制 \(host.sshCommandString)"))
                    } label: {
                        Label(L("Copy SSH Command", "复制 SSH 命令"), systemImage: "doc.on.doc")
                    }
                    Button {
                        showingProfileSheet = true
                    } label: {
                        Label(L("Host Isolation Settings", "多用户主机配置"), systemImage: "server.rack")
                    }
                    Button {
                        showingPairSheet = true
                    } label: {
                        Label(L("Pair / Re-pair Host", "配对 / 重新配对"), systemImage: "key.horizontal")
                    }
                    if host.isPaired {
                        Button(role: .destructive) {
                            store.unpairHost(id: host.id)
                        } label: {
                            Label(L("Unpair Host", "取消配对"), systemImage: "xmark.shield")
                        }
                    }
                    Divider()
                    Button {
                        showingEditSheet = true
                    } label: {
                        Label(L("Edit Host", "编辑主机"), systemImage: "pencil")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
            }
        }
        .sheet(isPresented: $showingEditSheet) {
            HostEditorSheet(existingHost: host)
        }
        .sheet(isPresented: $showingPairSheet) {
            SunshinePairSheet(
                host: host,
                displayAddress: activeAddress,
                sshConnectAddress: sshConnectAddress,
                sshConnectPort: sshConnectPort,
                pinConnectAddress: pairConnectAddress,
                pinHttpPort: pairHttpPort,
                pinHttpsPortOverride: pairHttpsPortOverride
            )
        }
        .sheet(isPresented: $showingProfileSheet) {
            HostProfileSheet(host: host, initialProfile: store.hostProfile(for: host))
        }
        .sheet(isPresented: $showingTerminal) {
            TerminalSheet(host: host)
        }
        .sheet(isPresented: $showingSFTP) {
            SFTPBrowserView(host: host)
        }
        .sheet(isPresented: $showingAddForward) {
            PortForwardSheet(host: host, existing: nil)
        }
        .sheet(item: $editingForward) { fwd in
            PortForwardSheet(host: host, existing: fwd)
        }
        .task(id: host.id) {
            if store.probes[host.id] == nil {
                await store.probeHost(host)
            }
        }
    }

    private var displayPlatformName: String {
        switch normalizedPlatform {
        case "macos", "darwin", "osx": return "macOS"
        case "ios": return "iOS"
        case "ipad", "ipados": return "iPadOS"
        case "windows", "win", "win32": return "Windows"
        case "linux": return "Linux"
        case "android": return "Android"
        default: return host.platform.isEmpty ? "" : host.platform.capitalized
        }
    }

    // MARK: - Hero Status & Quick Actions (1:1 aligned with macOS HostDetailView, responsive on portrait iPad)

    private var heroIdentityBlock: some View {
        HStack(alignment: .center, spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(AppTheme.avatarColor(for: host.alias).opacity(0.16))
                    .frame(width: 44, height: 44)
                Image(systemName: AppTheme.platformSymbol(host.platform))
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(AppTheme.avatarColor(for: host.alias))
            }

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(host.alias)
                        .font(.title3.weight(.bold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                    if !displayPlatformName.isEmpty {
                        Text(displayPlatformName)
                            .font(.caption2.weight(.medium))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.secondary.opacity(0.12), in: Capsule())
                            .foregroundStyle(.secondary)
                    }
                    statusBadge
                        .fixedSize(horizontal: true, vertical: false)
                    if let info = probe?.serverInfo, info.currentGame != 0 {
                        Text(L("In Use", "远控中"))
                            .font(.caption2.weight(.semibold))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(AppTheme.warning.opacity(0.18), in: Capsule())
                            .foregroundStyle(AppTheme.warning)
                    }
                }
                HStack(spacing: 6) {
                    Text("\(host.sshUser.isEmpty ? "" : "\(host.sshUser)@")\(activeAddress)")
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    if let rtt = probe?.probeRttMs ?? (meshPeer.flatMap { $0.latencyMs > 0 ? max(1, Int($0.latencyMs.rounded())) : nil }),
                       let route = (probe?.routeTag.isEmpty == false ? probe?.routeTag : meshPeer?.shortBadge), !route.isEmpty {
                        Text("· \(route) · \(rtt)ms")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(canConnectDesktop ? AppTheme.online : AppTheme.warning)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var heroActionButtons: some View {
        if !isCurrentDevice && !isMobileTarget {
            HStack(spacing: 8) {
                if supportsSSH {
                    Button {
                        showingTerminal = true
                    } label: {
                        Label(L("Terminal", "打开终端"), systemImage: "terminal")
                            .font(.caption.weight(.semibold))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }

                Menu {
                    ForEach(SecondaryDisplayPlacement.allCases) { pos in
                        Button {
                            store.secondaryDisplayPlacement = pos
                            store.startWirelessSecondaryDisplay(for: host, placement: pos)
                        } label: {
                            Label(
                                L("Extend to \(pos.label)", "扩展到主屏\(pos.label)"),
                                systemImage: store.secondaryDisplayPlacement == pos ? "checkmark" : "display.2"
                            )
                        }
                    }
                } label: {
                    Label(L("Side Display", "无线副屏"), systemImage: "display.2")
                        .font(.caption.weight(.medium))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                } primaryAction: {
                    store.startWirelessSecondaryDisplay(for: host)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(!canConnectDesktop || store.isPreparingStream)

                Button {
                    if canConnectDesktop {
                        store.startStream(for: host)
                    } else {
                        showingPairSheet = true
                    }
                } label: {
                    Label(
                        canConnectDesktop ? L("Remote Desktop", "远程桌面") : L("Pair", "配对主机"),
                        systemImage: canConnectDesktop ? "play.display" : "lock.shield"
                    )
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                }
                .buttonStyle(.borderedProminent)
                .tint(canConnectDesktop ? AppTheme.accent : AppTheme.warning)
                .controlSize(.small)
                .disabled(activeAddress.isEmpty || store.isPreparingStream)

                if supportsFileTransfer {
                    Button {
                        showingSFTP = true
                    } label: {
                        Label(L("Files", "文件传输"), systemImage: "folder")
                            .font(.caption.weight(.semibold))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }

                if host.source == .synced && store.account.isLoggedIn {
                    Button {
                        Task { await wakeHost() }
                    } label: {
                        if isWakingRemote {
                            ProgressView().scaleEffect(0.75)
                        } else {
                            Image(systemName: "bolt.fill")
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(isWakingRemote)
                }
            }
            .fixedSize(horizontal: true, vertical: false)
        }
    }

    private var heroCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            ViewThatFits(in: .horizontal) {
                // Wide layout (Landscape iPad / Desktop): Title left + Actions right on one crisp row
                HStack(alignment: .center, spacing: 12) {
                    heroIdentityBlock
                        .fixedSize(horizontal: true, vertical: false)
                    Spacer(minLength: 12)
                    heroActionButtons
                }

                // Compact layout (Portrait iPad / Narrow Split): Title on row 1, single-line Action Bar on row 2
                VStack(alignment: .leading, spacing: 10) {
                    heroIdentityBlock
                    if !isCurrentDevice && !isMobileTarget {
                        ScrollView(.horizontal, showsIndicators: false) {
                            heroActionButtons
                        }
                    }
                }
            }

            if let prep = store.streamPrepStatus, store.isPreparingStream {
                HStack(spacing: 8) {
                    ProgressView().scaleEffect(0.8)
                    Text(prep)
                        .font(.caption)
                        .foregroundStyle(AppTheme.accent)
                }
            }
        }
        .padding(14)
        .background(AppTheme.cardBackground, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(AppTheme.subtleBorder, lineWidth: 0.6))
    }

    private var statusBadge: some View {
        let (label, color): (String, Color) = {
            if isReachable {
                return (L("Online", "在线"), AppTheme.online)
            }
            switch probe?.state {
            case .probing: return (L("Probing", "探测中"), AppTheme.warning)
            case .offline: return (L("Offline", "离线"), AppTheme.offline)
            default: return (L("Offline", "离线"), AppTheme.offline)
            }
        }()
        return Text(label)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(color.opacity(0.16), in: Capsule())
            .foregroundStyle(color)
    }

    // MARK: - 3-Tab Picker Bar (1:1 macOS)

    private var tabPickerBar: some View {
        Picker("", selection: $selectedTab) {
            Text(L("Overview", "概览")).tag(HostDetailTab.overview)
            Text(supportsSSH && activeForwardsCount > 0
                ? L("Desktop & Net (\(activeForwardsCount))", "远程与网络 (\(activeForwardsCount))")
                : (supportsSSH ? L("Desktop & Net", "远程与网络") : L("Remote Desktop", "远程桌面"))
            ).tag(HostDetailTab.desktopAndNetwork)
            if supportsSSH {
                Text(L("Tools", "运维工具")).tag(HostDetailTab.tools)
            }
        }
        .pickerStyle(.segmented)
    }

    private func feedbackBanner(_ message: String, isError: Bool) -> some View {
        let color = isError ? AppTheme.offline : AppTheme.online
        return HStack(spacing: 8) {
            Image(systemName: isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                .foregroundStyle(color)
            Text(message)
                .font(.caption.weight(.medium))
                .lineLimit(2)
            Spacer()
            Button {
                store.dismissFeedback()
            } label: {
                Image(systemName: "xmark")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(color.opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    // MARK: - Tab 1: Overview (1:1 macOS Metrics + GPU + Slurm + Processes + Info)

    @ViewBuilder
    private var overviewTabContent: some View {
        if let m = probe?.metrics {
            resourceMetricsGrid(m)
            if !m.gpus.isEmpty {
                gpuSectionCard(m.gpus)
            }
            if let slurm = m.slurm {
                slurmSectionCard(slurm)
            }
            if !m.processes.isEmpty {
                processesSectionCard(m.processes)
            }
            systemAndConnectionCard(m)
        } else {
            noMetricsCard
            networkDetailsCard
        }
    }

    private func resourceMetricsGrid(_ m: HostMetricsSnapshot) -> some View {
        let cpuFrac = min(max((m.cpuPercent ?? 0) / 100.0, 0), 1)
        let loadFrac = m.cpuCores > 0 ? min(m.load1 / Double(m.cpuCores), 1) : 0

        return LazyVGrid(columns: [GridItem(.adaptive(minimum: 160), spacing: 12)], spacing: 12) {
            metricTile(
                title: "CPU",
                value: m.cpuPercent.map { String(format: "%.0f%%", $0) } ?? "--",
                subtitle: "\(m.cpuCores) cores · load \(DisplayFormat.number(m.load1))",
                fraction: cpuFrac,
                color: .blue,
                symbol: "cpu"
            )
            metricTile(
                title: L("Memory", "内存"),
                value: DisplayFormat.percent(m.memoryFraction),
                subtitle: "\(DisplayFormat.bytes(m.memUsedBytes)) / \(DisplayFormat.bytes(m.memTotalBytes))",
                fraction: m.memoryFraction,
                color: .purple,
                symbol: "memorychip"
            )
            metricTile(
                title: L("Disk (/)", "磁盘 (/)"),
                value: DisplayFormat.percent(m.diskFraction),
                subtitle: "\(DisplayFormat.bytes(m.diskAvailableBytes)) free of \(DisplayFormat.bytes(m.diskTotalBytes))",
                fraction: m.diskFraction,
                color: .teal,
                symbol: "internaldrive"
            )
            metricTile(
                title: L("Load", "系统负载"),
                value: DisplayFormat.number(m.load1),
                subtitle: "5m \(DisplayFormat.number(m.load5)) · 15m \(DisplayFormat.number(m.load15))",
                fraction: loadFrac,
                color: .orange,
                symbol: "waveform.path.ecg"
            )
        }
    }

    private func metricTile(title: String, value: String, subtitle: String, fraction: Double, color: Color, symbol: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: symbol)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(color)
                Text(title)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                Spacer()
            }
            Text(value)
                .font(.title2.weight(.bold).monospacedDigit())
            ProgressView(value: fraction)
                .tint(fraction > 0.85 ? AppTheme.offline : color)
            Text(subtitle)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .padding(14)
        .background(AppTheme.cardBackground, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(AppTheme.subtleBorder, lineWidth: 0.6))
    }

    private func gpuSectionCard(_ gpus: [GPUInfo]) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label(L("GPU Accelerators", "GPU 加速卡"), systemImage: "cpu.fill")
                    .font(.headline)
                Spacer()
                Text("\(gpus.count)")
                    .font(.caption.monospacedDigit().weight(.semibold))
                    .foregroundStyle(.secondary)
            }

            ForEach(Array(gpus.enumerated()), id: \.element.id) { idx, gpu in
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(gpu.name)
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                        Spacer()
                        if gpu.isSleeping {
                            Text(L("Sleeping", "休眠"))
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.secondary.opacity(0.15), in: Capsule())
                        } else if let util = gpu.utilization {
                            Text(String(format: "%.0f%%", util))
                                .font(.subheadline.monospacedDigit().weight(.bold))
                                .foregroundStyle(util > 80 ? AppTheme.warning : AppTheme.online)
                        }
                    }

                    if let memFrac = gpu.memoryFraction, let used = gpu.memoryUsedMB, let total = gpu.memoryTotalMB {
                        ProgressView(value: memFrac)
                            .tint(gpu.isAMD ? .red : .green)
                        HStack {
                            Text(String(format: "VRAM %.0f / %.0f MB", used, total))
                            Spacer()
                            if let temp = gpu.temperatureC {
                                Text(String(format: "%.0f°C", temp))
                            }
                            if let pwr = gpu.powerW {
                                Text(String(format: "%.0fW", pwr))
                            }
                        }
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                    }
                }
                if idx < gpus.count - 1 {
                    Divider()
                }
            }
        }
        .padding(16)
        .background(AppTheme.cardBackground, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(AppTheme.subtleBorder, lineWidth: 0.6))
    }

    private func slurmSectionCard(_ slurm: SlurmInfo) -> some View {
        let visibleNodes: [SlurmNode] = {
            let base: [SlurmNode]
            switch slurmFilter {
            case "idle": base = slurm.nodes.filter { $0.category == .idle }
            case "allocated": base = slurm.nodes.filter { $0.category == .allocated }
            case "mixed": base = slurm.nodes.filter { $0.category == .mixed }
            default: base = slurm.nodes
            }
            return base.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        }()

        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("Slurm Cluster", systemImage: "server.rack")
                    .font(.headline)
                Spacer()
                Text("\(slurm.idleNodeCount)/\(slurm.nodes.count) idle")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(AppTheme.online)
            }

            LazyVGrid(columns: [GridItem(.adaptive(minimum: 110), spacing: 8)], spacing: 8) {
                slurmMiniTile("Idle", "\(slurm.idleNodeCount)", AppTheme.online)
                slurmMiniTile("Full", "\(slurm.allocatedNodeCount)", AppTheme.offline)
                slurmMiniTile("Mixed", "\(slurm.mixedNodeCount)", AppTheme.warning)
                slurmMiniTile("Idle CPUs", "\(slurm.idleCPUs)/\(slurm.totalCPUs)", AppTheme.info)
            }

            Picker("", selection: $slurmFilter) {
                Text("Idle \(slurm.idleNodeCount)").tag("idle")
                Text("Full \(slurm.allocatedNodeCount)").tag("allocated")
                Text("Partial \(slurm.mixedNodeCount)").tag("mixed")
                Text("All \(slurm.nodes.count)").tag("all")
            }
            .pickerStyle(.segmented)

            if visibleNodes.isEmpty {
                Text(L("No nodes match this filter", "当前筛选下无节点"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
            } else {
                ForEach(visibleNodes.prefix(30)) { node in
                    HStack(spacing: 8) {
                        Text(node.name)
                            .font(.caption.monospaced().weight(.semibold))
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Text(node.category.label)
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(node.category == .idle ? AppTheme.online : (node.category == .mixed ? AppTheme.warning : AppTheme.offline))
                        Text("\(node.idleCPUs)/\(node.totalCPUs)C")
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                        if let gpu = node.gpuDescription {
                            Text(gpu)
                                .font(.caption2.monospaced())
                                .foregroundStyle(AppTheme.accent)
                        }
                    }
                    .padding(.vertical, 2)
                }
            }
        }
        .padding(16)
        .background(AppTheme.cardBackground, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(AppTheme.subtleBorder, lineWidth: 0.6))
    }

    private func slurmMiniTile(_ title: String, _ value: String, _ color: Color) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.caption2).foregroundStyle(.secondary)
            Text(value).font(.subheadline.weight(.bold).monospacedDigit()).foregroundStyle(color)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(8)
        .background(AppTheme.groupedBackground, in: RoundedRectangle(cornerRadius: 8))
    }

    private func processesSectionCard(_ procs: [RemoteProcess]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label(L("Top Processes", "高负载进程"), systemImage: "list.bullet.rectangle")
                    .font(.headline)
                Spacer()
                Text(L("By CPU", "按 CPU 排序"))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            ForEach(Array(procs.enumerated()), id: \.element.id) { idx, proc in
                HStack(alignment: .top, spacing: 8) {
                    Text(proc.name)
                        .font(.caption.monospaced())
                        .lineLimit(2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Text(String(format: "%.1f%%", proc.cpuPercent))
                        .font(.caption.monospaced().weight(.semibold))
                        .foregroundStyle(proc.cpuPercent > 50 ? AppTheme.warning : .primary)
                        .frame(width: 54, alignment: .trailing)
                    Text(String(format: "%.1f%%", proc.memoryPercent))
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .frame(width: 50, alignment: .trailing)
                }
                if idx < procs.count - 1 { Divider() }
            }
        }
        .padding(16)
        .background(AppTheme.cardBackground, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(AppTheme.subtleBorder, lineWidth: 0.6))
    }

    private func systemAndConnectionCard(_ m: HostMetricsSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(L("System & Network", "系统与网络信息"), systemImage: "info.circle")
                .font(.headline)

            if !m.hostname.isEmpty { infoRow(L("Hostname", "主机名"), m.hostname) }
            if !m.osSummary.isEmpty { infoRow("OS", m.osSummary) }
            if !m.kernel.isEmpty { infoRow(L("Kernel", "内核"), m.kernel) }
            if !m.architecture.isEmpty { infoRow(L("Arch", "架构"), m.architecture) }
            if !m.cpuModel.isEmpty { infoRow(L("Processor", "处理器"), m.cpuModel) }
            if m.uptimeSeconds > 0 { infoRow(L("Uptime", "运行时间"), DisplayFormat.uptime(m.uptimeSeconds)) }
            if m.swapTotalBytes > 0 {
                infoRow("Swap", "\(DisplayFormat.bytes(m.swapUsedBytes)) / \(DisplayFormat.bytes(m.swapTotalBytes))")
            }
            Divider()
            infoRow(L("Active Address", "当前连接地址"), activeAddress.isEmpty ? "--" : activeAddress)
            if !host.lanIPs.isEmpty { infoRow(L("LAN IPs", "局域网 IP"), host.lanIPs.joined(separator: ", ")) }
            if !host.virtualIP.isEmpty { infoRow(L("Mesh Virtual IP", "组网虚拟 IP"), host.virtualIP) }
            infoRow(L("Sunshine Ports", "Sunshine 端口"), "\(host.httpPort) / \(host.httpsPort)")
            if let ver = probe?.serverInfo?.appVersion { infoRow(L("Protocol", "协议版本"), ver) }
        }
        .padding(16)
        .background(AppTheme.cardBackground, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(AppTheme.subtleBorder, lineWidth: 0.6))
    }

    private var noMetricsCard: some View {
        VStack(spacing: 10) {
            Image(systemName: "gauge.with.dots.needle.0percent")
                .font(.system(size: 28, weight: .light))
                .foregroundStyle(.secondary)
            Text(host.sshUser.isEmpty
                ? L("Configure SSH username to view CPU, GPU, Slurm & process metrics.", "填写 SSH 用户名并配对后，可查看 CPU、多卡 GPU、Slurm 与进程监控。")
                : L("Background monitoring is active. Telemetry will appear automatically once SSH responds.", "后台实时监测运行中，SSH 就绪后将自动同步主机监控数据。"))
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            if host.sshUser.isEmpty {
                Button(L("Edit SSH", "配置 SSH")) {
                    showingEditSheet = true
                }
                .buttonStyle(.borderedProminent)
                .tint(AppTheme.accent)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(20)
        .background(AppTheme.cardBackground, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(AppTheme.subtleBorder, lineWidth: 0.6))
    }

    // MARK: - Tab 2: Desktop & Network (Remote Desktop + Apps + Port Forwards)

    @ViewBuilder
    private var desktopAndNetworkTabContent: some View {
        streamQualityCard
        appsSectionCard
        portForwardSectionCard
        networkDetailsCard
    }

    private var streamQualityCard: some View {
        let dims = host.resolution.dimensions
        let effectiveBitrate = host.autoBitrate
            ? StreamQualityMath.recommendedBitrateKbps(width: dims.width, height: dims.height, fps: host.refreshRate.fps)
            : host.customBitrateKbps

        return VStack(alignment: .leading, spacing: 12) {
            // Compact Header Row (1:1 macOS RemoteDesktopSectionView)
            let streamActions = HStack(spacing: 6) {
                if supportsSSH {
                    Button {
                        showingProfileSheet = true
                    } label: {
                        Label(L("Host Config", "主机配置"), systemImage: "slider.horizontal.3")
                            .font(.caption.weight(.medium))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }

                Menu {
                    Button {
                        store.startStream(for: host, enablePrivacyScreen: true)
                    } label: {
                        Label(L("Privacy Screen", "隐私屏连接"), systemImage: "eye.slash")
                    }
                    Button {
                        store.startStream(for: host, enablePrivacyScreen: true, enableVirtualDisplay: true)
                    } label: {
                        Label(L("Isolated Virtual Display", "独立虚拟屏连接"), systemImage: "rectangle.on.rectangle.angled")
                    }
                } label: {
                    Image(systemName: "eye.slash")
                        .font(.caption)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(!canConnectDesktop || store.isPreparingStream)

                Menu {
                    ForEach(SecondaryDisplayPlacement.allCases) { pos in
                        Button {
                            store.secondaryDisplayPlacement = pos
                            store.startWirelessSecondaryDisplay(for: host, placement: pos)
                        } label: {
                            Label(
                                L("Extend to \(pos.label)", "扩展到主屏\(pos.label)"),
                                systemImage: store.secondaryDisplayPlacement == pos ? "checkmark" : "display.2"
                            )
                        }
                    }
                } label: {
                    Label(L("Side Display", "无线副屏"), systemImage: "display.2")
                        .font(.caption.weight(.medium))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                } primaryAction: {
                    store.startWirelessSecondaryDisplay(for: host)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(!canConnectDesktop || store.isPreparingStream)

                Button {
                    if canConnectDesktop {
                        store.startStream(for: host)
                    } else {
                        showingPairSheet = true
                    }
                } label: {
                    Label(canConnectDesktop ? L("Stream", "连接桌面") : L("Pair", "配对"), systemImage: canConnectDesktop ? "play.display" : "key.horizontal")
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
                .buttonStyle(.borderedProminent)
                .tint(canConnectDesktop ? AppTheme.accent : AppTheme.warning)
                .controlSize(.small)
                .disabled(activeAddress.isEmpty || store.isPreparingStream)
            }
            .fixedSize(horizontal: true, vertical: false)

            let streamIdentity = HStack(spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(AppTheme.accent.opacity(0.14))
                        .frame(width: 34, height: 34)
                    Image(systemName: "sparkles.tv")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(AppTheme.accent)
                }

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(host.alias)
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                        Text(canConnectDesktop ? L("Paired", "已配对") : L("Unpaired", "未配对"))
                            .font(.caption2.weight(.semibold))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background((canConnectDesktop ? AppTheme.online : AppTheme.warning).opacity(0.14), in: Capsule())
                            .foregroundStyle(canConnectDesktop ? AppTheme.online : AppTheme.warning)
                    }
                    Text("\(activeAddress):\(String(host.httpPort))")
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) {
                    streamIdentity
                        .fixedSize(horizontal: true, vertical: false)
                    Spacer(minLength: 8)
                    streamActions
                }
                VStack(alignment: .leading, spacing: 10) {
                    streamIdentity
                    ScrollView(.horizontal, showsIndicators: false) {
                        streamActions
                    }
                }
            }

            Divider()

            let resPicker = Picker("", selection: Binding(
                get: { host.resolution },
                set: { val in store.updateHost(id: host.id) { $0.resolution = val } }
            )) {
                ForEach(StreamResolutionPreset.allCases) { preset in
                    Text(preset.rawValue).tag(preset)
                }
            }
            .pickerStyle(.segmented)

            let fpsPicker = Picker("", selection: Binding(
                get: { host.refreshRate },
                set: { val in store.updateHost(id: host.id) { $0.refreshRate = val } }
            )) {
                ForEach(StreamRefreshRate.allCases) { rate in
                    Text(rate.label).tag(rate)
                }
            }
            .pickerStyle(.segmented)

            // Responsive Resolution / FPS / Bitrate Strip (single row on landscape, 2 clean rows on portrait iPad)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) {
                    Text(L("Res", "分辨率"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: true, vertical: false)
                    resPicker
                        .frame(minWidth: 220, maxWidth: 260)

                    Text(L("FPS", "帧率"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: true, vertical: false)
                    fpsPicker
                        .frame(minWidth: 220, maxWidth: 260)

                    Spacer(minLength: 6)

                    Text("\(effectiveBitrate / 1000) Mbps")
                        .font(.caption.monospacedDigit().weight(.semibold))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: true, vertical: false)
                }

                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        Text(L("Res", "分辨率"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(width: 40, alignment: .leading)
                        resPicker
                    }
                    HStack(spacing: 8) {
                        Text(L("FPS", "帧率"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(width: 40, alignment: .leading)
                        fpsPicker
                        Text("\(effectiveBitrate / 1000) Mbps")
                            .font(.caption.monospacedDigit().weight(.semibold))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                }
            }

            // Collapsible Advanced Stream & Touch Preferences (keeps main card clutter-free like macOS)
            DisclosureGroup(isExpanded: $showAdvancedStreamOptions) {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text(L("Codec", "视频编码")).font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        Picker("", selection: Binding(
                            get: { host.codec },
                            set: { val in store.updateHost(id: host.id) { $0.codec = val } }
                        )) {
                            ForEach(StreamCodecPreference.allCases) { c in
                                Text(c.rawValue).tag(c)
                            }
                        }
                        .pickerStyle(.segmented)
                        .frame(maxWidth: 240)
                    }

                    Toggle(L("Auto Bitrate", "自动码率"), isOn: Binding(
                        get: { host.autoBitrate },
                        set: { val in store.updateHost(id: host.id) { $0.autoBitrate = val } }
                    ))
                    .font(.caption)

                    if !host.autoBitrate {
                        Slider(
                            value: Binding(
                                get: { Double(host.customBitrateKbps) / 1000.0 },
                                set: { mbps in store.updateHost(id: host.id) { $0.customBitrateKbps = Int(mbps.rounded()) * 1000 } }
                            ),
                            in: 4...120,
                            step: 2
                        )
                        .tint(AppTheme.accent)
                    }

                    Toggle(L("Latency-First Auto Quality", "延迟优先 · 自动降画质防卡顿"), isOn: Binding(
                        get: { host.latencyFirst },
                        set: { val in store.updateHost(id: host.id) { $0.latencyFirst = val } }
                    ))
                    .font(.caption)

                    HStack {
                        Text(L("Touch Input", "触控模式")).font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        Picker("", selection: $store.defaultInputMode) {
                            Text(L("Trackpad", "触控板")).tag(StreamInputMode.trackpad)
                            Text(L("Direct Touch", "直接点击")).tag(StreamInputMode.directTouch)
                        }
                        .pickerStyle(.segmented)
                        .frame(maxWidth: 220)
                    }
                }
                .padding(.top, 8)
            } label: {
                Text(L("Advanced Stream & Touch Options", "高级串流与触控偏好"))
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(14)
        .background(AppTheme.cardBackground, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(AppTheme.subtleBorder, lineWidth: 0.6))
    }

    private var appsSectionCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label(L("Remote Applications", "远端应用"), systemImage: "square.grid.2x2")
                    .font(.headline)
                Spacer()
                if let info = probe?.serverInfo, info.currentGame != 0 {
                    Text(L("Session Active", "运行中"))
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(AppTheme.online.opacity(0.16), in: Capsule())
                        .foregroundStyle(AppTheme.online)
                }
            }

            if let apps = probe?.apps, !apps.isEmpty {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 10)], spacing: 10) {
                    ForEach(apps) { app in
                        Button {
                            store.updateHost(id: host.id) { $0.preferredAppTitle = app.title }
                            store.startStream(for: host, appTitle: app.title)
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: app.title.localizedCaseInsensitiveContains("desktop") ? "macwindow" : "app.fill")
                                    .foregroundStyle(AppTheme.accent)
                                Text(app.title)
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                Spacer()
                                Image(systemName: "play.fill")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            .padding(12)
                            .background(AppTheme.groupedBackground, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        }
                        .buttonStyle(.plain)
                    }
                }
            } else if isReachable && !isPaired {
                Text(L("Pair this device with the host first to load its app list.", "请先完成配对，随后即可加载远端应用列表。"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Text(L("Waiting for host apps to sync automatically in background.", "后台正在自动同步此主机的可用应用列表。"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(16)
        .background(AppTheme.cardBackground, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(AppTheme.subtleBorder, lineWidth: 0.6))
    }

    private var portForwardSectionCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label(L("SSH Port Forwards", "SSH 端口转发"), systemImage: "arrow.left.arrow.right.square")
                    .font(.headline)
                Spacer()
                Button {
                    showingAddForward = true
                } label: {
                    Label(L("Add", "添加"), systemImage: "plus")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }

            if hostForwards.isEmpty {
                Text(L("Forward remote Jupyter, TensorBoard, or web services to 127.0.0.1 over SSH.", "通过 SSH 将远端 Jupyter、TensorBoard 或 Web 服务转发至本机 127.0.0.1 访问。"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(Array(hostForwards.enumerated()), id: \.element.id) { idx, fwd in
                    let running = store.activeForwardIds.contains(fwd.id)
                    HStack(spacing: 10) {
                        Circle()
                            .fill(running ? AppTheme.online : Color.secondary.opacity(0.35))
                            .frame(width: 8, height: 8)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(fwd.label)
                                .font(.subheadline.weight(.medium))
                            Text("127.0.0.1:\(fwd.localPort) → \(fwd.remoteHost):\(fwd.remotePort)")
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if running, let url = fwd.localURL {
                            Link(destination: url) {
                                Image(systemName: "safari")
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                        Button(running ? L("Stop", "停止") : L("Start", "开启")) {
                            Task { await store.togglePortForward(fwd, for: host) }
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(running ? AppTheme.offline : AppTheme.accent)
                        .controlSize(.small)

                        Menu {
                            Button(L("Edit", "编辑")) { editingForward = fwd }
                            Button(L("Delete", "删除"), role: .destructive) { store.deletePortForward(fwd) }
                        } label: {
                            Image(systemName: "ellipsis")
                                .padding(6)
                        }
                    }
                    if idx < hostForwards.count - 1 { Divider() }
                }
            }
        }
        .padding(16)
        .background(AppTheme.cardBackground, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(AppTheme.subtleBorder, lineWidth: 0.6))
    }

    // MARK: - Tab 3: Tools & Workspace

    private var toolsTabContent: some View {
        VStack(spacing: 12) {
            toolActionCard(
                icon: "terminal.fill",
                color: AppTheme.accent,
                title: L("Interactive SSH Terminal", "交互式 SSH 终端"),
                subtitle: L("Open a live PTY shell session directly to \(host.alias).", "直连 \(host.alias) 的交互式终端会话。")
            ) { showingTerminal = true }

            toolActionCard(
                icon: "folder.fill",
                color: .blue,
                title: L("SFTP File Browser", "SFTP 文件浏览与传输"),
                subtitle: L("Browse remote directories, upload, and download files.", "浏览远端目录、上传或下载文件。")
            ) { showingSFTP = true }

            toolActionCard(
                icon: "server.rack",
                color: .purple,
                title: L("Multi-User Host Isolation Profile", "Linux 多用户主机隔离配置"),
                subtitle: L("Configure virtual display (:99), base port, GPU, and encoder.", "配置独立虚拟屏 (:99)、多用户端口、GPU 与编码器。")
            ) { showingProfileSheet = true }

            toolActionCard(
                icon: "key.horizontal.fill",
                color: AppTheme.warning,
                title: L("Desktop Pairing & Certificates", "远程桌面配对与证书"),
                subtitle: L("Account activation, SSH certificate injection, or 4-digit PIN.", "账号一键配对、SSH 证书注入或 PIN 码配对。")
            ) { showingPairSheet = true }
        }
    }

    private func toolActionCard(icon: String, color: Color, title: String, subtitle: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 14) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(color.opacity(0.16))
                        .frame(width: 42, height: 42)
                    Image(systemName: icon)
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(color)
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text(title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.leading)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(14)
            .background(AppTheme.cardBackground, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(AppTheme.subtleBorder, lineWidth: 0.6))
        }
        .buttonStyle(.plain)
    }

    // MARK: - Network Details Card

    private var networkDetailsCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(L("Network & Endpoints", "网络与端口"), systemImage: "network")
                .font(.headline)

            infoRow(L("Active Address", "当前连接地址"), activeAddress.isEmpty ? "--" : activeAddress)
            if !host.lanIPs.isEmpty { infoRow(L("LAN IPs", "局域网 IP"), host.lanIPs.joined(separator: ", ")) }
            if !host.virtualIP.isEmpty { infoRow(L("Mesh Virtual IP", "组网虚拟 IP"), host.virtualIP) }
            infoRow(L("Sunshine HTTP / HTTPS", "Sunshine 端口"), "\(host.httpPort) / \(host.httpsPort)")
            if let ver = probe?.serverInfo?.appVersion { infoRow(L("Host Protocol", "协议版本"), ver) }
            if let url = host.webUIURL(using: activeAddress) {
                Link(destination: url) {
                    Label(L("Open Sunshine WebUI", "打开 Sunshine 网页后台"), systemImage: "safari")
                        .font(.caption.weight(.medium))
                }
                .padding(.top, 4)
            }
        }
        .padding(16)
        .background(AppTheme.cardBackground, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(AppTheme.subtleBorder, lineWidth: 0.6))
    }

    private func infoRow(_ key: String, _ value: String) -> some View {
        HStack {
            Text(key)
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
            Text(value)
                .font(.caption.monospaced())
                .foregroundStyle(.primary)
                .multilineTextAlignment(.trailing)
                .textSelection(.enabled)
        }
    }

    private func wakeHost() async {
        isWakingRemote = true
        defer { isWakingRemote = false }
        do {
            let msg = try await store.activateRemoteHost(host)
            store.showFeedback(msg)
        } catch {
            store.showFeedback(error.localizedDescription, isError: true)
        }
    }
}
