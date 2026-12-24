import Combine
import Foundation
import Security
import SwiftUI
import UIKit

struct HostAccessPromptRequest: Identifiable {
    enum Action {
        case stream(
            host: HostRecord,
            appTitle: String?,
            enablePrivacyScreen: Bool,
            enableVirtualDisplay: Bool,
            virtualDisplayMode: String = "isolated",
            virtualDisplayPlacement: SecondaryDisplayPlacement = .right
        )
        case fileBrowser(host: HostRecord, onAuthorized: @MainActor () -> Void)
    }

    let id = UUID()
    let host: HostRecord
    let peerHost: String
    let peerPort: Int
    let meshToken: String
    let action: Action
}

@MainActor
final class AppStore: ObservableObject {
    @Published var hosts: [HostRecord] = []
    @Published var selectedHostId: String?
    @Published var sidebarFilter: SidebarFilter = .all
    @Published var probes: [String: HostProbeSnapshot] = [:]
    @Published var hostProfiles: [LinuxHostProfile] = []
    @Published var portForwards: [SSHPortForwardConfig] = []
    @Published var activeForwardIds: Set<UUID> = []
    @Published var feedbackMessage: String?
    @Published var feedbackIsError: Bool = false
    @Published var account: AccountSession = AccountSession()
    @Published var accountDevices: [ControlPlaneDevice] = []
    @Published var isSyncingAccount = false
    @Published var accountStatusMessage: String?
    @Published var accountErrorMessage: String?
    static let currentTermsVersion = "2026-12-v1"
    private static let acceptedTermsKey = "nodedeck.ios.acceptedTermsVersion"

    @Published var hasAcceptedUserAgreement: Bool = (UserDefaults.standard.string(forKey: "nodedeck.ios.acceptedTermsVersion") == "2026-12-v1")
    @Published var isShowingUserAgreement: Bool = (UserDefaults.standard.string(forKey: "nodedeck.ios.acceptedTermsVersion") != "2026-12-v1")
    @Published var isShowingCoopRooms: Bool = false
    @Published var isShowingRemoteAssist: Bool = false
    @Published var pendingDeepLinkURL: String? = nil

    func handleIncomingDeepLink(_ url: URL) {
        let s = url.absoluteString
        guard let parsed = parseIOSInvite(s) else { return }
        pendingDeepLinkURL = s
        if parsed.kind == "collab" {
            isShowingRemoteAssist = true
        } else {
            isShowingCoopRooms = true
        }
    }

    func acceptUserAgreement() {
        UserDefaults.standard.set(Self.currentTermsVersion, forKey: Self.acceptedTermsKey)
        hasAcceptedUserAgreement = true
        isShowingUserAgreement = false
    }

    struct StreamBusyPrompt: Identifiable {
        let id = UUID()
        let host: HostRecord
        let appTitle: String?
        let enablePrivacyScreen: Bool
        let enableVirtualDisplay: Bool
        let virtualDisplayMode: String
        let virtualDisplayPlacement: SecondaryDisplayPlacement
    }

    @Published var secondaryDisplayPlacement: SecondaryDisplayPlacement = SecondaryDisplayPlacement(
        rawValue: UserDefaults.standard.string(forKey: "nodedeck.ios.secondaryDisplayPlacement") ?? "right"
    ) ?? .right {
        didSet {
            UserDefaults.standard.set(secondaryDisplayPlacement.rawValue, forKey: "nodedeck.ios.secondaryDisplayPlacement")
        }
    }

    @Published var activeStream: ActiveStreamTarget?
    weak var activeStreamSession: MoonlightStreamSession?
    private var prepareStreamTask: Task<Void, Never>?
    @Published var pendingHostAccessRequest: HostAccessPromptRequest?
    @Published var pendingStreamBusyPrompt: StreamBusyPrompt?
    @Published var isPreparingStream = false
    @Published var streamPrepStatus: String?
    @Published var updateState: AppUpdateState = .idle
    @Published var refreshIntervalSeconds: Int = 12 {
        didSet {
            let clamped = max(8, refreshIntervalSeconds)
            if clamped != refreshIntervalSeconds {
                refreshIntervalSeconds = clamped
                return
            }
            UserDefaults.standard.set(clamped, forKey: "nodedeck.ios.refreshInterval")
            restartMetricsAutoRefresh()
        }
    }
    @Published var swapCmdToCtrl: Bool = true {
        didSet {
            UserDefaults.standard.set(swapCmdToCtrl, forKey: "nodedeck.ios.swapCmdToCtrl")
        }
    }
    @Published var defaultInputMode: StreamInputMode = .trackpad {
        didSet {
            UserDefaults.standard.set(defaultInputMode.rawValue, forKey: "nodedeck.ios.inputMode")
        }
    }

    let mesh = MeshManager()

    private let controlPlane = ControlPlaneClient()
    private var heartbeatTask: Task<Void, Never>?
    private var autoRefreshTask: Task<Void, Never>?
    private var feedbackDismissTask: Task<Void, Never>?
    private var updateDownloadTask: Task<Void, Never>?
    private var meshTriggeredHostIds = Set<String>()
    private var inFlightProbeIds = Set<String>()
    private var revokingDeviceIds: Set<String> = []
    private var revokingVirtualIPs: Set<String> = []
    private var consecutiveOfflineMisses: [String: Int] = [:]
    private var consecutiveSshMisses: [String: Int] = [:]
    private var consecutiveFileAgentMisses: [String: Int] = [:]
    private var consecutiveSunshineMisses: [String: Int] = [:]
    private var pendingConfirmTasks: [String: Task<Void, Never>] = [:]
    private var lastAutoPairAttempt: [String: Date] = [:]
    private var cancellables = Set<AnyCancellable>()

    private static var hostsFileURL: URL {
        SunshineClient.appSupportDirectoryURL.appendingPathComponent("ios-hosts.json")
    }

    private static var profilesFileURL: URL {
        SunshineClient.appSupportDirectoryURL.appendingPathComponent("host-profiles.json")
    }

    private static var forwardsFileURL: URL {
        SunshineClient.appSupportDirectoryURL.appendingPathComponent("port-forwards.json")
    }

    private static var accountFileURL: URL {
        SunshineClient.appSupportDirectoryURL.appendingPathComponent("account.json")
    }

    private static var deviceIdFileURL: URL {
        SunshineClient.appSupportDirectoryURL.appendingPathComponent("device-id.txt")
    }

    private static var rememberedTokensFileURL: URL {
        SunshineClient.appSupportDirectoryURL.appendingPathComponent("remembered_host_tokens.json")
    }

    private var rememberedHostTokens: [String: String] = {
        guard let data = try? Data(contentsOf: SunshineClient.appSupportDirectoryURL.appendingPathComponent("remembered_host_tokens.json")),
              let map = try? JSONDecoder().decode([String: String].self, from: data) else { return [:] }
        return map
    }()
    private var ephemeralHostTokens: [String: String] = [:]

