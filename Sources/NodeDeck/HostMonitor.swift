import AppKit
import Combine
import Foundation
import NodeDeckCore

struct ActionFeedback: Identifiable, Equatable {
    enum Kind {
        case info
        case success
        case error
    }

    let id = UUID()
    let kind: Kind
    let message: String
}

enum SidebarFilter: String, CaseIterable, Identifiable {
    case all = "All"
    case online = "Online"
    case mounted = "Mounted"
    case gpu = "GPU"

    var id: String { rawValue }
}

enum SidebarDestination: Hashable {
    case host
    case coopRooms
    case remoteAssist
    case localHost
    case account
}

@MainActor
final class HostMonitor: ObservableObject {
    @Published private(set) var hosts: [SSHHost] = []
    @Published private(set) var snapshots: [String: HostSnapshot] = [:]
    @Published var selectedAlias: String?
    @Published var activeDestination: SidebarDestination = .host
    @Published var sidebarFilter: SidebarFilter = .all
    @Published var pinnedAliases: Set<String>
    @Published private(set) var isScanning = false
    @Published private(set) var isRefreshing = false
    @Published private(set) var scanError: String?

    // Directory mount state
    @Published var mountConfigs: [FolderMountConfig] = []
    @Published private(set) var systemMounts: [SystemMountEntry] = []
    @Published private(set) var mountBusyStates: [String: MountRuntimeState] = [:]
    @Published var mountErrors: [String: String] = [:]
    @Published private(set) var isRcloneAvailable: Bool = false
    @Published var isShowingAddMountSheet = false
    @Published var editingMountConfig: FolderMountConfig?

    // Launch at Login & Silent Start state
    @Published private(set) var launchAtLogin: Bool = false
    @Published private(set) var silentStart: Bool = false

    // SSH Port Forwarding state
    @Published var portForwardConfigs: [SSHPortForwardConfig] = []
    @Published var allPortForwardItems: [PortForwardRuntimeItem] = []
    @Published var isShowingPortForwardSheet = false
    @Published var editingPortForwardConfig: SSHPortForwardConfig?

    // Native Sunshine / Moonlight state
    @Published var sunshineHostConfigs: [SunshineHostConfig] = []
    @Published var localSunshineHostState: SunshineHostState = .notInstalled
    @Published var localHostPermissions: LocalHostPermissionStatus = LocalHostPermissionStatus()
    @Published var isShowingSunshinePairSheet = false
    @Published var sunshinePairTargetHost: SSHHost?

    // Linux Multi-User Host Isolation Profiles
    @Published var hostProfiles: [LinuxHostProfile] = []
    @Published var isShowingHostProfileSheet = false
    @Published var editingHostProfileTarget: SSHHost?

    // VS Code Remote-SSH workspaces state
    @Published private(set) var vscodeRawEntries: [VSCodeRawEntry] = []
    @Published private(set) var isVSCodeInstalled: Bool = false
    @Published var isShowingOpenVSCodePathSheet = false
    @Published var openVSCodePathTargetHost: SSHHost?

    // Device (SSH Host) management state
    @Published var isShowingHostEditorSheet = false
    @Published var editingHostDraft: SSHHostDraft?
    @Published var editingHostTarget: SSHHost?
    @Published var hostPendingDeletion: SSHHost?

    // Unified Account & Built-in Mesh state
    @Published var accountSession: AccountSession = AccountSession()
    @Published var accountDevices: [ControlPlaneDevice] = []
    @Published var syncedAccountDevices: [SyncedDeviceRef] = []
    @Published var meshPeerTransports: [MeshPeerTransport] = []
    @Published var pendingHostAccessRequest: HostAccessAuthRequest? = nil
    @Published var pendingStreamConflictPrompt: StreamConflictPrompt? = nil
    var revokingDeviceIds: Set<String> = []
    var revokingVirtualIPs: Set<String> = []
    let controlPlaneClient = ControlPlaneClient()

    // One-click GitHub Release Auto-Updater state
    @Published var updateState: AppUpdateState = .idle
    @Published var isShowingUpdateSheet = false
    @Published var activeCoopRoomName: String?
    @Published var activeRemoteAssistName: String?
    @Published var pendingDeepLinkInvite: ParsedNodeDeckInvite?
    private var activeCollabEphemeralCertPem: String?

    func handleIncomingDeepLink(_ url: URL) {
        if let parsed = CoopRoomClient.parseInviteLink(url.absoluteString) {
            pendingDeepLinkInvite = parsed
            if parsed.kind == "collab" {
                activeDestination = .remoteAssist
            } else {
                activeDestination = .coopRooms
            }
        }
    }

    /// Manages ephemeral collaborator authorization on macOS Host.
    /// Primary path: `nodedeck-mesh-daemon` handles live zero-restart `/api/pin` + `/api/clients/unpair`
    /// via Sunshine's localhost Web API (no Sunshine restart needed!). We only fall back to editing
    /// `host_state.json` if `sunshine_api_auth.json` has not been established by the daemon.
    func reconcileEphemeralCollabCert(activeCollabRoom: CoopRoom?) {
        let apiAuthMarker = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/NodeDeck/sunshine_api_auth.json")
        if FileManager.default.fileExists(atPath: apiAuthMarker.path) {
            // Live Sunshine Web API is owned by nodedeck-mesh-daemon (zero-restart /api/pin & /api/clients/unpair).
            activeCollabEphemeralCertPem = nil
            return
        }
        let desiredPem: String? = {
            guard let rm = activeCollabRoom,
                  rm.isCollab,
                  rm.myRole == "host",
                  rm.status != "ended",
                  let peer = rm.collabPeer else { return nil }
            let p = peer.certPem.trimmingCharacters(in: .whitespacesAndNewlines)
            return p.isEmpty ? nil : p
        }()

        if let pem = desiredPem {
            if activeCollabEphemeralCertPem == pem { return }
            if let oldPem = activeCollabEphemeralCertPem {
                SunshineHostManager.shared.revokeClientCertificates(matchingCertPem: oldPem)
            }
            if let peer = activeCollabRoom?.collabPeer {
                let cert = ControlPlaneClientCert(
                    deviceId: "collab-ephemeral-\(peer.deviceName)",
                    deviceName: "Collab: \(peer.deviceName)",
                    uniqueId: peer.clientUuid,
                    certPem: pem
                )
                SunshineHostManager.shared.syncAccountClientCertificates([cert])
                activeCollabEphemeralCertPem = pem
            }
        } else if let oldPem = activeCollabEphemeralCertPem {
            activeCollabEphemeralCertPem = nil
            SunshineHostManager.shared.revokeClientCertificates(matchingCertPem: oldPem)
        }
    }

    func revokeActiveCollabEphemeralCertIfNeeded() {
        if let oldPem = activeCollabEphemeralCertPem {
            activeCollabEphemeralCertPem = nil
            SunshineHostManager.shared.revokeClientCertificates(matchingCertPem: oldPem)
        }
    }

    func launchCollabDesktop(
        room: CoopRoom,
        serverURL: String,
        bearerToken: String?,
        guestToken: String?
    ) {
        let hostIp = room.host?.virtualIp.isEmpty == false
            ? room.host!.virtualIp
            : (room.mesh.subnet.replacingOccurrences(of: ".0/24", with: "") + ".1")
        let httpPort = room.hostSunshineHttpPort > 0 ? room.hostSunshineHttpPort : 47989
        let alias = "Collab · \(room.ownerUsername) (\(room.host?.deviceName ?? room.roomCode))"
        MoonlightStreamWindowController.shared.openStream(
            hostAlias: alias,
            address: hostIp,
            httpPort: httpPort,
            appTitle: "Desktop",
            width: streamResolution.width,
            height: streamResolution.height,
            fps: streamRefreshRate.fps,
            enablePrivacyScreen: false,
            peerClientToken: "",
            isEphemeralAuth: true,
            remotePlatform: room.host?.platform ?? "",
            onSessionClosed: { [weak self] in
                Task { @MainActor in
                    try? await CoopRoomClient.endCollab(
                        serverURL: serverURL,
                        bearerToken: bearerToken,
                        guestToken: guestToken,
                        roomId: room.id
                    )
                    CoopRoomClient.clearGuestRoomSession()
                    self?.showFeedback(.info, "临时远程协作已断开，控制权已自动收回")
                }
            }
        )
    }
    @Published var hasAcceptedUserAgreement: Bool = (UserDefaults.standard.string(forKey: UserAgreementPolicy.storageKey) == UserAgreementPolicy.currentVersion)
    @Published var isShowingUserAgreementSheet: Bool = (UserDefaults.standard.string(forKey: UserAgreementPolicy.storageKey) != UserAgreementPolicy.currentVersion)

    func acceptUserAgreement() {
        UserDefaults.standard.set(UserAgreementPolicy.currentVersion, forKey: UserAgreementPolicy.storageKey)
        hasAcceptedUserAgreement = true
        isShowingUserAgreementSheet = false
    }
    private var updateCheckLoopTask: Task<Void, Never>?
    private var updateInstallTask: Task<Void, Never>?

    @Published var feedback: ActionFeedback?

    @Published var refreshInterval: Double {
        didSet {
            UserDefaults.standard.set(refreshInterval, forKey: Self.refreshIntervalKey)
            configureAutoRefresh()
        }
    }

    @Published var streamResolution: StreamResolutionPreset {
        didSet {
            UserDefaults.standard.set(streamResolution.rawValue, forKey: Self.streamResolutionKey)
        }
    }

    @Published var streamRefreshRate: StreamRefreshRate {
        didSet {
            UserDefaults.standard.set(streamRefreshRate.rawValue, forKey: Self.streamRefreshRateKey)
        }
    }

    @Published var secondaryDisplayPlacement: VirtualDisplayPlacement {
        didSet {
            UserDefaults.standard.set(secondaryDisplayPlacement.rawValue, forKey: Self.secondaryDisplayPlacementKey)
        }
    }

    private static let refreshIntervalKey = "nodedeck.refreshInterval"
    private static let streamResolutionKey = "nodedeck.streamResolution"
    private static let streamRefreshRateKey = "nodedeck.streamRefreshRate"
    private static let secondaryDisplayPlacementKey = "nodedeck.secondaryDisplayPlacement"
    static let pinnedAliasesKey = "nodedeck.pinnedAliases"
    static let silentStartKey = "nodedeck.silentStart"
    let configURL: URL
    private let mountsURL: URL
    private var hasStarted = false
    private var scanTask: Task<Void, Never>?
    private var refreshTask: Task<Void, Never>?
    private var autoRefreshTask: Task<Void, Never>?
    private var consecutiveOfflineMisses: [String: Int] = [:]
    private var consecutiveSSHMisses: [String: Int] = [:]
    private var consecutiveFileAgentMisses: [String: Int] = [:]
    private var feedbackDismissTask: Task<Void, Never>?
    private var refreshingAliases = Set<String>()

    init(
        configURL: URL = SSHConfigParser.defaultConfigURL,
        mountsURL: URL = MountManager.defaultConfigFileURL
    ) {
        self.configURL = configURL
        self.mountsURL = mountsURL
        let storedInterval = UserDefaults.standard.double(forKey: Self.refreshIntervalKey)
        self.refreshInterval = storedInterval >= 8 ? storedInterval : 12
        let storedRes = UserDefaults.standard.string(forKey: Self.streamResolutionKey)
            .flatMap(StreamResolutionPreset.init(rawValue:)) ?? .hd1080
        self.streamResolution = storedRes
        let storedFPS = UserDefaults.standard.integer(forKey: Self.streamRefreshRateKey)
        self.streamRefreshRate = StreamRefreshRate(rawValue: storedFPS) ?? .hz60
        self.secondaryDisplayPlacement = VirtualDisplayPlacement.parse(
            UserDefaults.standard.string(forKey: Self.secondaryDisplayPlacementKey)
        )
        let storedPins = UserDefaults.standard.stringArray(forKey: Self.pinnedAliasesKey) ?? []
        self.pinnedAliases = Set(storedPins)
        self.launchAtLogin = LaunchAtLoginManager.isEnabled()
        if UserDefaults.standard.object(forKey: Self.silentStartKey) != nil {
            self.silentStart = UserDefaults.standard.bool(forKey: Self.silentStartKey)
        } else {
            self.silentStart = self.launchAtLogin && LaunchAtLoginManager.isSilentEnabled()
        }
        self.syncedAccountDevices = EmbeddedEasyTierManager.loadSyncedAccountDevices()
    }

    var selectedSnapshot: HostSnapshot? {
        guard let selectedAlias else { return nil }
        return snapshots[selectedAlias]
    }

    var onlineCount: Int {
        snapshots.values.filter { $0.state == .online }.count
    }

    var mountedHostCount: Int {
        hosts.filter { mountedItemsCount(for: $0) > 0 }.count
    }

    var gpuHostCount: Int {
        snapshots.values.filter { !($0.metrics?.gpus.isEmpty ?? true) }.count
    }

    func isPinned(_ alias: String) -> Bool {
        pinnedAliases.contains(alias)
    }

    func togglePin(_ alias: String) {
        if pinnedAliases.contains(alias) {
            pinnedAliases.remove(alias)
        } else {
            pinnedAliases.insert(alias)
        }
        UserDefaults.standard.set(Array(pinnedAliases).sorted(), forKey: Self.pinnedAliasesKey)
    }