    private func hostAuthKeys(for host: HostRecord) -> [String] {
        [host.id, host.alias, host.virtualIP, host.address]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty }
    }

    func clientToken(for host: HostRecord) -> String {
        for k in hostAuthKeys(for: host) {
            if let t = ephemeralHostTokens[k], !t.isEmpty { return t }
        }
        for k in hostAuthKeys(for: host) {
            if let t = rememberedHostTokens[k], !t.isEmpty { return t }
        }
        return ""
    }

    func isEphemeralAuth(for host: HostRecord) -> Bool {
        let keys = hostAuthKeys(for: host)
        let hasEphem = keys.contains { !(ephemeralHostTokens[$0] ?? "").isEmpty }
        let hasSaved = keys.contains { !(rememberedHostTokens[$0] ?? "").isEmpty }
        return hasEphem && !hasSaved
    }

    func saveEphemeralToken(_ token: String, for host: HostRecord) {
        let t = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        for k in hostAuthKeys(for: host) {
            ephemeralHostTokens[k] = t
        }
    }

    func rememberHostAuth(for host: HostRecord, peerHost: String?, peerPort: Int, meshToken: String, clientToken: String) {
        let t = clientToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        for k in hostAuthKeys(for: host) {
            ephemeralHostTokens.removeValue(forKey: k)
            rememberedHostTokens[k] = t
        }
        if let data = try? JSONEncoder().encode(rememberedHostTokens) {
            try? data.write(to: Self.rememberedTokensFileURL, options: .atomic)
        }
        if let pHost = peerHost, !pHost.isEmpty, !meshToken.isEmpty {
            Task.detached(priority: .userInitiated) {
                _ = await PeerFileClient.shared.rememberSession(host: pHost, port: peerPort, token: meshToken, clientToken: t)
            }
        }
    }

    func clearHostTokens(for host: HostRecord) {
        for k in hostAuthKeys(for: host) {
            ephemeralHostTokens.removeValue(forKey: k)
            rememberedHostTokens.removeValue(forKey: k)
        }
        if let data = try? JSONEncoder().encode(rememberedHostTokens) {
            try? data.write(to: Self.rememberedTokensFileURL, options: .atomic)
        }
    }

    func clearAllRememberedHostTokens() {
        ephemeralHostTokens.removeAll()
        rememberedHostTokens.removeAll()
        if let data = try? JSONEncoder().encode(rememberedHostTokens) {
            try? data.write(to: Self.rememberedTokensFileURL, options: .atomic)
        }
    }

    private func takeEphemeralHostAuthForRevoke(for host: HostRecord) -> (host: String, port: Int, token: String, clientToken: String)? {
        guard isEphemeralAuth(for: host) else { return nil }
        let cTok = clientToken(for: host)
        for k in hostAuthKeys(for: host) {
            ephemeralHostTokens.removeValue(forKey: k)
        }
        guard !cTok.isEmpty, let ep = resolvedPeerFileEndpoint(for: host) else { return nil }
        return (ep.host, ep.port, ep.token, cTok)
    }

    func revokeEphemeralHostAuth(for host: HostRecord) {
        guard let pending = takeEphemeralHostAuthForRevoke(for: host) else { return }
        Task.detached(priority: .utility) {
            _ = await PeerFileClient.shared.revokeSelf(
                host: pending.host,
                port: pending.port,
                token: pending.token,
                clientToken: pending.clientToken
            )
        }
    }

    func revokeEphemeralHostAuthAsync(for host: HostRecord) async {
        guard let pending = takeEphemeralHostAuthForRevoke(for: host) else { return }
        _ = await PeerFileClient.shared.revokeSelf(
            host: pending.host,
            port: pending.port,
            token: pending.token,
            clientToken: pending.clientToken
        )
    }

    func verifyHostAccessPassword(_ password: String, for request: HostAccessPromptRequest, remember: Bool = true) async -> String? {
        let identity = try? SunshineClient.shared.getClientIdentitySummary()
        let clientId = account.deviceId.isEmpty ? UIDevice.current.name : account.deviceId
        let deviceName = account.deviceName.isEmpty ? UIDevice.current.name : account.deviceName
        let resp = await PeerFileClient.shared.authorize(
            host: request.peerHost,
            port: request.peerPort,
            token: request.meshToken,
            password: password,
            clientId: clientId,
            deviceName: deviceName,
            uniqueId: identity?.uniqueId ?? "",
            certPem: identity?.certPEM ?? "",
            remember: remember
        )
        guard resp.ok, let token = resp.clientToken, !token.isEmpty else {
            return resp.error ?? L("Invalid access password", "访问密码错误")
        }
        if remember {
            rememberHostAuth(
                for: request.host,
                peerHost: request.peerHost,
                peerPort: request.peerPort,
                meshToken: request.meshToken,
                clientToken: token
            )
        } else {
            saveEphemeralToken(token, for: request.host)
        }
        pendingHostAccessRequest = nil
        if resp.sunshinePaired {
            try? await Task.sleep(nanoseconds: 350_000_000)
        }
        switch request.action {
        case .stream(let host, let appTitle, let enablePrivacyScreen, let enableVirtualDisplay, let vdMode, let vdPlacement):
            await prepareAndStartStream(
                for: host,
                appTitle: appTitle,
                enablePrivacyScreen: enablePrivacyScreen,
                enableVirtualDisplay: enableVirtualDisplay,
                virtualDisplayMode: vdMode,
                virtualDisplayPlacement: vdPlacement
            )
        case .fileBrowser(_, let onAuthorized):
            onAuthorized()
        }
        return nil
    }

    /// Unified Zero-Trust Pairing: verifies the remote host's local Pairing Code (Access Password)
    /// over PeerFS (:48025), injects this device's Moonlight X.509 certificate automatically,
    /// reloads remote Sunshine, and optionally remembers this device for seamless future connections.
    func pairWithAccessPassword(
        _ password: String,
        for host: HostRecord,
        remember: Bool = true
    ) async throws -> String {
        let trimmed = password.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw NSError(domain: "NodeDeck", code: 400, userInfo: [NSLocalizedDescriptionKey: L("Please enter the host pairing code.", "请输入对方主机的配对码（本机访问密码）。")])
        }
        guard let ep = resolvedPeerFileEndpoint(for: host) else {
            throw NSError(domain: "NodeDeck", code: 503, userInfo: [NSLocalizedDescriptionKey: L("Peer channel (:48025) unavailable. Sign in to the same mesh account or use PIN fallback below.", "未检测到组网配对通道（:48025），请确认已登录同一账号且对方主机在线，或展开下方 PIN 码配对。")])
        }

        let identity = try? SunshineClient.shared.getClientIdentitySummary()
        let clientId = account.deviceId.isEmpty ? UIDevice.current.name : account.deviceId
        let deviceName = account.deviceName.isEmpty ? UIDevice.current.name : account.deviceName
        let resp = await PeerFileClient.shared.authorize(
            host: ep.host,
            port: ep.port,
            token: ep.token,
            password: trimmed,
            clientId: clientId,
            deviceName: deviceName,
            uniqueId: identity?.uniqueId ?? "",
            certPem: identity?.certPEM ?? "",
            remember: remember
        )
        guard resp.ok, let token = resp.clientToken, !token.isEmpty else {
            let errText = resp.error ?? L("Invalid pairing code or host peer service (:48025) unreachable.", "配对码错误，或对方主机未开启配对服务（:48025）。")
            throw NSError(domain: "NodeDeck", code: 401, userInfo: [NSLocalizedDescriptionKey: errText])
        }

        if remember {
            rememberHostAuth(for: host, peerHost: ep.host, peerPort: ep.port, meshToken: ep.token, clientToken: token)
        } else {
            saveEphemeralToken(token, for: host)
        }
        updateHost(id: host.id) { record in
            record.isPaired = true
        }
        if resp.sunshinePaired {
            try? await Task.sleep(nanoseconds: 550_000_000)
        }
        await probeHost(host)
        return L("Paired with \(host.alias) successfully.", "配对成功！\(host.alias) 已完成证书授权并就绪。")
    }

    /// Same-Account Zero-Password Auto-Pair:
    /// When `/peer/v1/ping` reports `auth_required == false` (same-account auto-trust),
    /// silently calls `POST /peer/v1/authorize` with empty password `""` (sending client cert +
    /// uniqueId + `X-NodeDeck-Mesh-Auth`) to inject mTLS credentials without popping up any dialog.
    /// If the host explicitly sets `auth_required == true`, returns `false` so the password sheet runs.
    @discardableResult
    func trySameAccountAutoPair(
        for host: HostRecord,
        peerHost: String? = nil,
        peerPort: Int? = nil,
        meshToken: String? = nil,
        knownPing: PeerPingResult? = nil
    ) async -> Bool {
        let resolvedHost: String
        let resolvedPort: Int
        let resolvedToken: String
        if let ph = peerHost, !ph.isEmpty, let pp = peerPort, pp > 0, let mt = meshToken, !mt.isEmpty {
            resolvedHost = ph
            resolvedPort = pp
            resolvedToken = mt
        } else if let ep = resolvedPeerFileEndpoint(for: host) {
            resolvedHost = ep.host
            resolvedPort = ep.port
            resolvedToken = ep.token
        } else {
            return false
        }

        let ping: PeerPingResult
        if let knownPing {
            ping = knownPing
        } else if let fetched = await PeerFileClient.shared.ping(
            host: resolvedHost,
            port: resolvedPort,
            token: resolvedToken,
            clientToken: clientToken(for: host),
            timeout: 2.0
        ) {
            ping = fetched
        } else {
            return false
        }

        // Respect explicit secondary password opt-in on host
        guard !ping.authRequired else { return false }

        let identity = try? SunshineClient.shared.getClientIdentitySummary()
        let clientId = localDeviceId()
        let deviceName = localDeviceName()
        let resp = await PeerFileClient.shared.authorize(
            host: resolvedHost,
            port: resolvedPort,
            token: resolvedToken,
            password: "",
            clientId: clientId,
            deviceName: deviceName,
            uniqueId: identity?.uniqueId ?? "",
            certPem: identity?.certPEM ?? "",
            remember: true
        )
        guard resp.ok else { return false }

        if let token = resp.clientToken, !token.isEmpty {
            rememberHostAuth(
                for: host,
                peerHost: resolvedHost,
                peerPort: resolvedPort,
                meshToken: resolvedToken,
                clientToken: token
            )
        }
        updateHost(id: host.id) { record in
            record.isPaired = true
        }
        if resp.sunshinePaired {
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
        return true
    }

    /// 1-click connect helper for unpaired same-account hosts:
    /// attempts silent zero-password mTLS auto-pair and launches the stream immediately if authorized;
    /// returns `false` if manual password / PIN pairing sheet is needed.
    func connectOrAutoPairAndStartStream(for host: HostRecord) async -> Bool {
        guard !isPreparingStream else { return true }
        isPreparingStream = true
        streamPrepStatus = L("Auto-pairing with \(host.alias)…", "正在免密自动配对 \(host.alias)…")
        let ok = await trySameAccountAutoPair(for: host)
        isPreparingStream = false
        streamPrepStatus = nil
        guard ok else { return false }
        await probeHost(host, allowPortRediscovery: false)
        let latestHost = hosts.first(where: { $0.id == host.id }) ?? host
        await prepareAndStartStream(for: latestHost)
        return true
    }

    /// Immediately clears local Sunshine busy (`currentGame != 0`) state after disconnect/cancel
    /// so the UI drops "远控中 / In Use" badges right away without waiting for the next poll.
    func clearLocalSunshineBusy(for hostId: String) {
        if var snap = probes[hostId], let info = snap.serverInfo, info.currentGame != 0 {
            snap.serverInfo = info.clearingBusy()
            probes[hostId] = snap
        }
        if pendingStreamBusyPrompt?.host.id == hostId {
            pendingStreamBusyPrompt = nil
        }
    }

    func endActiveStream(for hostId: String) {
        if activeStream?.host.id == hostId {
            activeStream = nil
        }
        clearLocalSunshineBusy(for: hostId)
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard let self, self.activeStream == nil,
                  let latest = self.hosts.first(where: { $0.id == hostId })
            else { return }
            await self.probeHost(latest, allowPortRediscovery: false)
        }
    }

    init() {
        if let rawMode = UserDefaults.standard.string(forKey: "nodedeck.ios.inputMode"),
           let mode = StreamInputMode(rawValue: rawMode) {
            self.defaultInputMode = mode
        }
        if UserDefaults.standard.object(forKey: "nodedeck.ios.refreshInterval") != nil {
            let saved = UserDefaults.standard.integer(forKey: "nodedeck.ios.refreshInterval")
            // Migrate legacy manual (0) or slow (30/60) defaults to responsive 12s silent monitoring
            self.refreshIntervalSeconds = (saved >= 8 && saved <= 20) ? saved : 12
        }
        if UserDefaults.standard.object(forKey: "nodedeck.ios.swapCmdToCtrl") != nil {
            self.swapCmdToCtrl = UserDefaults.standard.bool(forKey: "nodedeck.ios.swapCmdToCtrl")
        }
        loadPersistedState()
        if !account.isLoggedIn {
            let before = hosts.count
            hosts.removeAll(where: { $0.source == .synced })
            if hosts.count != before {
                saveHosts()
            }
        }
        if selectedHostId == nil {
            selectedHostId = sortedHosts.first?.id
        }

        mesh.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.objectWillChange.send()
            }
            .store(in: &cancellables)

        // Automatically re-probe hosts when EasyTier peer routes come online OR go offline
        mesh.$peers
            .receive(on: RunLoop.main)
            .sink { [weak self] peers in
                guard let self else { return }
                let peerIPs = Set(peers.map(\.virtualIP).filter { !$0.isEmpty })
                let peerNames = Set(peers.map { $0.hostname.lowercased() }.filter { !$0.isEmpty })
                for host in self.hosts {
                    let matched = (!host.virtualIP.isEmpty && peerIPs.contains(host.virtualIP))
                        || peerNames.contains(host.alias.lowercased())
                    let current = self.probes[host.id]
                    if matched {
                        let needsRefresh = current == nil
                            || (current?.state != .probing && current?.sunshineReachable == false)
                        if needsRefresh && self.meshTriggeredHostIds.insert(host.id).inserted {
                            Task { await self.probeHost(host) }
                        }
                    } else {
                        self.meshTriggeredHostIds.remove(host.id)
                        // Peer vanished from EasyTier mesh -> if it was marked online via Mesh, re-probe promptly
                        if case .online = current?.state, current?.isMeshTunnel == true {
                            Task { await self.probeHost(host, allowPortRediscovery: false) }
                        }
                    }
                }
            }
            .store(in: &cancellables)

        startBackgroundLoop()
        restartMetricsAutoRefresh()
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            await self?.checkForUpdates(userInitiated: false)
        }
    }

    func checkForUpdates(userInitiated: Bool) {
        Task {
            await performUpdateCheck(userInitiated: userInitiated)
        }
    }

    private func performUpdateCheck(userInitiated: Bool) async {
        guard !updateState.isBusy else { return }
        if userInitiated || updateState == .idle {
            updateState = .checking
        }
        do {
            let current = AppUpdaterCore.currentAppVersion()
            if let info = try await AppUpdaterCore.checkLatestRelease(currentVersion: current) {
                updateState = .available(info)
            } else {
                updateState = .upToDate(currentVersion: current)
            }
        } catch {
            if userInitiated {
                updateState = .error(error.localizedDescription)
            } else if case .checking = updateState {
                updateState = .idle
            }
        }
    }

    func downloadUpdate() {
        guard let info = updateState.availableInfo, !updateState.isBusy else { return }
        updateDownloadTask?.cancel()
        updateState = .downloading(info, bytesReceived: 0, totalBytes: info.assetSizeBytes)
        updateDownloadTask = Task { [weak self] in
            guard let self else { return }
            do {
                let ipaURL = try await AppUpdaterCore.downloadAndVerifyIPA(
                    info: info,
                    onProgress: { [weak self] received, total in
                        Task { @MainActor in
                            guard let self else { return }
                            if case .downloading = self.updateState {
                                self.updateState = .downloading(info, bytesReceived: received, totalBytes: total)
                            }
                        }
                    },
                    onVerifying: { [weak self] in
                        Task { @MainActor in
                            self?.updateState = .verifying(info)
                        }
                    }
                )
                guard !Task.isCancelled else { return }
                self.updateState = .readyToInstall(info, ipaURL: ipaURL)
            } catch is CancellationError {
                self.updateState = .available(info)
            } catch {
                self.updateState = .error(error.localizedDescription)
            }
        }
    }

    func cancelUpdateDownload() {
        updateDownloadTask?.cancel()
        updateDownloadTask = nil
        if let info = updateState.availableInfo {
            updateState = .available(info)
        }
    }

    deinit {
        heartbeatTask?.cancel()
        autoRefreshTask?.cancel()
        feedbackDismissTask?.cancel()
        for t in pendingConfirmTasks.values { t.cancel() }
    }

    var onlineCount: Int {
        hosts.filter { isHostOnline($0) }.count
    }

    var gpuHostCount: Int {
        hosts.filter { !(probes[$0.id]?.metrics?.gpus.isEmpty ?? true) }.count
    }

    func showFeedback(_ message: String, isError: Bool = false) {
        feedbackMessage = message
        feedbackIsError = isError
        feedbackDismissTask?.cancel()
        feedbackDismissTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 4_500_000_000)
            guard !Task.isCancelled else { return }
            self?.feedbackMessage = nil
        }
    }

    func dismissFeedback() {
        feedbackDismissTask?.cancel()
        feedbackMessage = nil
    }

    var sortedHosts: [HostRecord] {
        hosts.sorted { a, b in
            let aOnline = isHostOnline(a)
            let bOnline = isHostOnline(b)
            if aOnline != bOnline { return aOnline && !bOnline }
            if a.isPinned != b.isPinned { return a.isPinned }
            return a.alias.localizedCaseInsensitiveCompare(b.alias) == .orderedAscending
        }
    }

    func meshPeerAuthToken() -> String {
        guard let m = account.mesh else { return "" }
        return PeerFileClient.deriveMeshToken(networkName: m.networkName, networkSecret: m.networkSecret)
    }

    func resolvedPeerFileEndpoint(for host: HostRecord) -> (host: String, port: Int, token: String)? {
        let token = meshPeerAuthToken()
        guard !token.isEmpty else { return nil }
        if let p = probes[host.id],
           p.fileAgentReachable,
           let addr = p.fileAgentAddress, !addr.isEmpty,
           let port = p.fileAgentPort, port > 0 {
            return (addr, port, token)
        }
        if let ep = mesh.probeEndpoints[host.id] {
            return ("127.0.0.1", ep.localFileAgentPort, token)
        }
        if let lan = host.lanIPs.first, !lan.isEmpty {
            return (lan, PeerFileClient.defaultPort, token)
        }
        return nil
    }

    var selectedHost: HostRecord? {
        guard let id = selectedHostId else { return nil }
        return hosts.first(where: { $0.id == id })
    }

    func isHostOnline(_ host: HostRecord) -> Bool {
        if case .online = probes[host.id]?.state {
            return true
        }
        if mesh.peer(forVirtualIP: host.virtualIP, alias: host.alias) != nil {
            return true
        }
        return false
    }

    func localSshPublicKey() -> String {
        (try? SSHClient.shared.ensureKeyPair(deviceName: localDeviceName()).publicKey) ?? ""
    }

    // MARK: - Persistence

    private func loadPersistedState() {
        if let data = try? Data(contentsOf: Self.hostsFileURL),
           let decoded = try? JSONDecoder().decode([HostRecord].self, from: data) {
            self.hosts = decoded
        }
        if let data = try? Data(contentsOf: Self.profilesFileURL),
           let decoded = try? JSONDecoder().decode([LinuxHostProfile].self, from: data) {
            self.hostProfiles = decoded
        }
        if let data = try? Data(contentsOf: Self.forwardsFileURL),
           let decoded = try? JSONDecoder().decode([SSHPortForwardConfig].self, from: data) {
            self.portForwards = decoded
        }
        if let data = try? Data(contentsOf: Self.accountFileURL),
           let decoded = try? JSONDecoder().decode(AccountSession.self, from: data) {
            self.account = decoded
        }
    }

    func saveHostProfiles() {
        try? FileManager.default.createDirectory(at: SunshineClient.appSupportDirectoryURL, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(hostProfiles) {
            try? data.write(to: Self.profilesFileURL, options: .atomic)
        }
    }

    func savePortForwards() {
        try? FileManager.default.createDirectory(at: SunshineClient.appSupportDirectoryURL, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(portForwards) {
            try? data.write(to: Self.forwardsFileURL, options: .atomic)
        }
    }

    func saveHosts() {
        do {
            try FileManager.default.createDirectory(at: SunshineClient.appSupportDirectoryURL, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(hosts)
            try data.write(to: Self.hostsFileURL, options: .atomic)
        } catch {
            // Non-fatal
        }
    }

    private func saveAccount() {
        do {
            try FileManager.default.createDirectory(at: SunshineClient.appSupportDirectoryURL, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(account)
            try data.write(to: Self.accountFileURL, options: .atomic)
        } catch {
            // Non-fatal
        }
    }

    private static let keychainDeviceIdService = "com.nodedeck.app.identity"
    private static let keychainDeviceIdAccount = "ios_device_id"

    private static func readKeychainDeviceId() -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainDeviceIdService,
            kSecAttrAccount as String: keychainDeviceIdAccount,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess,
              let data = item as? Data,
              let raw = String(data: data, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty
        else {
            return nil
        }
        return raw
    }

    private static func saveKeychainDeviceId(_ value: String) {
        guard let data = value.data(using: .utf8) else { return }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainDeviceIdService,
            kSecAttrAccount as String: keychainDeviceIdAccount,
        ]
        let attrs: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        let updated = SecItemUpdate(query as CFDictionary, attrs as CFDictionary)
        if updated == errSecItemNotFound {
            var addQuery = query
            addQuery[kSecValueData as String] = data
            addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            SecItemAdd(addQuery as CFDictionary, nil)
        }
    }

    func localDeviceId() -> String {
        if !account.deviceId.isEmpty {
            Self.saveKeychainDeviceId(account.deviceId)
            return account.deviceId
        }
        if let kc = Self.readKeychainDeviceId() {
            try? FileManager.default.createDirectory(at: SunshineClient.appSupportDirectoryURL, withIntermediateDirectories: true)
            try? kc.write(to: Self.deviceIdFileURL, atomically: true, encoding: .utf8)
            return kc
        }
        if let saved = try? String(contentsOf: Self.deviceIdFileURL, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines), !saved.isEmpty {
            Self.saveKeychainDeviceId(saved)
            return saved
        }
        let generated = "ios-\(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(16).lowercased())"
        Self.saveKeychainDeviceId(generated)
        try? FileManager.default.createDirectory(at: SunshineClient.appSupportDirectoryURL, withIntermediateDirectories: true)
        try? generated.write(to: Self.deviceIdFileURL, atomically: true, encoding: .utf8)
        return generated
    }

    func localDeviceName() -> String {
        let name = UIDevice.current.name.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? "iPad" : name
    }

    // MARK: - Host CRUD

    func upsertHost(_ host: HostRecord) {
        if let idx = hosts.firstIndex(where: { $0.id == host.id }) {
            hosts[idx] = host
        } else {
            hosts.append(host)
            selectedHostId = host.id
        }
        saveHosts()
        Task {
            if account.isLoggedIn {
                await mesh.startOrSync(account: account, hosts: hosts, preferredStreamHost: selectedHost)
            }
            await probeHost(host)
        }
    }

    func updateHost(id: String, mutate: (inout HostRecord) -> Void) {
        guard let idx = hosts.firstIndex(where: { $0.id == id }) else { return }
        mutate(&hosts[idx])
        saveHosts()
    }

    func deleteHost(id: String) {
        guard let target = hosts.first(where: { $0.id == id }) else { return }
        let isCloudSynced = (target.source == .synced || !(target.deviceId ?? "").isEmpty)

        if isCloudSynced {
            guard account.isLoggedIn else {
                showFeedback(
                    L("Sign in to your account before deleting cloud-synced devices.", "请先登录账号后再删除云端同步设备。"),
                    isError: true
                )
                return
            }

            let devId = target.deviceId ?? ""
            let devIp = target.virtualIP
            let normIp = devIp.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let devName = target.alias
            let srv = account.serverUrl
            let tok = account.token

            if (!devId.isEmpty && revokingDeviceIds.contains(devId)) || (!normIp.isEmpty && revokingVirtualIPs.contains(normIp)) {
                return
            }
            if !devId.isEmpty { revokingDeviceIds.insert(devId) }
            if !normIp.isEmpty { revokingVirtualIPs.insert(normIp) }

            Task { [weak self] in
                guard let self else { return }
                do {
                    try await self.controlPlane.revokeDevice(
                        serverUrl: srv,
                        token: tok,
                        deviceId: devId,
                        virtualIp: devIp,
                        deviceName: devName
                    )
                    self.hosts.removeAll(where: { $0.id == id })
                    self.probes.removeValue(forKey: id)
                    self.accountDevices.removeAll { dev in
                        (!devId.isEmpty && dev.deviceId == devId) ||
                        (!devIp.isEmpty && dev.virtualIp.caseInsensitiveCompare(devIp) == .orderedSame) ||
                        (!devName.isEmpty && dev.deviceName.caseInsensitiveCompare(devName) == .orderedSame)
                    }
                    if self.selectedHostId == id {
                        self.selectedHostId = self.sortedHosts.first?.id
                    }
                    self.saveHosts()
                    self.showFeedback(L("Deleted \"\(devName)\" & synced to Cloud", "已删除「\(devName)」并同步从云端移除"))
                    // Keep tombstones briefly so any in-flight heartbeat cannot resurrect the deleted device
                    Task { [weak self] in
                        try? await Task.sleep(nanoseconds: 15_000_000_000)
                        guard let self else { return }
                        if !devId.isEmpty { self.revokingDeviceIds.remove(devId) }
                        if !normIp.isEmpty { self.revokingVirtualIPs.remove(normIp) }
                    }
                } catch {
                    if !devId.isEmpty { self.revokingDeviceIds.remove(devId) }
                    if !normIp.isEmpty { self.revokingVirtualIPs.remove(normIp) }
                    self.showFeedback(
                        L("Failed to delete \"\(devName)\" on Cloud: \(error.localizedDescription)", "云端删除「\(devName)」失败：\(error.localizedDescription)"),
                        isError: true
                    )
                }
            }
            return
        }

        hosts.removeAll(where: { $0.id == id })
        probes.removeValue(forKey: id)
        if selectedHostId == id {
            selectedHostId = sortedHosts.first?.id
        }
        saveHosts()
    }

    func togglePin(id: String) {
        updateHost(id: id) { $0.isPinned.toggle() }
    }

    // MARK: - Dual Probing (SSH TCP + Metrics AND Sunshine HTTP/HTTPS across LAN + Built-in Mesh)

    func probeAllHosts() async {
        let snapshot = hosts
        await withTaskGroup(of: Void.self) { group in
            for host in snapshot {
                group.addTask {
                    await self.probeHost(host)
                }
            }
        }
    }

    func probeHost(_ host: HostRecord, allowPortRediscovery: Bool = true) async {
        guard inFlightProbeIds.insert(host.id).inserted else { return }
        defer { inFlightProbeIds.remove(host.id) }

        struct ProbeRoute: Sendable {
            let address: String
            let httpPort: Int
            let httpsPortOverride: Int?
            let sshPort: Int
            let fileAgentPort: Int
            let isMeshTunnel: Bool
            let routeHint: String
        }

        var routes: [ProbeRoute] = []
        let lanSet = Set(host.lanIPs)
        let effectiveSshPort = host.sshPort > 0 ? host.sshPort : 22
        let meshEp = mesh.probeEndpoints[host.id]
        let liveMeshPeerBeforeProbe = mesh.peer(forVirtualIP: host.virtualIP, alias: host.alias)

        for addr in host.candidateAddresses {
            if !host.virtualIP.isEmpty && addr == host.virtualIP {
                // In No-TUN mode, virtualIP is only reachable via our 127.0.0.1 EasyTier forward.
                // Skipping direct 10.99.0.x probing avoids a 5-10s timeout on every probe.
                if meshEp != nil {
                    continue
                }
                routes.append(ProbeRoute(
                    address: addr,
                    httpPort: host.httpPort,
                    httpsPortOverride: host.httpsPort,
                    sshPort: effectiveSshPort,
                    fileAgentPort: PeerFileClient.defaultPort,
                    isMeshTunnel: false,
                    routeHint: "Mesh"
                ))
            } else {
                let tag = (lanSet.contains(addr) || addr.hasPrefix("192.168.") || addr.hasPrefix("10.") || addr.hasPrefix("172."))
                    ? "LAN"
                    : "Direct"
                routes.append(ProbeRoute(
                    address: addr,
                    httpPort: host.httpPort,
                    httpsPortOverride: host.httpsPort,
                    sshPort: effectiveSshPort,
                    fileAgentPort: PeerFileClient.defaultPort,
                    isMeshTunnel: false,
                    routeHint: tag
                ))
            }
        }

        // Only probe the local 127.0.0.1 EasyTier port_forward when EasyTier actually has a live peer route!
        // Otherwise probing 127.0.0.1 wastes 3-4s waiting on an unreachable forward for every offline host.
        if let ep = meshEp, let mp = liveMeshPeerBeforeProbe {
            let peerBadge = mp.shortBadge
            // Append Mesh tunnel AFTER direct LAN routes so LAN direct is always preferred when reachable
            routes.append(ProbeRoute(
                address: "127.0.0.1",
                httpPort: ep.localHttpPort,
                httpsPortOverride: ep.localHttpsPort,
                sshPort: ep.localSshPort,
                fileAgentPort: ep.localFileAgentPort,
                isMeshTunnel: true,
                routeHint: peerBadge
            ))
        }

        guard !routes.isEmpty else {
            let reason: String
            if meshEp != nil && liveMeshPeerBeforeProbe == nil {
                if case .connecting = mesh.state {
                    reason = L("EasyTier Mesh connecting…", "EasyTier 组网连接中…")
                } else if case .error(let err) = mesh.state {
                    reason = L("Mesh error: \(err)", "组网错误：\(err)")
                } else {
                    reason = L("Offline (not connected to Mesh)", "主机离线（组网未在线）")
                }
            } else {
                reason = L("No host address configured", "未配置主机地址")
            }
            probes[host.id] = HostProbeSnapshot(
                state: .offline(reason),
                lastUpdated: Date()
            )
            return
        }

        // Silent monitoring rule: NEVER interrupt known .online or .offline hosts back into .probing.
        // Only brand-new (.idle / nil) hosts show initial probing state.
        let previous = probes[host.id]
        if previous == nil || previous?.state == .idle {
            var initial = previous ?? HostProbeSnapshot()
            initial.state = .probing
            probes[host.id] = initial
        }

        // 1. Probe Sunshine across all candidate routes (fast 1.5s LAN timeout so Mesh fallback never stalls)
        struct SunshineHit: Sendable {
            let route: ProbeRoute
            let info: SunshineServerInfo
            let rttMs: Int
        }
        async let sunshineHitTask: SunshineHit? = withTaskGroup(of: SunshineHit?.self) { group in
            for r in routes {
                group.addTask {
                    let t0 = CFAbsoluteTimeGetCurrent()
                    do {
                        let info = try await SunshineClient.shared.fetchServerInfo(
                            address: r.address,
                            httpPort: r.httpPort,
                            httpsPortOverride: r.httpsPortOverride,
                            timeout: r.isMeshTunnel ? 4.0 : 1.5
                        )
                        let rtt = max(1, Int(((CFAbsoluteTimeGetCurrent() - t0) * 1000.0).rounded()))
                        return SunshineHit(route: r, info: info, rttMs: rtt)
                    } catch {
                        return nil
                    }
                }
            }
            var meshFallback: SunshineHit? = nil
            for await hit in group {
                guard let hit else { continue }
                // Direct LAN hit always wins immediately (zero proxy hop, lowest streaming latency)
                if !hit.route.isMeshTunnel {
                    group.cancelAll()
                    return hit
                }
                if meshFallback == nil {
                    meshFallback = hit
                }
            }
            return meshFallback
        }

        // 2. Probe SSH TCP port across all candidate routes in parallel
        struct SshHit: Sendable {
            let route: ProbeRoute
            let rttMs: Int
        }
        async let sshHitTask: SshHit? = withTaskGroup(of: SshHit?.self) { group in
            for r in routes {
                group.addTask {
                    let ms: Int32 = r.isMeshTunnel ? 3000 : 1200
                    if let rtt = await SSHClient.shared.tcpProbe(host: r.address, port: r.sshPort, timeoutMs: ms) {
                        return SshHit(route: r, rttMs: rtt)
                    }
                    return nil
                }
            }
            var meshFallback: SshHit? = nil
            for await hit in group {
                guard let hit else { continue }
                if !hit.route.isMeshTunnel {
                    group.cancelAll()
                    return hit
                }
                if meshFallback == nil {
                    meshFallback = hit
                }
            }
            return meshFallback
        }

        // 3. Probe Zero-SSH Peer File Agent (TCP 48025 / EasyTier No-TUN local forward) in parallel
        struct FileAgentHit: Sendable {
            let route: ProbeRoute
            let ping: PeerPingResult
        }
        let peerToken = meshPeerAuthToken()
        let existingClientToken = clientToken(for: host)
        async let fileAgentHitTask: FileAgentHit? = {
            guard !peerToken.isEmpty else { return nil }
            return await withTaskGroup(of: FileAgentHit?.self) { group in
                for r in routes {
                    group.addTask {
                        if let ping = await PeerFileClient.shared.ping(
                            host: r.address,
                            port: r.fileAgentPort,
                            token: peerToken,
                            clientToken: existingClientToken,
                            timeout: r.isMeshTunnel ? 3.2 : 1.3
                        ) {
                            return FileAgentHit(route: r, ping: ping)
                        }
                        return nil
                    }
                }
                var meshFallback: FileAgentHit? = nil
                for await hit in group {
                    guard let hit else { continue }
                    if !hit.route.isMeshTunnel {
                        group.cancelAll()
                        return hit
                    }
                    if meshFallback == nil {
                        meshFallback = hit
                    }
                }
                return meshFallback
            }
        }()

        var sunshineHit = await sunshineHitTask
        let sshHit = await sshHitTask
        let fileAgentHit = await fileAgentHitTask
        let meshPeer = mesh.peer(forVirtualIP: host.virtualIP, alias: host.alias)

        let anyOnline = (sunshineHit != nil) || (sshHit != nil) || (fileAgentHit != nil) || (meshPeer != nil)
        guard anyOnline else {
            let offlineReason: String
            if case .connecting = mesh.state {
                offlineReason = L("EasyTier Mesh connecting…", "EasyTier 组网连接中…")
            } else if case .error(let err) = mesh.state {
                offlineReason = L("Mesh error: \(err)", "组网错误：\(err)")
            } else {
                offlineReason = L("Unreachable on LAN / Mesh", "局域网与组网均不可达")
            }

            // 2-Miss Anti-Flap Hysteresis: never flip a previously-online host offline on a single missed probe.
            // Keep existing online state intact and schedule a silent 2s confirmation re-probe.
            if case .online = previous?.state {
                let misses = (consecutiveOfflineMisses[host.id] ?? 0) + 1
                consecutiveOfflineMisses[host.id] = misses
                if misses < 2 {
                    pendingConfirmTasks[host.id]?.cancel()
                    pendingConfirmTasks[host.id] = Task { [weak self] in
                        try? await Task.sleep(nanoseconds: 2_000_000_000)
                        guard !Task.isCancelled, let self else { return }
                        if let latest = self.hosts.first(where: { $0.id == host.id }) {
                            await self.probeHost(latest, allowPortRediscovery: false)
                        }
                    }
                    return
                }
            }

            consecutiveOfflineMisses[host.id] = 0
            consecutiveSshMisses[host.id] = 0
            consecutiveFileAgentMisses[host.id] = 0
            consecutiveSunshineMisses[host.id] = 0
            pendingConfirmTasks[host.id]?.cancel()
            pendingConfirmTasks.removeValue(forKey: host.id)

            probes[host.id] = HostProbeSnapshot(
                state: .offline(offlineReason),
                activeAddress: nil,
                sshActiveAddress: nil,
                sshActivePort: nil,
                sshReachable: false,
                sunshineReachable: false,
                fileAgentReachable: false,
                fileAgentAddress: nil,
                fileAgentPort: nil,
                peerHomeDirectory: nil,
                isMeshTunnel: false,
                probeHttpPort: mesh.probeEndpoints[host.id]?.localHttpPort,
                probeHttpsPort: mesh.probeEndpoints[host.id]?.localHttpsPort,
                routeTag: "",
                serverInfo: nil,
                metrics: nil,
                probeRttMs: nil,
                lastUpdated: Date()
            )
            return
        }

        // Confirmed online: reset offline hysteresis
        consecutiveOfflineMisses[host.id] = 0
        pendingConfirmTasks[host.id]?.cancel()
        pendingConfirmTasks.removeValue(forKey: host.id)

        // Capability-level 1-miss anti-flap shielding (prevents transient SSH/Sunshine/FileAgent icon flicker)
        let resolvedSunshineReachable: Bool
        if sunshineHit != nil {
            consecutiveSunshineMisses[host.id] = 0
            resolvedSunshineReachable = true
        } else if previous?.sunshineReachable == true {
            let m = (consecutiveSunshineMisses[host.id] ?? 0) + 1
            consecutiveSunshineMisses[host.id] = m
            resolvedSunshineReachable = m < 2
        } else {
            resolvedSunshineReachable = false
        }

        let resolvedSshReachable: Bool
        if sshHit != nil {
            consecutiveSshMisses[host.id] = 0
            resolvedSshReachable = true
        } else if previous?.sshReachable == true {
            let m = (consecutiveSshMisses[host.id] ?? 0) + 1
            consecutiveSshMisses[host.id] = m
            resolvedSshReachable = m < 2
        } else {
            resolvedSshReachable = false
        }

        let resolvedFileAgentReachable: Bool
        if fileAgentHit != nil {
            consecutiveFileAgentMisses[host.id] = 0
            resolvedFileAgentReachable = true
        } else if previous?.fileAgentReachable == true {
            let m = (consecutiveFileAgentMisses[host.id] ?? 0) + 1
            consecutiveFileAgentMisses[host.id] = m
            resolvedFileAgentReachable = m < 2
        } else {
            resolvedFileAgentReachable = false
        }

        let primaryRoute = sunshineHit?.route ?? fileAgentHit?.route ?? sshHit?.route
        let isMesh = primaryRoute?.isMeshTunnel ?? (meshPeer != nil)
        let routeTag: String = {
            if isMesh, let mp = meshPeer { return mp.shortBadge }
            if let r = primaryRoute { return r.routeHint }
            return meshPeer?.shortBadge ?? previous?.routeTag ?? "Mesh"
        }()

        // Prefer authentic EasyTier peer latency when connected over Mesh tunnel (avoids HTTP/TCP proxy overhead)
        let rttMs: Int? = {
            if isMesh, let mp = meshPeer, mp.latencyMs > 0 {
                return max(1, Int(mp.latencyMs.rounded()))
            }
            return sunshineHit?.rttMs
                ?? fileAgentHit?.ping.rttMs
                ?? sshHit?.rttMs
                ?? meshPeer.flatMap { $0.latencyMs > 0 ? max(1, Int($0.latencyMs.rounded())) : nil }
                ?? previous?.probeRttMs
        }()

        // Same-Account Zero-Password Auto-Pair:
        // If PeerFS reports auth_required == false and Sunshine mTLS isn't paired yet (or no token saved),
        // silently call POST /peer/v1/authorize with empty password "" to auto-pair without prompting.
        if let fa = fileAgentHit, !fa.ping.authRequired {
            let needsSunshinePair = (sunshineHit?.info.pairVerified == true && sunshineHit?.info.pairStatus == false) || !host.isPaired
            let needsToken = !fa.ping.authorized && clientToken(for: host).isEmpty
            let lastAttempt = lastAutoPairAttempt[host.id] ?? .distantPast
            if (needsSunshinePair || needsToken) && Date().timeIntervalSince(lastAttempt) >= 30 {
                lastAutoPairAttempt[host.id] = Date()
                let paired = await trySameAccountAutoPair(
                    for: host,
                    peerHost: fa.route.address,
                    peerPort: fa.route.fileAgentPort,
                    meshToken: peerToken,
                    knownPing: fa.ping
                )
                if paired, let prevSun = sunshineHit {
                    if let refreshedInfo = try? await SunshineClient.shared.fetchServerInfo(
                        address: prevSun.route.address,
                        httpPort: prevSun.route.httpPort,
                        httpsPortOverride: prevSun.route.httpsPortOverride,
                        timeout: prevSun.route.isMeshTunnel ? 4.0 : 2.0
                    ) {
                        sunshineHit = SunshineHit(route: prevSun.route, info: refreshedInfo, rttMs: prevSun.rttMs)
                    }
                }
            }
        }

        // Collect live performance metrics (SSH if configured & reachable, otherwise Zero-SSH PeerFS `/peer/v1/metrics`)
        var metrics: HostMetricsSnapshot? = probes[host.id]?.metrics
        var gotFreshMetrics = false
        if let ssh = sshHit, !host.sshUser.isEmpty {
            if let fresh = await SSHClient.shared.collectMetrics(
                host: ssh.route.address,
                port: ssh.route.sshPort,
                username: host.sshUser,
                password: host.sshPassword ?? "",
                privateKeyName: host.privateKeyName,
                keyPassphrase: host.privateKeyPassphrase ?? ""
            ) {
                metrics = fresh
                gotFreshMetrics = true
            }
        }
        if !gotFreshMetrics,
           !peerToken.isEmpty,
           let peerHost = fileAgentHit?.route.address ?? (resolvedFileAgentReachable ? previous?.fileAgentAddress : nil),
           let peerPort = fileAgentHit?.route.fileAgentPort ?? (resolvedFileAgentReachable ? previous?.fileAgentPort : nil),
           !peerHost.isEmpty, peerPort > 0 {
            if var peerMetrics = await PeerFileClient.shared.getHostMetrics(
                host: peerHost,
                port: peerPort,
                token: peerToken,
                clientToken: clientToken(for: host),
                timeout: (fileAgentHit?.route.isMeshTunnel ?? isMesh) ? 4.5 : 2.5
            ) {
                if peerMetrics.homeDir.isEmpty, let hd = fileAgentHit?.ping.homeDir {
                    peerMetrics.homeDir = hd
                }
                if peerMetrics.hostname.isEmpty, let hn = fileAgentHit?.ping.hostname, !hn.isEmpty {
                    peerMetrics.hostname = hn
                }
                if resolvedSunshineReachable {
                    peerMetrics.sunshineRunning = true
                }
                metrics = peerMetrics
            }
        }

        // If Sunshine probe missed because remote Sunshine runs on a custom port, update port & re-probe automatically
        if sunshineHit == nil,
           allowPortRediscovery,
           metrics?.sunshineRunning == true,
           let detectedPort = metrics?.sunshineDetectedPort,
           detectedPort > 0,
           detectedPort != host.httpPort {
            updateHost(id: host.id) { record in
                record.httpPort = detectedPort
                record.httpsPort = max(1, detectedPort - 5)
                record.hasCustomPort = true
            }
            if account.isLoggedIn {
                await mesh.startOrSync(account: account, hosts: hosts, preferredStreamHost: selectedHost)
            }
            inFlightProbeIds.remove(host.id)
            if let updated = hosts.first(where: { $0.id == host.id }) {
                await probeHost(updated, allowPortRediscovery: false)
                return
            }
        }

        probes[host.id] = HostProbeSnapshot(
            state: .online,
            activeAddress: sunshineHit?.route.address ?? fileAgentHit?.route.address ?? sshHit?.route.address ?? previous?.activeAddress ?? (isMesh ? "127.0.0.1" : host.primaryDisplayAddress),
            sshActiveAddress: sshHit?.route.address ?? (resolvedSshReachable ? previous?.sshActiveAddress : nil) ?? (mesh.probeEndpoints[host.id] != nil ? "127.0.0.1" : host.primaryDisplayAddress),
            sshActivePort: sshHit?.route.sshPort ?? (resolvedSshReachable ? previous?.sshActivePort : nil) ?? mesh.probeEndpoints[host.id]?.localSshPort ?? effectiveSshPort,
            sshReachable: resolvedSshReachable,
            sunshineReachable: resolvedSunshineReachable,
            fileAgentReachable: resolvedFileAgentReachable,
            fileAgentAddress: fileAgentHit?.route.address ?? (resolvedFileAgentReachable ? previous?.fileAgentAddress : nil),
            fileAgentPort: fileAgentHit?.route.fileAgentPort ?? (resolvedFileAgentReachable ? previous?.fileAgentPort : nil),
            peerHomeDirectory: fileAgentHit?.ping.homeDir ?? previous?.peerHomeDirectory,
            isMeshTunnel: isMesh,
            probeHttpPort: sunshineHit?.route.httpPort ?? (resolvedSunshineReachable ? previous?.probeHttpPort : nil) ?? mesh.probeEndpoints[host.id]?.localHttpPort,
            probeHttpsPort: sunshineHit?.route.httpsPortOverride ?? sunshineHit?.info.httpsPort ?? (resolvedSunshineReachable ? previous?.probeHttpsPort : nil) ?? mesh.probeEndpoints[host.id]?.localHttpsPort,
            routeTag: routeTag,
            serverInfo: sunshineHit?.info ?? (resolvedSunshineReachable ? previous?.serverInfo : nil),
            metrics: metrics,
            probeRttMs: rttMs,
            lastUpdated: Date()
        )

        if let sHit = sunshineHit {
            updateHost(id: host.id) { record in
                if sHit.info.pairVerified || sHit.info.pairStatus {
                    record.isPaired = sHit.info.pairStatus
                }
                if !sHit.route.isMeshTunnel {
                    record.httpsPort = sHit.info.httpsPort
                }
                if !sHit.info.hostname.isEmpty {
                    record.serverName = sHit.info.hostname
                }
            }
        }
    }

    // MARK: - Pairing

    func unpairHost(id: String) {
        updateHost(id: id) { $0.isPaired = false }
        showFeedback(L("Host unpaired.", "已取消配对。"))
    }

    func importSSHConfig(_ raw: String) -> Int {
        let parsed = SSHClient.parseSSHConfig(raw)
        var added = 0
        for item in parsed {
            if let idx = hosts.firstIndex(where: { $0.alias.caseInsensitiveCompare(item.alias) == .orderedSame }) {
                hosts[idx].address = item.address
                if !item.sshUser.isEmpty { hosts[idx].sshUser = item.sshUser }
                hosts[idx].sshPort = item.sshPort
                hosts[idx].proxyJump = item.proxyJump
                hosts[idx].alternateAliases = item.alternateAliases
            } else {
                hosts.append(item)
            }
            added += 1
        }
        if added > 0 {
            saveHosts()
            if selectedHostId == nil { selectedHostId = sortedHosts.first?.id }
            Task { await probeAllHosts() }
            showFeedback(L("Imported \(added) SSH host(s).", "已导入 \(added) 台 SSH 主机。"))
        }
        return added
    }

    func resolvedSSHConnection(for host: HostRecord) -> (host: String, port: Int, user: String, password: String, keyName: String?, keyPassphrase: String) {
        let probe = probes[host.id]
        let addr: String
        let port: Int
        if let a = probe?.sshActiveAddress, !a.isEmpty, let p = probe?.sshActivePort, p > 0 {
            addr = a
            port = p
        } else if let ep = mesh.probeEndpoints[host.id] {
            addr = "127.0.0.1"
            port = ep.localSshPort
        } else {
            addr = host.primaryDisplayAddress
            port = host.sshPort > 0 ? host.sshPort : 22
        }
        return (addr, port, host.sshUser, host.sshPassword ?? "", host.privateKeyName, host.privateKeyPassphrase ?? "")
    }

    // MARK: - Linux Multi-User Host Profiles (1:1 macOS Parity)

    func hostProfile(for host: HostRecord) -> LinuxHostProfile {
        if let existing = hostProfiles.first(where: { $0.hostAlias.caseInsensitiveCompare(host.alias) == .orderedSame }) {
            return existing
        }
        return LinuxHostProfile(
            hostAlias: host.alias,
            mode: .physicalDesktop,
            display: ":99",
            basePort: host.httpPort,
            encoder: "auto",
            captureMethod: "auto",
            cudaDeviceIndex: "",
            drmRenderNode: "auto",
            virtualAudioSink: false,
            clipboardSync: true,
            autoReconcileOnStart: false
        )
    }

    func fetchRemoteHostEncoderStatus(for host: HostRecord) async throws -> RemoteHostEncoderStatus {
        let conn = resolvedSSHConnection(for: host)
        guard !conn.user.isEmpty else {
            throw SSHError.authOrTransportFailed(L("Please configure an SSH username for this host first.", "请先为该主机配置 SSH 用户名。"))
        }
        return try await SSHClient.shared.fetchRemoteHostEncoderStatus(
            sshHost: conn.host,
            sshPort: conn.port,
            sshUser: conn.user,
            sshPassword: conn.password,
            privateKeyName: conn.keyName,
            keyPassphrase: conn.keyPassphrase
        )
    }

    func saveAndReconcileHostProfile(_ profile: LinuxHostProfile, for host: HostRecord, force: Bool = true) async -> String? {
        if let idx = hostProfiles.firstIndex(where: { $0.hostAlias.caseInsensitiveCompare(profile.hostAlias) == .orderedSame }) {
            hostProfiles[idx] = profile
        } else {
            hostProfiles.append(profile)
        }
        saveHostProfiles()

        let portChanged = host.httpPort != profile.basePort
        if portChanged {
            updateHost(id: host.id) { record in
                record.httpPort = profile.basePort
                record.httpsPort = max(1, profile.basePort - 5)
                record.hasCustomPort = (profile.basePort != 47989)
            }
            if account.isLoggedIn {
                await mesh.startOrSync(account: account, hosts: hosts, preferredStreamHost: selectedHost)
            }
        }

        let conn = resolvedSSHConnection(for: host)
        guard !conn.user.isEmpty else {
            return L("Please configure an SSH username for this host first.", "请先为该主机配置 SSH 用户名。")
        }

        do {
            let outcome = try await SSHClient.shared.reconcileHostProfile(
                profile: profile,
                sshHost: conn.host,
                sshPort: conn.port,
                sshUser: conn.user,
                sshPassword: conn.password,
                privateKeyName: conn.keyName,
                keyPassphrase: conn.keyPassphrase,
                force: force
            )
            switch outcome {
            case .upToDate:
                showFeedback(L("\(host.alias) host config is already up to date.", "\(host.alias) 远端配置已是最新。"))
            case .updated(let restarted, let activeEncoder, let encoderWarning):
                if let activeEncoder, !activeEncoder.isEmpty {
                    showFeedback(L("\(host.alias) ready · Active encoder: \(activeEncoder)", "\(host.alias) 已生效 · 当前编码器：\(activeEncoder)"))
                } else if encoderWarning != nil {
                    showFeedback(L("\(host.alias) restarted, but encoder initialization failed. Try Software or Auto.", "\(host.alias) 已重启但编码器初始化失败，建议切换为软编或自动。"), isError: true)
                } else {
                    showFeedback(restarted
                        ? L("Synced \(host.alias) encoder & profile and restarted host.", "已同步 \(host.alias) 编码器与主机配置并重启被控端。")
                        : L("Wrote \(host.alias) host.conf configuration.", "已写入 \(host.alias) 的 host.conf 配置。"))
                }
            }
            if let updated = hosts.first(where: { $0.id == host.id }) {
                Task { await probeHost(updated) }
            }
            return nil
        } catch {
            return (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
    }

    // MARK: - SSH Port Forwards (1:1 macOS Parity)

    func portForwards(for host: HostRecord) -> [SSHPortForwardConfig] {
        portForwards.filter { $0.hostId == host.id }
    }

    func upsertPortForward(_ cfg: SSHPortForwardConfig) {
        if let idx = portForwards.firstIndex(where: { $0.id == cfg.id }) {
            portForwards[idx] = cfg
        } else {
            portForwards.append(cfg)
        }
        savePortForwards()
    }

    func deletePortForward(_ cfg: SSHPortForwardConfig) {
        SSHClient.shared.stopPortForward(id: cfg.id)
        activeForwardIds.remove(cfg.id)
        portForwards.removeAll { $0.id == cfg.id }
        savePortForwards()
    }

    func togglePortForward(_ cfg: SSHPortForwardConfig, for host: HostRecord) async {
        if SSHClient.shared.isForwardActive(id: cfg.id) {
            SSHClient.shared.stopPortForward(id: cfg.id)
            activeForwardIds.remove(cfg.id)
            showFeedback(L("Stopped port forward :\(cfg.localPort)", "已停止端口转发 :\(cfg.localPort)"))
            return
        }
        let conn = resolvedSSHConnection(for: host)
        guard !conn.user.isEmpty else {
            showFeedback(L("Configure SSH username first.", "请先配置 SSH 用户名。"), isError: true)
            return
        }
        do {
            try await SSHClient.shared.startPortForward(
                config: cfg,
                sshHost: conn.host,
                sshPort: conn.port,
                username: conn.user,
                password: conn.password,
                privateKeyName: conn.keyName,
                keyPassphrase: conn.keyPassphrase
            )
            activeForwardIds = SSHClient.shared.activeForwardIds()
            showFeedback(L("Forwarding 127.0.0.1:\(cfg.localPort) → \(cfg.remoteHost):\(cfg.remotePort)", "已开启转发 127.0.0.1:\(cfg.localPort) → \(cfg.remoteHost):\(cfg.remotePort)"))
        } catch {
            activeForwardIds = SSHClient.shared.activeForwardIds()
            showFeedback((error as? LocalizedError)?.errorDescription ?? error.localizedDescription, isError: true)
        }
    }

    func stopAllPortForwards() {
        SSHClient.shared.stopAllPortForwards()
        activeForwardIds.removeAll()
    }

    // MARK: - Stream Launch

    func startWirelessSecondaryDisplay(for host: HostRecord, placement: SecondaryDisplayPlacement? = nil, forceTakeover: Bool = false) {
        let chosen = placement ?? secondaryDisplayPlacement
        startStream(
            for: host,
            appTitle: "Desktop",
            enablePrivacyScreen: false,
            enableVirtualDisplay: true,
            virtualDisplayMode: "extend",
            virtualDisplayPlacement: chosen,
            forceTakeover: forceTakeover
        )
    }

    func startStream(
        for host: HostRecord,
        appTitle: String? = nil,
        enablePrivacyScreen: Bool = false,
        enableVirtualDisplay: Bool = false,
        virtualDisplayMode: String = "isolated",
        virtualDisplayPlacement: SecondaryDisplayPlacement = .right,
        forceTakeover: Bool = false
    ) {
        guard !isPreparingStream else { return }
        prepareStreamTask = Task { [weak self] in
            guard let self else { return }
            await self.prepareAndStartStream(
                for: host,
                appTitle: appTitle,
                enablePrivacyScreen: enablePrivacyScreen,
                enableVirtualDisplay: enableVirtualDisplay,
                virtualDisplayMode: virtualDisplayMode,
                virtualDisplayPlacement: virtualDisplayPlacement,
                forceTakeover: forceTakeover
            )
        }
    }

    private func prepareAndStartStream(
        for host: HostRecord,
        appTitle: String? = nil,
        enablePrivacyScreen: Bool = false,
        enableVirtualDisplay: Bool = false,
        virtualDisplayMode: String = "isolated",
        virtualDisplayPlacement: SecondaryDisplayPlacement = .right,
        forceTakeover: Bool = false
    ) async {
        guard !isPreparingStream else { return }
        isPreparingStream = true
        defer {
            isPreparingStream = false
            streamPrepStatus = nil
        }
        let probe = probes[host.id]

        // Prefer Direct LAN whenever reachable to avoid EasyTier userspace UDP proxy overhead
        var chosenAddress: String = ""
        var useMeshTunnel = false
        var routeLabel = "Direct"

        if let active = probe?.activeAddress, !active.isEmpty, probe?.isMeshTunnel == false, probe?.sunshineReachable == true, active != "127.0.0.1" {
            chosenAddress = active
            useMeshTunnel = false
            routeLabel = probe?.routeTag.isEmpty == false ? probe!.routeTag : "LAN"
        } else {
            // Fast 700ms LAN check before falling back to EasyTier Mesh tunnel
            let lanCandidates = host.candidateAddresses.filter { $0 != host.virtualIP && $0 != "127.0.0.1" }
            if !lanCandidates.isEmpty {
                let directLan: String? = await withTaskGroup(of: String?.self) { group in
                    for ip in lanCandidates {
                        group.addTask {
                            if (try? await SunshineClient.shared.fetchServerInfo(address: ip, httpPort: host.httpPort, timeout: 0.7, checkPairStatus: false)) != nil {
                                return ip
                            }
                            return nil
                        }
                    }
                    for await hit in group {
                        if let hit {
                            group.cancelAll()
                            return hit
                        }
                    }
                    return nil
                }
                if let directLan {
                    chosenAddress = directLan
                    useMeshTunnel = false
                    routeLabel = "LAN"
                }
            }
        }

        if chosenAddress.isEmpty {
            if !host.virtualIP.isEmpty && account.isLoggedIn {
                streamPrepStatus = L("Preparing Mesh tunnel to \(host.alias)…", "正在建立组网串流通道…")
                let ok = await mesh.ensureStreamTunnel(account: account, hosts: hosts, targetHost: host)
                streamPrepStatus = nil
                guard ok, !Task.isCancelled else { return }
                chosenAddress = "127.0.0.1"
                useMeshTunnel = true
                routeLabel = mesh.peer(forVirtualIP: host.virtualIP, alias: host.alias)?.shortBadge ?? "Mesh"
            } else {
                let addr = probe?.activeAddress ?? host.primaryDisplayAddress
                guard !addr.isEmpty else { return }
                chosenAddress = addr
                useMeshTunnel = false
                routeLabel = "Direct"
            }
        }

        let isExtendSecondary = enableVirtualDisplay && virtualDisplayMode == "extend"
        let dims = isExtendSecondary ? StreamResolutionPreset.ipadNative.dimensions : host.resolution.dimensions
        let requestedFPS = isExtendSecondary
            ? (UIScreen.main.maximumFramesPerSecond >= 120 ? 120 : 60)
            : host.refreshRate.fps
        let requestedBitrate = host.autoBitrate
            ? StreamQualityMath.recommendedBitrateKbps(width: dims.width, height: dims.height, fps: requestedFPS)
            : host.customBitrateKbps

        let liveMeshPeer = useMeshTunnel ? mesh.peer(forVirtualIP: host.virtualIP, alias: host.alias) : nil
        // Preserve exact native iPad aspect/resolution in Wireless Secondary Display mode on direct LAN
        let latencyFirstActive = isExtendSecondary && !useMeshTunnel ? false : host.latencyFirst
        let qualityProfile = StreamQualityMath.latencyFirstProfile(
            requestedWidth: dims.width,
            requestedHeight: dims.height,
            requestedFPS: requestedFPS,
            requestedBitrateKbps: requestedBitrate,
            isMeshTunnel: useMeshTunnel,
            latencyFirst: latencyFirstActive,
            peer: liveMeshPeer
        )

        let adaptNotice: String? = qualityProfile.wasAdapted
            ? L(
                "Latency-first (\(qualityProfile.reason ?? routeLabel)): \(qualityProfile.shortLabel)",
                "延迟优先（\(qualityProfile.reason ?? routeLabel)）：自动匹配 \(qualityProfile.shortLabel)"
            )
            : nil

        let chosenApp = appTitle ?? host.preferredAppTitle
        let sshConn = resolvedSSHConnection(for: host)
        let profile = hostProfile(for: host)
        let prefDisplay = (profile.mode == .isolatedVirtualDesktop) ? profile.display : nil
        let peerEp = resolvedPeerFileEndpoint(for: host)
        var clientTok = clientToken(for: host)
        let isEphem = isEphemeralAuth(for: host)

        // Zero-Trust Host Access Gate & Same-Account Silent Auto-Pair:
        // - If host explicitly enforces a secondary access password (`auth_required == true`) and
        //   this device isn't authorized yet, pop up the password verification sheet.
        // - If `auth_required == false` (same-account auto-trust), silently auto-authorize & inject
        //   mTLS client cert via POST /peer/v1/authorize with empty password "" in 1 click!
        if let peerEp {
            if let ping = await PeerFileClient.shared.ping(
                host: peerEp.host,
                port: peerEp.port,
                token: peerEp.token,
                clientToken: clientTok,
                timeout: 1.8
            ) {
                if ping.authRequired, !ping.authorized {
                    if !clientTok.isEmpty {
                        clearHostTokens(for: host)
                    }
                    pendingHostAccessRequest = HostAccessPromptRequest(
                        host: host,
                        peerHost: peerEp.host,
                        peerPort: peerEp.port,
                        meshToken: peerEp.token,
                        action: .stream(
                            host: host,
                            appTitle: appTitle,
                            enablePrivacyScreen: enablePrivacyScreen,
                            enableVirtualDisplay: enableVirtualDisplay,
                            virtualDisplayMode: virtualDisplayMode,
                            virtualDisplayPlacement: virtualDisplayPlacement
                        )
                    )
                    return
                } else if !ping.authRequired {
                    let knownPaired = probes[host.id]?.serverInfo?.pairVerified == true && probes[host.id]?.serverInfo?.pairStatus == true
                    if !knownPaired || !ping.authorized {
                        _ = await trySameAccountAutoPair(
                            for: host,
                            peerHost: peerEp.host,
                            peerPort: peerEp.port,
                            meshToken: peerEp.token,
                            knownPing: ping
                        )
                        clientTok = clientToken(for: host)
                    }
                }
            }
        }

        // Single-Controller Guard: check live Sunshine state before interrupting another active controller.
        if !forceTakeover {
            let liveInfo = try? await SunshineClient.shared.fetchServerInfo(
                address: chosenAddress,
                httpPort: host.httpPort,
                timeout: 2.0,
                checkPairStatus: false
            )
            let isBusy = (liveInfo?.currentGame ?? 0) != 0
                || (liveInfo == nil && (probes[host.id]?.serverInfo?.currentGame ?? 0) != 0)
            if let liveInfo {
                var snap = probes[host.id] ?? HostProbeSnapshot()
                snap.serverInfo = liveInfo
                probes[host.id] = snap
            }
            if isBusy {
                pendingStreamBusyPrompt = StreamBusyPrompt(
                    host: host,
                    appTitle: appTitle,
                    enablePrivacyScreen: enablePrivacyScreen,
                    enableVirtualDisplay: enableVirtualDisplay,
                    virtualDisplayMode: virtualDisplayMode,
                    virtualDisplayPlacement: virtualDisplayPlacement
                )
                return
            }
        }

        guard !Task.isCancelled else { return }

        var virtualDisplayActivated = false
        var virtualDisplayCleanedUp = false
        var presentedStream = false
        let cleanupVirtualDisplay: @Sendable () async -> Void = { [peerEp, clientTok] in
            guard let peerEp else { return }
            let pHost = peerEp.host
            let pPort = peerEp.port
            let pTok = peerEp.token
            let cTok = clientTok
            await Task.detached(priority: .userInitiated) {
                _ = try? await PeerFileClient.shared.setVirtualDisplay(
                    host: pHost,
                    port: pPort,
                    token: pTok,
                    clientToken: cTok,
                    enabled: false,
                    timeout: 8.0
                )
            }.value
        }
        defer {
            if virtualDisplayActivated && !presentedStream && !virtualDisplayCleanedUp {
                virtualDisplayCleanedUp = true
                Task.detached(priority: .userInitiated) {
                    await cleanupVirtualDisplay()
                }
            }
        }

        if enableVirtualDisplay, let peerEp {
            do {
                let vd = try await PeerFileClient.shared.setVirtualDisplay(
                    host: peerEp.host,
                    port: peerEp.port,
                    token: peerEp.token,
                    clientToken: clientTok,
                    enabled: true,
                    width: qualityProfile.width,
                    height: qualityProfile.height,
                    fps: qualityProfile.fps,
                    hiDPI: UIScreen.main.scale >= 1.5,
                    mode: virtualDisplayMode,
                    placement: virtualDisplayPlacement.rawValue
                )
                if vd.virtualDisplayActive {
                    virtualDisplayActivated = true
                    if Task.isCancelled {
                        virtualDisplayCleanedUp = true
                        await cleanupVirtualDisplay()
                        return
                    }
                    try await Task.sleep(nanoseconds: 1_100_000_000)
                    if Task.isCancelled {
                        virtualDisplayCleanedUp = true
                        await cleanupVirtualDisplay()
                        return
                    }
                } else {
                    let msg = vd.message.isEmpty ? L("Remote host could not enable virtual display.", "远端未能开启虚拟显示器") : vd.message
                    showFeedback(msg, isError: true)
                    if isExtendSecondary {
                        return
                    }
                }
            } catch is CancellationError {
                if virtualDisplayActivated {
                    virtualDisplayCleanedUp = true
                    await cleanupVirtualDisplay()
                }
                return
            } catch {
                if virtualDisplayActivated {
                    virtualDisplayCleanedUp = true
                    await cleanupVirtualDisplay()
                }
                showFeedback(L("Virtual display error: \(error.localizedDescription)", "虚拟显示器请求失败：\(error.localizedDescription)"), isError: true)
                if isExtendSecondary {
                    return
                }
            }
        }

        guard !Task.isCancelled else {
            if virtualDisplayActivated {
                virtualDisplayCleanedUp = true
                await cleanupVirtualDisplay()
            }
            return
        }

        activeStream = ActiveStreamTarget(
            host: host,
            address: chosenAddress,
            httpPort: host.httpPort,
            appTitle: chosenApp,
            width: qualityProfile.width,
            height: qualityProfile.height,
            fps: qualityProfile.fps,
            bitrateKbps: qualityProfile.bitrateKbps,
            codec: host.codec,
            inputMode: defaultInputMode,
            isMeshTunnel: useMeshTunnel,
            isRelayRoute: liveMeshPeer?.isRelay == true,
            autoAdaptQuality: latencyFirstActive,
            initialAdaptNotice: adaptNotice,
            routeLabel: routeLabel,
            enablePrivacyScreen: enablePrivacyScreen,
            enableVirtualDisplay: virtualDisplayActivated,
            virtualDisplayMode: virtualDisplayActivated ? virtualDisplayMode : "none",
            virtualDisplayPlacement: virtualDisplayPlacement,
            sshHost: sshConn.host,
            sshPort: sshConn.port,
            sshUser: sshConn.user,
            sshPassword: sshConn.password,
            privateKeyName: sshConn.keyName,
            privateKeyPassphrase: sshConn.keyPassphrase,
            preferredDisplay: prefDisplay,
            peerClipboardHost: peerEp?.host,
            peerClipboardPort: peerEp?.port ?? PeerFileClient.defaultPort,
            peerClipboardToken: peerEp?.token ?? "",
            peerClientToken: clientTok,
            isEphemeralAuth: isEphem
        )
        presentedStream = true
    }

    private func restartMetricsAutoRefresh() {
        autoRefreshTask?.cancel()
        autoRefreshTask = nil
        let interval = refreshIntervalSeconds
        guard interval > 0 else { return }
        autoRefreshTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(interval) * 1_000_000_000)
                if Task.isCancelled { break }
                guard let self, self.activeStream == nil, !self.hosts.isEmpty else { continue }
                await self.probeAllHosts()
            }
        }
    }

    // MARK: - Account & Control Plane + Auto Mesh Sync

    private func startBackgroundLoop() {
        heartbeatTask?.cancel()
        heartbeatTask = Task { [weak self] in
            guard let self else { return }
            if self.account.isLoggedIn {
                await self.syncAccountNow(silent: true)
            }
            await self.probeAllHosts()
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 30_000_000_000)
                if Task.isCancelled { break }
                if self.activeStream != nil { continue }
                if self.account.isLoggedIn {
                    await self.syncAccountNow(silent: true)
                }
            }
        }
    }

    func handleSceneDidBecomeActive() {
        guard account.isLoggedIn, activeStream == nil else { return }
        Task {
            await mesh.refreshLivePeers()
            if !mesh.engineRunning {
                await reconnectMesh()
            } else {
                await probeAllHosts()
            }
        }
    }

    func login(serverUrl: String, username: String, password: String) async throws {
        isSyncingAccount = true
        accountErrorMessage = nil
        defer { isSyncingAccount = false }

        let devId = localDeviceId()
        let devName = localDeviceName()
        let resp = try await controlPlane.login(
            serverUrl: serverUrl,
            username: username,
            password: password,
            deviceId: devId,
            deviceName: devName
        )
        applyControlPlaneResponse(resp, serverUrl: serverUrl, fallbackToken: resp.token ?? "")
        await mesh.startOrSync(account: account, hosts: hosts, preferredStreamHost: selectedHost)
        try? await Task.sleep(nanoseconds: 1_500_000_000)
        await mesh.refreshLivePeers()
        await probeAllHosts()
    }

    func register(serverUrl: String, username: String, password: String, inviteCode: String) async throws {
        isSyncingAccount = true
        accountErrorMessage = nil
        defer { isSyncingAccount = false }

        let devId = localDeviceId()
        let devName = localDeviceName()
        let resp = try await controlPlane.register(
            serverUrl: serverUrl,
            username: username,
            password: password,
            inviteCode: inviteCode,
            deviceId: devId,
            deviceName: devName
        )
        applyControlPlaneResponse(resp, serverUrl: serverUrl, fallbackToken: resp.token ?? "")
        await mesh.startOrSync(account: account, hosts: hosts, preferredStreamHost: selectedHost)
        try? await Task.sleep(nanoseconds: 1_500_000_000)
        await mesh.refreshLivePeers()
        await probeAllHosts()
    }

    func syncAccountNow(silent: Bool = false) async {
        guard account.isLoggedIn else { return }
        if !silent {
            isSyncingAccount = true
            accountErrorMessage = nil
        }
        defer {
            if !silent { isSyncingAccount = false }
        }

        let expectedToken = account.token
        do {
            let resp = try await controlPlane.heartbeat(
                serverUrl: account.serverUrl,
                token: expectedToken,
                deviceName: localDeviceName()
            )
            // Guard against concurrent logout or account switch while heartbeat was in flight
            guard account.token == expectedToken else { return }
            applyControlPlaneResponse(resp, serverUrl: account.serverUrl, fallbackToken: expectedToken)
            await mesh.startOrSync(account: account, hosts: hosts, preferredStreamHost: selectedHost)
            if !silent {
                accountStatusMessage = L("Synced \(resp.devices.count) devices", "已同步 \(resp.devices.count) 台设备")
            }
        } catch {
            guard account.token == expectedToken else { return }
            if let cpErr = error as? ControlPlaneError, cpErr.httpStatusCode == 401 {
                await logout()
                let msg = L("This device was removed from your account. Signed out automatically.", "当前设备已被其他设备移除，已自动退出登录。")
                accountErrorMessage = msg
                showFeedback(msg, isError: true)
                return
            }
            if !silent {
                accountErrorMessage = error.localizedDescription
            }
        }
    }

    func reconnectMesh() async {
        mesh.stop()
        try? await Task.sleep(nanoseconds: 350_000_000)
        await mesh.startOrSync(account: account, hosts: hosts, preferredStreamHost: selectedHost)
        try? await Task.sleep(nanoseconds: 1_500_000_000)
        await mesh.refreshLivePeers()
        await probeAllHosts()
    }

    func logout() async {
        // 1. Cancel any in-flight stream preparation (tearing down any newly activated virtual display)
        if let prepTask = prepareStreamTask {
            prepTask.cancel()
            await prepTask.value
            prepareStreamTask = nil
        }

        // 2. Stop any active stream FIRST while mesh tunnel & PeerFS tokens are still intact
        let currentTarget = activeStream
        let currentSession = activeStreamSession
        if let currentSession {
            await currentSession.stopAndWait(quitRemoteApp: true) { [weak self] in
                if let host = currentTarget?.host {
                    await self?.revokeEphemeralHostAuthAsync(for: host)
                }
            }
            activeStreamSession = nil
        } else if let currentTarget, currentTarget.enableVirtualDisplay,
                  let pHost = currentTarget.peerClipboardHost, !pHost.isEmpty, !currentTarget.peerClipboardToken.isEmpty {
            _ = try? await PeerFileClient.shared.setVirtualDisplay(
                host: pHost,
                port: currentTarget.peerClipboardPort,
                token: currentTarget.peerClipboardToken,
                clientToken: currentTarget.peerClientToken,
                enabled: false,
                timeout: 8.0
            )
        }
        if let hostId = currentTarget?.host.id {
            clearLocalSunshineBusy(for: hostId)
        }
        activeStream = nil

        // 3. Stop all active SSH port forwards
        stopAllPortForwards()

        // 4. Stop mesh and clear credentials / synced hosts
        mesh.stop()
        let serverUrl = account.serverUrl
        let token = account.token
        revokingDeviceIds.removeAll()
        revokingVirtualIPs.removeAll()
        account = AccountSession(serverUrl: serverUrl)
        accountDevices = []
        accountStatusMessage = nil
        accountErrorMessage = nil
        saveAccount()
        clearAllRememberedHostTokens()
        let removedIds = Set(hosts.filter { $0.source == .synced }.map(\.id))
        hosts.removeAll(where: { $0.source == .synced })
        for id in removedIds {
            probes.removeValue(forKey: id)
        }
        if let sel = selectedHostId, !hosts.contains(where: { $0.id == sel }) {
            selectedHostId = sortedHosts.first?.id
        }
        saveHosts()
        if !token.isEmpty {
            await controlPlane.logout(serverUrl: serverUrl, token: token)
        }
    }

    func activateRemoteHost(_ host: HostRecord) async throws -> String {
        guard account.isLoggedIn else {
            throw ControlPlaneError.serverError(message: L("Please sign in to Control Plane first.", "请先登录控制面账号。"))
        }

        // 1. Fire LAN Wake-on-LAN magic packets for S3/Modern-Standby hosts on the same Wi-Fi/LAN
        let matchedDev = accountDevices.first {
            (host.deviceId != nil && $0.deviceId == host.deviceId)
                || (!host.virtualIP.isEmpty && $0.virtualIp == host.virtualIP)
                || $0.deviceName.caseInsensitiveCompare(host.alias) == .orderedSame
        }
        let targetLanIps = Array(Set(host.lanIPs + (matchedDev?.lanIps ?? [])))
        let wolMacs = Array(Set((host.macAddresses ?? []) + (matchedDev?.macAddresses ?? [])))
        let wolSent = wolMacs.isEmpty ? 0 : WakeOnLan.sendMagicPackets(macAddresses: wolMacs, lanIps: targetLanIps)

        let act = try await controlPlane.activateDevice(
            serverUrl: account.serverUrl,
            token: account.token,
            targetDeviceId: host.deviceId ?? matchedDev?.deviceId ?? "",
            targetName: host.alias,
            targetIp: host.virtualIP,
            action: "activate_host"
        )
        for attempt in 0..<24 {
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            if attempt == 2 && !wolMacs.isEmpty {
                WakeOnLan.sendMagicPackets(macAddresses: wolMacs, lanIps: targetLanIps)
            }
            if let status = try? await controlPlane.getCommandStatus(
                serverUrl: account.serverUrl,
                token: account.token,
                commandId: act.commandId
            ) {
                if status.status == "done" || status.status == "completed" || status.status == "ok" {
                    if let hp = status.sunshineHttpPort {
                        updateHost(id: host.id) {
                            $0.httpPort = hp
                            $0.httpsPort = status.sunshineHttpsPort ?? max(1, hp - 5)
                            $0.sunshineEnabled = true
                            $0.isPaired = true
                        }
                        await mesh.startOrSync(account: account, hosts: hosts, preferredStreamHost: selectedHost)
                    }
                    if let updated = hosts.first(where: { $0.id == host.id }) {
                        await probeHost(updated)
                    }
                    return wolSent > 0
                        ? L("Host woken (WoL + display) & ready!", "主机已唤醒（WoL + 亮屏）并就绪！")
                        : L("Remote host activated & paired!", "远端被控端已激活并完成配对！")
                } else if status.status == "failed" || status.status == "error" {
                    throw ControlPlaneError.serverError(message: status.error ?? "Activation failed")
                }
            }
        }
        await probeHost(host)
        return wolSent > 0
            ? L("WoL & wake signal sent (waiting for host to resume).", "已广播 WoL 魔术包并下发唤醒指令，等待主机恢复。")
            : L("Activation command sent.", "已下发远程唤醒指令。")
    }

    private func applyControlPlaneResponse(_ resp: ControlPlaneStateResponse, serverUrl: String, fallbackToken: String) {
        let prevAccount = account
        let token = (resp.token?.isEmpty == false) ? resp.token! : fallbackToken
        let switchedUser = prevAccount.isLoggedIn && prevAccount.username.caseInsensitiveCompare(resp.user.username) != .orderedSame
        if switchedUser {
            revokingDeviceIds.removeAll()
            revokingVirtualIPs.removeAll()
            clearAllRememberedHostTokens()
            hosts.removeAll(where: { $0.source == .synced })
            probes.removeAll()
        }
        if prevAccount.isLoggedIn && !prevAccount.token.isEmpty && prevAccount.token != token {
            let oldUrl = prevAccount.serverUrl
            let oldTok = prevAccount.token
            Task { await controlPlane.logout(serverUrl: oldUrl, token: oldTok) }
        }
        account = AccountSession(
            serverUrl: serverUrl,
            username: resp.user.username,
            displayName: resp.user.displayName,
            avatar: resp.user.avatar,
            token: token,
            deviceId: resp.device.deviceId,
            deviceName: resp.device.deviceName,
            virtualIp: resp.device.virtualIp,
            virtualCidr: resp.device.virtualCidr,
            mesh: resp.mesh
        )
        let isRevoking: (String, String) -> Bool = { devId, vip in
            if !devId.isEmpty && self.revokingDeviceIds.contains(devId) { return true }
            let normVip = vip.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !normVip.isEmpty && self.revokingVirtualIPs.contains(normVip) { return true }
            return false
        }
        accountDevices = resp.devices.filter { !isRevoking($0.deviceId, $0.virtualIp) }
        saveAccount()

        let myId = resp.device.deviceId
        let peerDevices = resp.devices.filter { $0.deviceId != myId && !isRevoking($0.deviceId, $0.virtualIp) }
        let peerIds = Set(peerDevices.map(\.deviceId))

        hosts.removeAll { host in
            guard host.source == .synced else { return false }
            if isRevoking(host.deviceId ?? "", host.virtualIP) { return false }
            return host.deviceId.map { !peerIds.contains($0) } ?? true
        }

        for dev in peerDevices {
            let syncedId = "cp-\(dev.deviceId)"
            let preferredAddr = dev.lanIps.first ?? dev.virtualIp
            if let idx = hosts.firstIndex(where: { $0.id == syncedId || $0.deviceId == dev.deviceId }) {
                hosts[idx].alias = dev.deviceName
                hosts[idx].virtualIP = dev.virtualIp
                hosts[idx].lanIPs = dev.lanIps
                if !dev.macAddresses.isEmpty {
                    hosts[idx].macAddresses = Array(Set((hosts[idx].macAddresses ?? []) + dev.macAddresses)).sorted()
                }
                if hosts[idx].address.isEmpty || hosts[idx].source == .synced {
                    hosts[idx].address = preferredAddr
                }
                if hosts[idx].hasCustomPort != true {
                    hosts[idx].httpPort = dev.sunshineHttpPort
                    hosts[idx].httpsPort = dev.sunshineHttpsPort
                }
                if !dev.sshUser.isEmpty {
                    hosts[idx].sshUser = dev.sshUser
                }
                hosts[idx].sshPort = dev.sshPort > 0 ? dev.sshPort : 22
                hosts[idx].platform = dev.platform
                hosts[idx].controlPlaneOnline = dev.online
                hosts[idx].sunshineEnabled = dev.sunshineEnabled
                if dev.sunshineEnabled && !hosts[idx].isPaired && probes[hosts[idx].id]?.serverInfo?.pairVerified != true {
                    hosts[idx].isPaired = true
                }
            } else {
                let record = HostRecord(
                    id: syncedId,
                    alias: dev.deviceName,
                    address: preferredAddr,
                    virtualIP: dev.virtualIp,
                    lanIPs: dev.lanIps,
                    macAddresses: dev.macAddresses.isEmpty ? nil : dev.macAddresses,
                    httpPort: dev.sunshineHttpPort,
                    httpsPort: dev.sunshineHttpsPort,
                    sshUser: dev.sshUser,
                    sshPort: dev.sshPort > 0 ? dev.sshPort : 22,
                    platform: dev.platform,
                    source: .synced,
                    deviceId: dev.deviceId,
                    isPinned: false,
                    isPaired: dev.sunshineEnabled,
                    serverName: dev.deviceName,
                    controlPlaneOnline: dev.online,
                    sunshineEnabled: dev.sunshineEnabled
                )
                hosts.append(record)
            }
        }
        if selectedHostId == nil {
            selectedHostId = sortedHosts.first?.id
        }
        saveHosts()
    }
}