    func sortedHosts(matching searchText: String) -> [SSHHost] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let searched = hosts.filter { host in
            let passesSearch: Bool
            if query.isEmpty {
                passesSearch = true
            } else {
                passesSearch = host.allAliases.contains(where: { $0.localizedCaseInsensitiveContains(query) }) ||
                    host.hostName.localizedCaseInsensitiveContains(query) ||
                    host.user.localizedCaseInsensitiveContains(query) ||
                    mountItems(for: host).contains(where: {
                        $0.label.localizedCaseInsensitiveContains(query) ||
                            $0.localPath.localizedCaseInsensitiveContains(query)
                    }) ||
                    vscodeItems(for: host).contains(where: {
                        $0.name.localizedCaseInsensitiveContains(query) ||
                            $0.remotePath.localizedCaseInsensitiveContains(query)
                    })
            }
            guard passesSearch else { return false }

            switch sidebarFilter {
            case .all:
                return true
            case .online:
                return snapshots[host.alias]?.state == .online
            case .mounted:
                return mountedItemsCount(for: host) > 0
            case .gpu:
                return !(snapshots[host.alias]?.metrics?.gpus.isEmpty ?? true)
            }
        }

        return searched.sorted { lhs, rhs in
            let lSnap = snapshots[lhs.alias]
            let rSnap = snapshots[rhs.alias]
            let lOnline = (lSnap?.isCurrentDevice == true) || (lSnap?.state == .online)
            let rOnline = (rSnap?.isCurrentDevice == true) || (rSnap?.state == .online)
            if lOnline != rOnline { return lOnline && !rOnline }
            let lPin = pinnedAliases.contains(lhs.alias)
            let rPin = pinnedAliases.contains(rhs.alias)
            if lPin != rPin { return lPin && !rPin }
            return false
        }
    }

    func start() {
        guard !hasStarted else { return }
        hasStarted = true
        launchAtLogin = LaunchAtLoginManager.isEnabled()

        portForwardConfigs = PortForwardManager.loadConfigs()
        syncPortForwardSnapshots()

        sunshineHostConfigs = SunshineClient.loadSavedHosts()
        hostProfiles = LinuxHostProfileManager.loadProfiles()
        refreshLocalSunshineHostState()
        loadAccountStateFromDisk()

        Task {
            await ensureAutoStartPortForwards()
            reloadMounts()
            reloadVSCodeWorkspaces()
            reloadConfiguration()
            configureAutoRefresh()
        }
        startUpdateCheckLoop()
    }

    func startUpdateCheckLoop() {
        updateCheckLoopTask?.cancel()
        updateCheckLoopTask = Task { [weak self] in
            // Wait briefly after launch so startup stays snappy
            try? await Task.sleep(nanoseconds: 6_000_000_000)
            while !Task.isCancelled {
                guard let self else { break }
                if !self.updateState.isBusy {
                    await self.performUpdateCheck(userInitiated: false)
                }
                // Check silently every 4 hours
                try? await Task.sleep(nanoseconds: 4 * 3_600_000_000_000)
            }
        }
    }

    func checkForUpdates(userInitiated: Bool) {
        if userInitiated {
            isShowingUpdateSheet = true
        }
        Task { [weak self] in
            await self?.performUpdateCheck(userInitiated: userInitiated)
        }
    }

    private func performUpdateCheck(userInitiated: Bool) async {
        if userInitiated || updateState == .idle {
            updateState = .checking
        }
        do {
            let current = AppUpdaterCore.currentAppVersion()
            if let info = try await AppUpdaterCore.checkLatestRelease(currentVersion: current) {
                updateState = .available(info)
            } else {
                updateState = .upToDate(currentVersion: current, checkedAt: Date())
            }
        } catch {
            if userInitiated {
                updateState = .error(error.localizedDescription)
            } else if case .checking = updateState {
                updateState = .idle
            }
        }
    }

    func installAvailableUpdate() {
        guard let info = updateState.availableInfo, !updateState.isBusy else { return }
        updateInstallTask?.cancel()
        updateState = .downloading(info, bytesReceived: 0, totalBytes: info.assetSizeBytes)
        updateInstallTask = Task { [weak self] in
            guard let self else { return }
            do {
                let stagedApp = try await AppUpdaterCore.downloadAndStageMacOSUpdate(
                    info: info,
                    onProgress: { [weak self] received, total in
                        Task { @MainActor in
                            guard let self else { return }
                            if case .downloading = self.updateState {
                                self.updateState = .downloading(info, bytesReceived: received, totalBytes: total)
                            }
                        }
                    },
                    onStageChanged: { [weak self] stage in
                        Task { @MainActor in
                            guard let self else { return }
                            if stage == "verifying" {
                                self.updateState = .verifying(info)
                            }
                        }
                    }
                )
                guard !Task.isCancelled else { return }
                self.updateState = .installing(info)
                try AppUpdaterCore.spawnMacOSReplaceAndRelaunch(stagedAppURL: stagedApp)
                try? await Task.sleep(nanoseconds: 350_000_000)
                self.shutdownAndQuit()
            } catch is CancellationError {
                self.updateState = .available(info)
            } catch {
                self.updateState = .error(error.localizedDescription)
            }
        }
    }

    func cancelUpdateDownload() {
        updateInstallTask?.cancel()
        updateInstallTask = nil
        if let info = updateState.availableInfo {
            updateState = .available(info)
        }
    }

    func stop() {
        scanTask?.cancel()
        refreshTask?.cancel()
        autoRefreshTask?.cancel()
        feedbackDismissTask?.cancel()
        updateCheckLoopTask?.cancel()
        updateInstallTask?.cancel()
        scanTask = nil
        refreshTask = nil
        autoRefreshTask = nil
        feedbackDismissTask = nil
        updateCheckLoopTask = nil
        updateInstallTask = nil
        RoomVoiceManager.shared.leaveVoice()
        PortForwardManager.shared.stopAll()
        MoonlightStreamWindowController.shared.closeCurrentWindow(synchronousCancel: true)
        FileTransferWindowController.shared.closeAll(synchronousRevoke: true)
        revokeActiveCollabEphemeralCertIfNeeded()
        syncPortForwardSnapshots()
        hasStarted = false
    }

    func shutdownAndQuit() {
        // Dismiss any active SwiftUI sheet (e.g. UpdateSheet) first: AppKit silently ignores
        // NSApplication.terminate(nil) whenever a window still has an attached modal sheet!
        for win in NSApplication.shared.windows {
            if let sheet = win.attachedSheet {
                win.endSheet(sheet)
                sheet.orderOut(nil)
            }
            win.orderOut(nil)
        }
        WindowCoordinator.shared.prepareForTermination()
        DisplayPrivacyManager.shared.restoreAllOnTerminate()
        stop()
        NSApplication.shared.terminate(nil)
        // Hard fallback in case any AppKit modal session still vetoes terminate(nil)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
            exit(0)
        }
    }

    func openFileTransfer(for host: SSHHost) {
        let acctDev = accountDevice(for: host)
        let remoteIP = (acctDev?.virtualIp.isEmpty == false ? acctDev!.virtualIp : host.hostName)
        let meshToken = currentPeerFileAuthToken
        let savedToken = RememberedHostAuthStore.shared.token(forKeys: [host.alias, remoteIP]) ?? ""

        guard !meshToken.isEmpty, !remoteIP.isEmpty else {
            openAuthorizedFileTransfer(for: host, remoteIP: remoteIP, peerClientToken: savedToken, isEphemeralAuth: false)
            return
        }

        Task {
            if let ping = await PeerFileTransferClient.ping(
                host: remoteIP,
                authToken: meshToken,
                clientToken: savedToken,
                timeoutMs: 1200
            ), ping.ok, ping.auth_required == true, ping.authorized != true {
                if !savedToken.isEmpty {
                    RememberedHostAuthStore.shared.remove(forKeys: [host.alias, remoteIP])
                }
                self.pendingHostAccessRequest = HostAccessAuthRequest(
                    displayName: host.alias,
                    address: remoteIP,
                    action: .fileTransfer(host: host, remoteIP: remoteIP)
                )
                return
            }
            self.openAuthorizedFileTransfer(for: host, remoteIP: remoteIP, peerClientToken: savedToken, isEphemeralAuth: false)
        }
    }

    func openAuthorizedFileTransfer(
        for host: SSHHost,
        remoteIP: String,
        peerClientToken: String,
        isEphemeralAuth: Bool
    ) {
        let localName = accountSession.deviceName.isEmpty
            ? (Host.current().localizedName ?? ProcessInfo.processInfo.hostName)
            : accountSession.deviceName
        let localIP = accountSession.virtualIp
        FileTransferWindowController.shared.openWindow(
            for: host,
            localDeviceName: localName,
            localIP: localIP,
            remoteIP: remoteIP,
            peerAuthToken: currentPeerFileAuthToken,
            peerClientToken: peerClientToken,
            isEphemeralAuth: isEphemeralAuth
        )
    }

    // MARK: - Launch at Login & Silent Start

    func setLaunchAtLogin(_ enabled: Bool) {
        let l10n = AppLocalization.shared
        do {
            try LaunchAtLoginManager.setEnabled(enabled, silent: silentStart)
            launchAtLogin = LaunchAtLoginManager.isEnabled()
            let msg: String
            if enabled {
                msg = silentStart
                    ? l10n.t("已开启开机自启动（静默常驻菜单栏）", "Enabled Launch at Login (starts silently in Menu Bar).")
                    : l10n.t("已开启开机自启动", "Enabled Launch at Login.")
            } else {
                msg = l10n.t("已关闭开机自启动", "Disabled Launch at Login.")
            }
            showFeedback(.success, msg)
        } catch {
            launchAtLogin = LaunchAtLoginManager.isEnabled()
            showFeedback(.error, l10n.t("设置开机自启动失败：\(error.localizedDescription)", "Launch at Login failed: \(error.localizedDescription)"))
        }
    }

    func setSilentStart(_ enabled: Bool) {
        let l10n = AppLocalization.shared
        silentStart = enabled
        UserDefaults.standard.set(enabled, forKey: Self.silentStartKey)
        if launchAtLogin {
            do {
                try LaunchAtLoginManager.setEnabled(true, silent: enabled)
            } catch {
                showFeedback(.error, l10n.t("更新开机自启参数失败：\(error.localizedDescription)", "Failed to update Launch at Login mode: \(error.localizedDescription)"))
                return
            }
        }
        showFeedback(
            .success,
            enabled
                ? l10n.t("已开启静默启动（启动时驻留菜单栏，不弹出主窗口）", "Enabled Silent Start (launches to Menu Bar without opening main window).")
                : l10n.t("已关闭静默启动（启动时显示主窗口）", "Disabled Silent Start (opens main window on launch).")
        )
    }

    // MARK: - Remote Desktop Targets

    func launchMoonlightDesktop(for host: SSHHost) {
        if let cfg = sunshineConfig(for: host) {
            launchNativeMoonlightStream(
                hostAlias: host.alias,
                address: cfg.address,
                httpPort: cfg.httpPort
            )
        } else {
            let acctDev = accountDevice(for: host)
            let targetAddr = (acctDev?.virtualIp.isEmpty == false ? acctDev!.virtualIp : host.hostName)
            let targetPort = (acctDev?.sunshineHttpPort ?? 0) > 0 ? acctDev!.sunshineHttpPort : 47989
            if !currentPeerFileAuthToken.isEmpty && !targetAddr.isEmpty {
                launchNativeMoonlightStream(
                    hostAlias: host.alias,
                    address: targetAddr,
                    httpPort: targetPort
                )
            } else {
                presentPairSunshine(for: host)
            }
        }
    }

    // MARK: - VS Code Remote-SSH Workspaces

    func reloadVSCodeWorkspaces() {
        Task {
            await refreshVSCodeWorkspaces()
        }
    }

    func refreshVSCodeWorkspaces() async {
        let loaded = await Task.detached(priority: .utility) {
            (
                entries: VSCodeManager.discoverRawEntries(),
                installed: VSCodeManager.isInstalled
            )
        }.value
        vscodeRawEntries = loaded.entries
        isVSCodeInstalled = loaded.installed
    }

    func refreshMeshPeerTransports() async {
        let peers = await Task.detached(priority: .utility) {
            EmbeddedEasyTierManager.fetchLivePeerTransports()
        }.value
        meshPeerTransports = peers
    }

    func meshTransport(for host: SSHHost) -> MeshPeerTransport? {
        let acctDev = accountDevice(for: host)
        // Prefer the cloud account's authoritative virtual IP when available so stale ~/.ssh/config
        // IPs (re-assigned to another device such as a newly enrolled iPad) never resurrect a dead host.
        let candidateAddr = (acctDev?.virtualIp.isEmpty == false ? acctDev!.virtualIp : host.hostName)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !candidateAddr.isEmpty,
           let owner = accountDevices.first(where: { !$0.virtualIp.isEmpty && $0.virtualIp.caseInsensitiveCompare(candidateAddr) == .orderedSame }) {
            let matchesOwner = (acctDev != nil && owner.deviceId == acctDev!.deviceId)
                || owner.deviceName.caseInsensitiveCompare(host.alias) == .orderedSame
            if !matchesOwner {
                return nil
            }
        }
        return EmbeddedEasyTierManager.matchPeerTransport(
            peers: meshPeerTransports,
            address: candidateAddr,
            alias: host.alias
        )
    }

    func vscodeItems(for host: SSHHost) -> [VSCodeWorkspaceItem] {
        VSCodeManager.buildItems(
            for: host,
            rawEntries: vscodeRawEntries,
            allHosts: hosts,
            mountConfigs: mountConfigs
        )
    }

    func openVSCodeWorkspaceCount(for host: SSHHost) -> Int {
        vscodeItems(for: host).filter(\.isOpenInWindow).count
    }

    func presentOpenVSCodePath(for host: SSHHost) {
        openVSCodePathTargetHost = host
        isShowingOpenVSCodePathSheet = true
    }

    func openPrimaryVSCodeOrPicker(for host: SSHHost) {
        let items = vscodeItems(for: host)
        if let first = items.first {
            openVSCodeWorkspace(first, for: host)
        } else {
            presentOpenVSCodePath(for: host)
        }
    }

    func openVSCodeWorkspace(_ item: VSCodeWorkspaceItem, for host: SSHHost, forceNewWindow: Bool = false) {
        Task {
            do {
                try VSCodeManager.openWorkspace(item, forceNewWindow: forceNewWindow)
                showFeedback(.success, "Opening \(item.name) (\(host.alias)) in VS Code…")
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                await refreshVSCodeWorkspaces()
            } catch {
                let msg = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                showFeedback(.error, msg)
            }
        }
    }

    func openVSCodeRemotePath(_ remotePath: String, for host: SSHHost, forceNewWindow: Bool = false) {
        let trimmed = remotePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        isShowingOpenVSCodePathSheet = false
        openVSCodePathTargetHost = nil

        Task {
            let kind: VSCodeWorkspaceKind = trimmed.hasSuffix(".code-workspace") ? .workspaceFile : .folder
            do {
                try VSCodeManager.openRemotePath(
                    authority: host.alias,
                    remotePath: trimmed,
                    kind: kind,
                    forceNewWindow: forceNewWindow
                )
                let label = (trimmed as NSString).lastPathComponent
                showFeedback(.success, "Opening \(label) on \(host.alias) in VS Code…")
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                await refreshVSCodeWorkspaces()
            } catch {
                let msg = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                showFeedback(.error, msg)
            }
        }
    }

    func openVSCodeEmptyWindow(for host: SSHHost) {
        Task {
            do {
                try VSCodeManager.openEmptyHostWindow(authority: host.alias)
                showFeedback(.success, "Connecting VS Code Remote-SSH to \(host.alias)…")
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                await refreshVSCodeWorkspaces()
            } catch {
                let msg = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                showFeedback(.error, msg)
            }
        }
    }

    // MARK: - Mount Management

    func reloadMounts() {
        let url = mountsURL
        Task {
            let loaded = await Task.detached(priority: .utility) {
                (
                    configs: MountManager.loadConfigs(from: url),
                    system: MountManager.activeSystemMounts(),
                    hasRclone: MountManager.findRcloneExecutable() != nil
                )
            }.value
            mountConfigs = loaded.configs
            systemMounts = loaded.system
            isRcloneAvailable = loaded.hasRclone
        }
    }

    func refreshMountStatus() async {
        let latest = await Task.detached(priority: .utility) {
            (
                system: MountManager.activeSystemMounts(),
                hasRclone: MountManager.findRcloneExecutable() != nil
            )
        }.value
        systemMounts = latest.system
        isRcloneAvailable = latest.hasRclone
    }

    private func resolveHost(forMount config: FolderMountConfig) -> SSHHost? {
        hosts.first {
            $0.allAliases.map { $0.lowercased() }.contains(config.hostAlias.lowercased())
        }
    }

    private func autoMountOnlineHostsIfNeeded() async {
        for cfg in mountConfigs where cfg.autoMount {
            if cfg.strategy == .sftpOnly && !isRcloneAvailable {
                continue
            }
            let id = cfg.id.uuidString
            guard mountBusyStates[id] == nil else { continue }
            guard let host = resolveHost(forMount: cfg) else { continue }
            let primaryOnline = snapshots[host.alias]?.state == .online
            let fallbackOnline: Bool = {
                guard let fb = cfg.rcloneFallbackAlias?.lowercased(), !fb.isEmpty,
                      let fbHost = hosts.first(where: { $0.allAliases.map { $0.lowercased() }.contains(fb) })
                else { return false }
                return snapshots[fbHost.alias]?.state == .online
            }()
            guard primaryOnline || fallbackOnline else { continue }

            let existing = mountItems(for: host).first { $0.id == id }
            if existing?.isMounted == true { continue }
            mountBusyStates[id] = .mounting
            try? await MountManager.mount(config: cfg, host: host)
            mountBusyStates.removeValue(forKey: id)
        }
        await refreshMountStatus()
    }

    func mountItems(for host: SSHHost) -> [FolderMountItem] {
        MountManager.buildItems(
            for: host,
            configs: mountConfigs,
            systemMounts: systemMounts,
            busyStates: mountBusyStates,
            errors: mountErrors
        )
    }

    func mountedItemsCount(for host: SSHHost) -> Int {
        mountItems(for: host).filter(\.isMounted).count
    }

    func presentAddMount(for host: SSHHost) {
        let homeDir = snapshots[host.alias]?.metrics?.homeDirectory ?? "/home/\(host.user)"
        let suggestedRemote = snapshots[host.alias]?.metrics?.candidateDirectories.first ?? homeDir
        let suggestedLocal = MountManager.suggestedLocalPath(
            hostAlias: host.alias,
            remotePath: suggestedRemote
        )
        let label = (suggestedLocal as NSString).lastPathComponent
        let isIPv4LAN = host.routeKind == .directLAN && !host.hostName.lowercased().hasPrefix("fe80:")
        editingMountConfig = FolderMountConfig(
            hostAlias: host.alias,
            label: label,
            remotePath: suggestedRemote,
            localPath: suggestedLocal,
            autoMount: true,
            strategy: isIPv4LAN ? .smbFirst : .sftpOnly,
            smbEndpoints: isIPv4LAN ? [host.hostName] : [],
            smbShare: isIPv4LAN ? FolderMountConfig.inferredSMBShare(from: suggestedRemote, user: host.user) : nil,
            smbUser: host.user
        )
        isShowingAddMountSheet = true
    }

    func presentEditMount(_ config: FolderMountConfig) {
        editingMountConfig = config
        isShowingAddMountSheet = true
    }

    func saveMountConfig(_ config: FolderMountConfig, mountImmediately: Bool) {
        var updated = mountConfigs
        if let existingIndex = updated.firstIndex(where: { $0.id == config.id }) {
            updated[existingIndex] = config
        } else {
            updated.append(config)
        }
        mountConfigs = updated
        persistMountConfigs(updated)
        isShowingAddMountSheet = false
        editingMountConfig = nil

        if mountImmediately {
            Task {
                let id = config.id.uuidString
                if let host = resolveHost(forMount: config),
                   let current = mountItems(for: host).first(where: { $0.id == id }),
                   current.isMounted {
                    mountBusyStates[id] = .unmounting
                    try? await MountManager.unmount(localPath: current.localPath, sourceKind: current.sourceKind)
                    mountBusyStates.removeValue(forKey: id)
                    await refreshMountStatus()
                }
                mountFolder(config)
            }
        } else {
            showFeedback(.success, "Saved mount configuration \"\(config.label)\".")
        }
    }

    func toggleAutoMount(for config: FolderMountConfig) {
        guard let index = mountConfigs.firstIndex(where: { $0.id == config.id }) else { return }
        mountConfigs[index].autoMount.toggle()
        persistMountConfigs(mountConfigs)
    }

    func removeMountConfig(_ config: FolderMountConfig) {
        let id = config.id.uuidString
        Task {
            let items = resolveHost(forMount: config).map { mountItems(for: $0) } ?? []
            if let existing = items.first(where: { $0.id == id }), existing.isMounted {
                mountBusyStates[id] = .unmounting
                try? await MountManager.unmount(localPath: config.expandedLocalPath, sourceKind: existing.sourceKind)
                mountBusyStates.removeValue(forKey: id)
            }
            mountConfigs.removeAll { $0.id == config.id }
            mountErrors.removeValue(forKey: id)
            persistMountConfigs(mountConfigs)
            await refreshMountStatus()
            showFeedback(.info, "Removed mount \"\(config.label)\".")
        }
    }

    func mountFolder(_ config: FolderMountConfig) {
        let id = config.id.uuidString
        guard mountBusyStates[id] == nil else { return }

        mountBusyStates[id] = .mounting
        mountErrors.removeValue(forKey: id)
        let host = resolveHost(forMount: config)

        Task {
            do {
                try await MountManager.mount(config: config, host: host)
                mountBusyStates.removeValue(forKey: id)
                await refreshMountStatus()
                showFeedback(.success, "Mounted \(config.displayLocalPath)")
            } catch {
                mountBusyStates.removeValue(forKey: id)
                let msg = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                mountErrors[id] = msg
                await refreshMountStatus()
                showFeedback(.error, msg)
            }
        }
    }

    func switchMountToSMB(_ item: FolderMountItem) {
        guard let config = item.config, mountBusyStates[item.id] == nil else { return }
        mountBusyStates[item.id] = .mounting
        mountErrors.removeValue(forKey: item.id)
        let host = resolveHost(forMount: config)

        Task {
            do {
                if item.isMounted {
                    try await MountManager.unmount(localPath: item.localPath, sourceKind: item.sourceKind)
                }
                try await MountManager.mount(config: config, host: host, preferSMBOnlyUpgrade: true)
                mountBusyStates.removeValue(forKey: item.id)
                await refreshMountStatus()
                showFeedback(.success, "Switched \(config.displayLocalPath) to LAN SMB3")
            } catch {
                // Restore fallback mount if SMB was still unreachable
                try? await MountManager.mount(config: config, host: host)
                mountBusyStates.removeValue(forKey: item.id)
                let msg = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                await refreshMountStatus()
                showFeedback(.error, msg)
            }
        }
    }

    func unmountItem(_ item: FolderMountItem) {
        guard mountBusyStates[item.id] == nil else { return }
        mountBusyStates[item.id] = .unmounting
        mountErrors.removeValue(forKey: item.id)

        Task {
            do {
                try await MountManager.unmount(localPath: item.localPath, sourceKind: item.sourceKind)
                mountBusyStates.removeValue(forKey: item.id)
                await refreshMountStatus()
                showFeedback(.info, "Unmounted \(item.displayLocalPath)")
            } catch {
                mountBusyStates.removeValue(forKey: item.id)
                let msg = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                mountErrors[item.id] = msg
                await refreshMountStatus()
                showFeedback(.error, msg)
            }
        }
    }

    func openPrimaryMountOrComposer(for host: SSHHost) {
        let items = mountItems(for: host)
        if let mounted = items.first(where: \.isMounted) {
            openMountInFinder(mounted)
        } else if let firstConfig = items.first?.config {
            mountFolder(firstConfig)
        } else {
            presentAddMount(for: host)
        }
    }

    func openMountInFinder(_ item: FolderMountItem) {
        if let err = TerminalLauncher.openInFinder(item.localPath) {
            showFeedback(.error, err)
        }
    }

    func openMountInTerminal(_ item: FolderMountItem) {
        if let err = TerminalLauncher.openLocalDirectoryInTerminal(item.localPath) {
            showFeedback(.error, err)
        }
    }

    func openSSHInTerminal(for host: SSHHost) {
        if let err = TerminalLauncher.openTerminal(for: host) {
            showFeedback(.error, err)
        }
    }

    // Port Forwarding, Sunshine/HostProfile, and Device CRUD methods live in
    // HostMonitor+PortForwards.swift, HostMonitor+Sunshine.swift, and HostMonitor+Hosts.swift.

    func showFeedback(_ kind: ActionFeedback.Kind, _ message: String) {
        feedbackDismissTask?.cancel()
        let next = ActionFeedback(kind: kind, message: message)
        feedback = next

        let delayNs: UInt64 = kind == .error ? 6_000_000_000 : 2_800_000_000
        feedbackDismissTask = Task {
            try? await Task.sleep(nanoseconds: delayNs)
            guard !Task.isCancelled else { return }
            if feedback?.id == next.id {
                feedback = nil
            }
        }
    }

    func dismissFeedback() {
        feedbackDismissTask?.cancel()
        feedback = nil
    }

    func persistMountConfigs(_ configs: [FolderMountConfig]) {
        let url = mountsURL
        Task.detached(priority: .utility) {
            try? MountManager.saveConfigs(configs, to: url)
        }
    }

    // MARK: - Device Identity & Capabilities

    func accountDevice(for host: SSHHost) -> ControlPlaneDevice? {
        let hostIp = host.hostName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !hostIp.isEmpty,
           let byIp = accountDevices.first(where: { !$0.virtualIp.isEmpty && $0.virtualIp.caseInsensitiveCompare(hostIp) == .orderedSame }) {
            return byIp
        }
        let tracked = loadSyncedAccountAliases()
        if let ref = SyncedDeviceRef.match(host: host, in: syncedAccountDevices, syncedAliases: tracked),
           let byId = accountDevices.first(where: { !$0.deviceId.isEmpty && $0.deviceId == ref.deviceId }) {
            return byId
        }
        let trackedLower = Set(tracked.map { $0.lowercased() })
        let hostAliasesLower = Set(host.allAliases.map { $0.lowercased() })
        guard !trackedLower.isDisjoint(with: hostAliasesLower) else {
            return nil
        }
        return accountDevices.first { dev in
            !dev.deviceName.isEmpty &&
            host.allAliases.contains { $0.caseInsensitiveCompare(dev.deviceName) == .orderedSame }
        }
    }

    func isCurrentDevice(_ host: SSHHost) -> Bool {
        let localIPs = RemoteMetricsCollector.localInterfaceIPv4Addresses()
        let lowerHost = host.hostName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        if !accountSession.virtualIp.isEmpty,
           lowerHost == accountSession.virtualIp.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            return true
        }
        if let dev = accountDevice(for: host),
           !accountSession.deviceId.isEmpty,
           dev.deviceId == accountSession.deviceId {
            return true
        }
        if host.proxyJump == nil && localIPs.contains(lowerHost) {
            return true
        }
        if host.proxyJump == nil && host.port == 22 &&
            (lowerHost == "127.0.0.1" || lowerHost == "localhost" || lowerHost == "::1") {
            return true
        }
        if !accountSession.deviceName.isEmpty,
           host.allAliases.contains(where: { $0.caseInsensitiveCompare(accountSession.deviceName) == .orderedSame }),
           (lowerHost.isEmpty || localIPs.contains(lowerHost) || lowerHost == accountSession.virtualIp.lowercased()) {
            return true
        }
        return false
    }

    func resolvedPlatform(for host: SSHHost) -> DevicePlatform {
        if isCurrentDevice(host) {
            return .macos
        }
        if let dev = accountDevice(for: host) {
            let p = DevicePlatform(rawPlatform: dev.platform)
            if p != .unknown { return p }
        }
        if let m = snapshots[host.alias]?.metrics {
            let p = DevicePlatform(rawPlatform: nil, osName: m.osName)
            if p != .unknown { return p }
        }
        if let prev = snapshots[host.alias]?.platform, prev != .unknown {
            return prev
        }
        return .unknown
    }

    func refreshSnapshotIdentities() {
        for host in hosts {
            if var snap = snapshots[host.alias] {
                let isSelf = isCurrentDevice(host)
                let plat = resolvedPlatform(for: host)
                if snap.isCurrentDevice != isSelf || snap.platform != plat {
                    snap.isCurrentDevice = isSelf
                    snap.platform = plat
                    if isSelf {
                        snap.state = .online
                        snap.latencyMilliseconds = 0.1
                        snap.message = nil
                    }
                    snapshots[host.alias] = snap
                }
            }
        }
    }

    // MARK: - SSH Discovery & Streaming Refresh

    func reloadConfiguration() {
        scanTask?.cancel()
        refreshTask?.cancel()
        isRefreshing = false
        isScanning = true
        scanError = nil

        reloadMounts()
        reloadVSCodeWorkspaces()

        let url = configURL
        scanTask = Task {
            do {
                let discovered = try await Task.detached(priority: .userInitiated) {
                    try SSHConfigParser.discover(configURL: url)
                }.value

                guard !Task.isCancelled else { return }

                let oldSnapshots = snapshots
                var nextSnapshots: [String: HostSnapshot] = [:]
                for host in discovered {
                    let previous = oldSnapshots[host.alias]
                    let isSelf = isCurrentDevice(host)
                    let plat = resolvedPlatform(for: host)
                    nextSnapshots[host.alias] = HostSnapshot(
                        host: host,
                        state: isSelf ? .online : (previous?.state ?? .idle),
                        metrics: previous?.metrics,
                        latencyMilliseconds: isSelf ? 0.1 : previous?.latencyMilliseconds,
                        lastUpdated: previous?.lastUpdated,
                        message: isSelf ? nil : previous?.message,
                        isCurrentDevice: isSelf,
                        platform: plat,
                        sshReachable: previous?.sshReachable ?? false,
                        sunshineReachable: previous?.sunshineReachable ?? false,
                        meshReachable: previous?.meshReachable ?? false,
                        pingReachable: isSelf || (previous?.pingReachable ?? false),
                        fileAgentReachable: previous?.fileAgentReachable ?? false,
                        sshErrorMessage: isSelf ? nil : previous?.sshErrorMessage
                    )
                }

                hosts = discovered
                snapshots = nextSnapshots
                isScanning = false

                if selectedAlias == nil || nextSnapshots[selectedAlias ?? ""] == nil {
                    selectedAlias = sortedHosts(matching: "").first?.alias ?? discovered.first?.alias
                }

                refreshAll()
            } catch {
                guard !Task.isCancelled else { return }
                isScanning = false
                scanError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                hosts = []
                snapshots = [:]
                selectedAlias = nil
            }
        }
    }

    func refreshAll() {
        guard !hosts.isEmpty else { return }
        refreshTask?.cancel()

        let hostsToProbe = hosts
        isRefreshing = true

        for host in hostsToProbe {
            if var snapshot = snapshots[host.alias] {
                let isSelf = isCurrentDevice(host)
                snapshot.isCurrentDevice = isSelf
                snapshot.platform = resolvedPlatform(for: host)
                // Never interrupt an already-known .online or .offline host back to .checking!
                // Only show .checking on brand-new hosts that have never completed a probe yet.
                if isSelf {
                    snapshot.state = .online
                } else if snapshot.state == .idle {
                    snapshot.state = .checking
                }
                snapshots[host.alias] = snapshot
            }
        }

        refreshTask = Task {
            await refreshMountStatus()
            await refreshVSCodeWorkspaces()
            await refreshMeshPeerTransports()

            // Snapshot context values on MainActor before dispatching parallel probes
            struct ProbeJob: Sendable {
                let host: SSHHost
                let platform: DevicePlatform
                let sunshineAddress: String?
                let sunshineHttpPort: Int
                let meshOnline: Bool
                let meshLatencyMs: Double?
                let isCurrentDevice: Bool
            }

            let jobs: [ProbeJob] = hostsToProbe.map { host in
                let isSelf = self.isCurrentDevice(host)
                let plat = self.resolvedPlatform(for: host)
                let sunCfg = self.sunshineConfig(for: host)
                let acctDev = self.accountDevice(for: host)
                let mesh = self.meshTransport(for: host)
                let sunPort = sunCfg?.httpPort ?? (acctDev?.sunshineHttpPort ?? 47989)
                let sunAddr = sunCfg?.address ?? (acctDev?.virtualIp.isEmpty == false ? acctDev!.virtualIp : host.hostName)
                let meshLat: Double? = mesh.flatMap { ($0.latencyMs ?? 0) > 0 ? $0.latencyMs : nil }
                return ProbeJob(
                    host: host,
                    platform: plat,
                    sunshineAddress: sunAddr,
                    sunshineHttpPort: sunPort > 0 ? sunPort : 47989,
                    meshOnline: mesh != nil,
                    meshLatencyMs: meshLat,
                    isCurrentDevice: isSelf
                )
            }

            let peerAuthTok = self.currentPeerFileAuthToken
            await withTaskGroup(of: (String, HostProbeResult).self) { group in
                for job in jobs {
                    group.addTask {
                        let res = await RemoteMetricsCollector.probeHost(
                            host: job.host,
                            platform: job.platform,
                            sunshineAddress: job.sunshineAddress,
                            sunshineHttpPort: job.sunshineHttpPort,
                            meshOnline: job.meshOnline,
                            meshLatencyMs: job.meshLatencyMs,
                            isCurrentDevice: job.isCurrentDevice,
                            peerAuthToken: peerAuthTok
                        )
                        return (job.host.alias, res)
                    }
                }

                for await (alias, result) in group {
                    guard !Task.isCancelled else { break }
                    guard var snapshot = snapshots[alias] else { continue }
                    apply(result, to: &snapshot)
                    snapshots[alias] = snapshot
                    if snapshot.state == .online && snapshot.sshReachable && !snapshot.isCurrentDevice {
                        Task {
                            await self.autoMountOnlineHostsIfNeeded()
                        }
                    }
                }
            }

            if !Task.isCancelled {
                await autoMountOnlineHostsIfNeeded()
                isRefreshing = false
            }
        }
    }

    func refresh(alias: String) {
        guard !refreshingAliases.contains(alias) else { return }
        guard var snapshot = snapshots[alias] else { return }

        let host = snapshot.host
        let isSelf = isCurrentDevice(host)
        let plat = resolvedPlatform(for: host)
        snapshot.isCurrentDevice = isSelf
        snapshot.platform = plat

        if isSelf {
            snapshot.state = .online
            snapshot.latencyMilliseconds = 0.1
            snapshot.message = nil
            snapshots[alias] = snapshot
            return
        }

        refreshingAliases.insert(alias)
        // Silent background re-probe: never interrupt .online / .offline state into .checking
        if snapshot.state == .idle {
            snapshot.state = .checking
            snapshots[alias] = snapshot
        }

        Task {
            await refreshMountStatus()
            await refreshMeshPeerTransports()
            let sunCfg = self.sunshineConfig(for: host)
            let acctDev = self.accountDevice(for: host)
            let mesh = self.meshTransport(for: host)
            let sunPort = sunCfg?.httpPort ?? (acctDev?.sunshineHttpPort ?? 47989)
            let sunAddr = sunCfg?.address ?? (acctDev?.virtualIp.isEmpty == false ? acctDev!.virtualIp : host.hostName)
            let meshLat: Double? = mesh.flatMap { ($0.latencyMs ?? 0) > 0 ? $0.latencyMs : nil }

            let result = await RemoteMetricsCollector.probeHost(
                host: host,
                platform: plat,
                sunshineAddress: sunAddr,
                sunshineHttpPort: sunPort > 0 ? sunPort : 47989,
                meshOnline: mesh != nil,
                meshLatencyMs: meshLat,
                isCurrentDevice: false,
                peerAuthToken: self.currentPeerFileAuthToken
            )
            refreshingAliases.remove(alias)

            guard var updated = snapshots[alias] else { return }
            apply(result, to: &updated)
            snapshots[alias] = updated
        }
    }

    func setHostSunshineBusy(_ alias: String, busy: Bool) {
        if var snap = snapshots[alias] {
            snap.sunshineBusy = busy
            snapshots[alias] = snap
        }
    }

    private func apply(_ result: HostProbeResult, to snapshot: inout HostSnapshot) {
        let alias = snapshot.host.alias
        snapshot.isCurrentDevice = isCurrentDevice(snapshot.host)
        if let det = result.detectedPlatform, det != .unknown {
            snapshot.platform = det
        } else {
            let resolved = resolvedPlatform(for: snapshot.host)
            if resolved != .unknown {
                snapshot.platform = resolved
            }
        }

        if snapshot.isCurrentDevice || result.isReachable {
            consecutiveOfflineMisses[alias] = 0
            snapshot.state = .online
            snapshot.sunshineReachable = result.sunshineReachable
            snapshot.sunshineBusy = snapshot.isCurrentDevice
                ? (localSunshineHostState == .running && SunshineHostManager.shared.hasActiveStreamSession())
                : result.sunshineBusy
            snapshot.meshReachable = result.meshReachable
            snapshot.pingReachable = result.pingReachable
            if let lat = result.latencyMilliseconds {
                snapshot.latencyMilliseconds = lat
            }

            // Hysteresis for SSH & Peer File Agent so a single transient WAN hiccup never flickers buttons off
            if result.sshReachable {
                consecutiveSSHMisses[alias] = 0
                snapshot.sshReachable = true
            } else if snapshot.sshReachable {
                let misses = (consecutiveSSHMisses[alias] ?? 0) + 1
                consecutiveSSHMisses[alias] = misses
                if misses >= 2 {
                    snapshot.sshReachable = false
                }
            } else {
                snapshot.sshReachable = false
            }

            if result.fileAgentReachable {
                consecutiveFileAgentMisses[alias] = 0
                snapshot.fileAgentReachable = true
            } else if snapshot.fileAgentReachable {
                let misses = (consecutiveFileAgentMisses[alias] ?? 0) + 1
                consecutiveFileAgentMisses[alias] = misses
                if misses >= 2 {
                    snapshot.fileAgentReachable = false
                }
            } else {
                snapshot.fileAgentReachable = false
            }

            if let metrics = result.metrics {
                snapshot.metrics = metrics
                snapshot.lastUpdated = metrics.capturedAt
                snapshot.sshErrorMessage = nil
            } else {
                snapshot.lastUpdated = Date()
                if !snapshot.sshReachable {
                    snapshot.sshErrorMessage = result.errorMessage
                }
            }
            snapshot.message = nil

            // Auto-register discovered paired Sunshine endpoint (e.g. Windows PC on LAN/Mesh without SSH)
            if result.sunshineReachable,
               result.sunshinePaired == true,
               sunshineConfig(for: snapshot.host) == nil {
                let cfg = SunshineHostConfig(
                    hostAlias: snapshot.host.alias,
                    address: snapshot.host.hostName,
                    httpPort: result.sunshineHttpPort ?? 47989,
                    httpsPort: result.sunshineHttpsPort ?? 47984,
                    serverName: result.sunshineServerName ?? snapshot.host.alias,
                    isPaired: true
                )
                sunshineHostConfigs.append(cfg)
                try? SunshineClient.saveHosts(sunshineHostConfigs)
            }
        } else {
            // Confirm definitively before flipping an online host to offline (eliminates false WAN blips)
            if snapshot.state == .online {
                let misses = (consecutiveOfflineMisses[alias] ?? 0) + 1
                consecutiveOfflineMisses[alias] = misses
                if misses < 2 {
                    // Keep .online seamlessly and trigger a silent confirmation check 2s later
                    Task { [weak self] in
                        try? await Task.sleep(nanoseconds: 2_000_000_000)
                        await MainActor.run {
                            self?.refresh(alias: alias)
                        }
                    }
                    return
                }
            }
            consecutiveOfflineMisses[alias] = 0
            consecutiveSSHMisses[alias] = 0
            consecutiveFileAgentMisses[alias] = 0
            snapshot.state = .offline
            snapshot.sshReachable = false
            snapshot.sunshineReachable = false
            snapshot.meshReachable = false
            snapshot.pingReachable = false
            snapshot.fileAgentReachable = false
            snapshot.latencyMilliseconds = nil
            snapshot.message = result.errorMessage
            snapshot.sshErrorMessage = result.errorMessage
        }
    }

    private func configureAutoRefresh() {
        autoRefreshTask?.cancel()

        let interval = max(8.0, refreshInterval > 0 ? refreshInterval : 12.0)

        autoRefreshTask = Task {
            while !Task.isCancelled {
                do {
                    try await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
                } catch {
                    return
                }
                guard !Task.isCancelled else { return }
                if !isRefreshing {
                    refreshAll()
                }
            }
        }
    }
}
