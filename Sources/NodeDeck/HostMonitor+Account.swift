import AppKit
import Foundation
import NodeDeckCore

extension HostMonitor {
    func loadAccountStateFromDisk() {
        accountSession = EmbeddedEasyTierManager.loadSession()
        configurePeerFileServerFromSession()
        if accountSession.isLoggedIn {
            Task {
                await syncAccountState(silent: true)
                // One-time silent check: if still on legacy static easytier-core LaunchDaemon,
                // prompt once to upgrade to self-healing pure-Rust nodedeck-mesh-daemon.
                if !EmbeddedEasyTierManager.isAutoMeshDaemonInstalled(),
                   EmbeddedEasyTierManager.resolveMeshDaemonBinary() != nil {
                    try? await startBuiltInMacMesh()
                }
            }
            startAccountHeartbeatLoop()
        } else if pruneSyncedAccountHosts(keeping: []) {
            reloadConfiguration()
        }
    }

    func configurePeerFileServerFromSession() {
        PeerFileTransferServer.shared.setClipboardHandlers(
            reader: {
                if Thread.isMainThread {
                    return NSPasteboard.general.string(forType: .string)
                }
                return DispatchQueue.main.sync {
                    NSPasteboard.general.string(forType: .string)
                }
            },
            writer: { text in
                if Thread.isMainThread {
                    NSPasteboard.general.clearContents()
                    return NSPasteboard.general.setString(text, forType: .string)
                }
                return DispatchQueue.main.sync {
                    NSPasteboard.general.clearContents()
                    return NSPasteboard.general.setString(text, forType: .string)
                }
            }
        )
        if let mesh = accountSession.mesh, !mesh.networkName.isEmpty, !mesh.networkSecret.isEmpty {
            PeerFileTransferServer.shared.configure(
                networkName: mesh.networkName,
                networkSecret: mesh.networkSecret
            )
        } else {
            PeerFileTransferServer.shared.stop()
        }
    }

    var currentPeerFileAuthToken: String {
        guard let mesh = accountSession.mesh else { return "" }
        return PeerFileAgentProtocol.deriveAuthToken(
            networkName: mesh.networkName,
            networkSecret: mesh.networkSecret
        )
    }

    func startAccountHeartbeatLoop() {
        Task { [weak self] in
            while let self {
                try? await Task.sleep(nanoseconds: 10_000_000_000)
                guard self.accountSession.isLoggedIn else { break }
                await self.syncAccountState(silent: true)
            }
        }
    }

    private static let cachedDeviceMacsKey = "nodedeck.cachedDeviceMacs"
    private static let syncedAccountAliasesKey = "nodedeck.syncedAccountAliases"

    private func loadSyncedAccountAliases() -> Set<String> {
        Set(UserDefaults.standard.stringArray(forKey: Self.syncedAccountAliasesKey) ?? [])
    }

    private func saveSyncedAccountAliases(_ aliases: Set<String>) {
        UserDefaults.standard.set(Array(aliases).sorted(), forKey: Self.syncedAccountAliasesKey)
    }

    /// Removes cloud-synced hosts that were previously auto-added by NodeDeck from ~/.ssh/config
    /// and sunshine-hosts.json whenever they are no longer in the current account (or on sign-out).
    /// Hand-written local ~/.ssh/config entries outside `syncedAccountAliases` are never touched.
    private func pruneSyncedAccountHosts(keeping activeAliasesLower: Set<String>, extraTrackedAliases: [String] = []) -> Bool {
        var tracked = loadSyncedAccountAliases()
        for a in extraTrackedAliases where !a.isEmpty {
            tracked.insert(a)
        }
        var sshChanged = false
        var sunshineChanged = false
        var remaining = Set<String>()
        for alias in tracked {
            let lower = alias.lowercased()
            if activeAliasesLower.contains(lower) {
                remaining.insert(alias)
                continue
            }
            if (try? SSHConfigEditor.deleteHost(alias: alias, configURL: configURL)) != nil {
                sshChanged = true
            }
            let beforeSun = sunshineHostConfigs.count
            sunshineHostConfigs.removeAll { $0.hostAlias.caseInsensitiveCompare(alias) == .orderedSame }
            if sunshineHostConfigs.count != beforeSun {
                sunshineChanged = true
            }
        }
        saveSyncedAccountAliases(remaining)
        if sunshineChanged {
            try? SunshineClient.saveHosts(sunshineHostConfigs)
        }
        return sshChanged
    }

    private func loadCachedDeviceMacs() -> [String: [String]] {
        (UserDefaults.standard.dictionary(forKey: Self.cachedDeviceMacsKey) as? [String: [String]]) ?? [:]
    }

    private func cacheDeviceMacs(from devices: [ControlPlaneDevice]) {
        var cache = loadCachedDeviceMacs()
        var changed = false
        for dev in devices {
            let key = dev.deviceId.isEmpty ? dev.deviceName.lowercased() : dev.deviceId
            guard !key.isEmpty else { continue }
            var combined = cache[key] ?? []
            combined.append(contentsOf: dev.macAddresses)
            if !dev.lanIps.isEmpty {
                combined.append(contentsOf: WakeOnLan.lookupArpMacs(forIps: dev.lanIps))
            }
            let norm = WakeOnLan.normalizeMacList(combined)
            if !norm.isEmpty && norm != cache[key] {
                cache[key] = norm
                changed = true
            }
        }
        if changed {
            UserDefaults.standard.set(cache, forKey: Self.cachedDeviceMacsKey)
        }
    }

    func activateDeviceViaAccount(for host: SSHHost) async throws -> SunshineHostConfig {
        guard accountSession.isLoggedIn else {
            throw ControlPlaneError.serverError("Not signed in to a NodeDeck account")
        }
        if let pub = EmbeddedEasyTierManager.readPublicMoonlightIdentity() {
            try? await controlPlaneClient.registerClientCert(
                serverUrl: accountSession.serverUrl,
                token: accountSession.token,
                deviceName: accountSession.deviceName,
                uniqueId: pub.uniqueId,
                certPem: pub.certPem
            )
        }

        // 1. Broadcast Wake-on-LAN magic packets for S3/Modern-Standby hosts on the same LAN
        let matchedDev = accountDevices.first {
            $0.virtualIp.caseInsensitiveCompare(host.hostName) == .orderedSame
                || $0.deviceName.caseInsensitiveCompare(host.alias) == .orderedSame
        }
        let targetLanIps = matchedDev?.lanIps ?? []
        var wolMacs = matchedDev?.macAddresses ?? []
        let macCache = loadCachedDeviceMacs()
        if let devId = matchedDev?.deviceId, let cached = macCache[devId] {
            wolMacs.append(contentsOf: cached)
        }
        if let cachedByName = macCache[host.alias.lowercased()] {
            wolMacs.append(contentsOf: cachedByName)
        }
        if !targetLanIps.isEmpty {
            wolMacs.append(contentsOf: WakeOnLan.lookupArpMacs(forIps: targetLanIps))
        }
        let normalizedWolMacs = WakeOnLan.normalizeMacList(wolMacs)
        if !normalizedWolMacs.isEmpty {
            WakeOnLan.sendMagicPackets(macAddresses: normalizedWolMacs, lanIps: targetLanIps)
        }

        let act = try await controlPlaneClient.activateDevice(
            serverUrl: accountSession.serverUrl,
            token: accountSession.token,
            targetDeviceId: matchedDev?.deviceId ?? "",
            targetName: host.alias,
            targetIp: host.hostName,
            action: "activate_host"
        )
        var httpPort = act.targetDevice?.sunshineHttpPort ?? 47989
        var httpsPort = act.targetDevice?.sunshineHttpsPort ?? max(1, httpPort - 5)
        let addr = act.targetDevice?.virtualIp.isEmpty == false ? act.targetDevice!.virtualIp : host.hostName

        for attempt in 0..<26 {
            try await Task.sleep(nanoseconds: 1_000_000_000)
            if attempt == 2 && !normalizedWolMacs.isEmpty {
                WakeOnLan.sendMagicPackets(macAddresses: normalizedWolMacs, lanIps: targetLanIps)
            }
            if let st = try? await controlPlaneClient.getCommandStatus(
                serverUrl: accountSession.serverUrl,
                token: accountSession.token,
                commandId: act.commandId
            ) {
                if st.status == "done" {
                    if let p = st.sunshineHttpPort { httpPort = p }
                    if let sp = st.sunshineHttpsPort { httpsPort = sp }
                    break
                } else if st.status == "failed" {
                    throw ControlPlaneError.serverError(st.error ?? "Target device failed to activate host")
                }
            }
        }

        let cfg = SunshineHostConfig(
            hostAlias: host.alias,
            address: addr,
            httpPort: httpPort,
            httpsPort: httpsPort,
            serverName: host.alias,
            isPaired: true
        )
        sunshineHostConfigs.removeAll {
            $0.hostAlias.caseInsensitiveCompare(host.alias) == .orderedSame || $0.address == addr
        }
        sunshineHostConfigs.append(cfg)
        try? SunshineClient.saveHosts(sunshineHostConfigs)
        return cfg
    }

    func registerAccount(serverUrl: String, username: String, password: String, inviteCode: String) async throws {
        let deviceId = EmbeddedEasyTierManager.getOrCreateDeviceId()
        let deviceName = Host.current().localizedName?.replacingOccurrences(of: " ", with: "-") ?? "mac"
        let resp = try await controlPlaneClient.register(
            serverUrl: serverUrl,
            username: username,
            password: password,
            inviteCode: inviteCode,
            deviceId: deviceId,
            deviceName: deviceName
        )
        await applyAccountResponse(serverUrl: serverUrl, response: resp, fallbackToken: nil)
        try? await startBuiltInMacMesh()
    }

    func loginAccount(serverUrl: String, username: String, password: String) async throws {
        let deviceId = EmbeddedEasyTierManager.getOrCreateDeviceId()
        let deviceName = Host.current().localizedName?.replacingOccurrences(of: " ", with: "-") ?? "mac"
        let resp = try await controlPlaneClient.login(
            serverUrl: serverUrl,
            username: username,
            password: password,
            deviceId: deviceId,
            deviceName: deviceName
        )
        await applyAccountResponse(serverUrl: serverUrl, response: resp, fallbackToken: nil)
        try? await startBuiltInMacMesh()
    }

    func syncAccountState(silent: Bool = false) async {
        guard accountSession.isLoggedIn else { return }
        let expectedToken = accountSession.token
        do {
            let resp = try await controlPlaneClient.heartbeat(
                serverUrl: accountSession.serverUrl,
                token: expectedToken,
                deviceName: accountSession.deviceName.isEmpty ? "mac" : accountSession.deviceName,
                meshIpv4: accountSession.virtualCidr
            )
            // Guard against concurrent logout or account switch while heartbeat was in flight
            guard accountSession.token == expectedToken else { return }
            await applyAccountResponse(serverUrl: accountSession.serverUrl, response: resp, fallbackToken: expectedToken)
            if !silent {
                showFeedback(.success, AppLocalization.shared.t("账号与设备列表已同步", "Account & devices synced"))
            }
        } catch {
            if !silent {
                showFeedback(.error, error.localizedDescription)
            }
        }
    }

    func logoutAccount() async {
        let prev = accountSession
        let prevDeviceAliases = accountDevices
            .filter { $0.deviceId != prev.deviceId }
            .map { $0.deviceName.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let cleared = AccountSession(serverUrl: prev.serverUrl.isEmpty ? ControlPlaneClient.defaultServerURL : prev.serverUrl)
        accountSession = cleared
        accountDevices = []
        activeCoopRoomName = nil
        activeRemoteAssistName = nil
        configurePeerFileServerFromSession()
        EmbeddedEasyTierManager.saveSession(cleared)
        RememberedHostAuthStore.shared.clearAll()
        UserDefaults.standard.removeObject(forKey: Self.cachedDeviceMacsKey)
        let sshChanged = pruneSyncedAccountHosts(keeping: [], extraTrackedAliases: prevDeviceAliases)
        if sshChanged {
            reloadConfiguration()
        } else {
            refreshSnapshotIdentities()
        }
        if prev.isLoggedIn {
            await controlPlaneClient.logout(serverUrl: prev.serverUrl, token: prev.token)
        }
        showFeedback(.info, AppLocalization.shared.t("已退出账号并清理该账号设备缓存", "Signed out and cleared account devices"))
    }

    func startBuiltInMacMesh() async throws {
        let tomlURL = try EmbeddedEasyTierManager.writeRuntimeToml(for: accountSession)
        try await EmbeddedEasyTierManager.installAndStartSystemMeshDaemon(tomlURL: tomlURL)
        showFeedback(.success, AppLocalization.shared.t("内置 EasyTier 组网已启动 (\(accountSession.virtualIp))", "Built-in EasyTier Mesh started (\(accountSession.virtualIp))"))
        refreshAll()
    }

    private func applyAccountResponse(
        serverUrl: String,
        response: ControlPlaneStateResponse,
        fallbackToken: String?
    ) async {
        let prevSession = accountSession
        let prevDeviceAliases = accountDevices
            .filter { $0.deviceId != prevSession.deviceId }
            .map { $0.deviceName.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let token = response.token ?? fallbackToken ?? ""
        let session = AccountSession(
            serverUrl: serverUrl.trimmingCharacters(in: CharacterSet(charactersIn: "/ ")),
            username: response.user.username,
            displayName: response.user.displayName,
            avatar: response.user.avatar,
            token: token,
            deviceId: response.device.deviceId,
            deviceName: response.device.deviceName,
            virtualIp: response.device.virtualIp,
            virtualCidr: response.device.virtualCidr,
            mesh: response.mesh
        )
        let switchingAccount = prevSession.isLoggedIn && (
            prevSession.username.caseInsensitiveCompare(session.username) != .orderedSame
                || (!token.isEmpty && prevSession.token != token)
        )
        if switchingAccount {
            if prevSession.username.caseInsensitiveCompare(session.username) != .orderedSame {
                RememberedHostAuthStore.shared.clearAll()
                UserDefaults.standard.removeObject(forKey: Self.cachedDeviceMacsKey)
            }
            if !prevSession.token.isEmpty && prevSession.token != token {
                let oldUrl = prevSession.serverUrl
                let oldTok = prevSession.token
                Task { await controlPlaneClient.logout(serverUrl: oldUrl, token: oldTok) }
            }
        }
        accountSession = session
        accountDevices = response.devices
        cacheDeviceMacs(from: response.devices)
        configurePeerFileServerFromSession()
        EmbeddedEasyTierManager.saveSession(session)
        _ = try? EmbeddedEasyTierManager.writeRuntimeToml(for: session)

        // Zero-Trust LAN Security:
        // Do NOT auto-inject same-account SSH keys into ~/.ssh/authorized_keys and do NOT auto-pair
        // same-account Moonlight client certificates into local Sunshine host_state.json.
        // Friends sharing the same account get full P2P LAN mesh (10.99.0.x) for co-op gaming,
        // while Remote Desktop / File Transfer / Clipboard strictly require this host's local
        // Access Password via POST /peer/v1/authorize (TCP 48025).
        SunshineHostManager.shared.flushPendingReloadIfIdle()
        // Keep macOS display awake while an active remote stream is running so display sleep never interrupts capture,
        // and run host-side privacy/virtual-display watchdog so abnormal client crashes never leave Mac stuck black.
        let hasActiveLocalStream = SunshineHostManager.shared.currentState() == .running && SunshineHostManager.shared.hasActiveStreamSession()
        if hasActiveLocalStream {
            SunshineHostManager.shared.wakeDisplayAndPreventSleep(seconds: 30)
        }
        DisplayPrivacyManager.shared.watchdogTick(hasActiveStream: hasActiveLocalStream)

        // Execute remote wake/activation commands from same-account devices (zero auto-trust cert injection)
        if !response.pendingCommands.isEmpty && !token.isEmpty {
            for cmd in response.pendingCommands where cmd.action == "activate_host" {
                var hostReady = SunshineHostManager.shared.currentState() == .running
                // Actively wake macOS display & prevent immediate sleep so ScreenCaptureKit/CoreGraphics can stream
                SunshineHostManager.shared.wakeDisplayAndPreventSleep(seconds: 30)
                if !hostReady {
                    _ = try? SunshineHostManager.shared.startHost()
                }
                // Wait until port 47989 is genuinely listening before ACKing done (covers VideoToolbox probe time)
                hostReady = await SunshineHostManager.shared.waitUntilListening(port: 47989, timeoutSeconds: 16.0)
                refreshLocalSunshineHostState()
                await controlPlaneClient.ackCommand(
                    serverUrl: session.serverUrl,
                    token: token,
                    commandId: cmd.id,
                    status: hostReady ? "done" : "failed",
                    result: [
                        "sunshine_enabled": hostReady,
                        "sunshine_http_port": 47989,
                        "sunshine_https_port": 47984,
                        "error": hostReady ? "" : "macOS nodedeck-host did not listen on port 47989 within timeout"
                    ]
                )
            }
        }

        // Auto-discover & upsert remote account host devices into ~/.ssh/config AND sunshine-hosts.json
        // so newly joined devices appear immediately in Mac's sidebar and are stream-ready.
        // Also prune any previously NodeDeck-synced aliases that no longer belong to the current account.
        var sshConfigChanged = false
        var sunshineChanged = false
        var trackedAliases = loadSyncedAccountAliases()
        var currentAccountAliasesLower = Set<String>()
        let desktopPlatforms: Set<String> = ["linux", "macos", "darwin", "windows"]
        for dev in response.devices where dev.deviceId != session.deviceId && (dev.role == "host" || dev.role == "both" || desktopPlatforms.contains(dev.platform.lowercased())) && !dev.virtualIp.isEmpty {
            let a = dev.deviceName.trimmingCharacters(in: .whitespacesAndNewlines)
            if !a.isEmpty && (session.virtualIp.isEmpty || dev.virtualIp.caseInsensitiveCompare(session.virtualIp) != .orderedSame) {
                currentAccountAliasesLower.insert(a.lowercased())
            }
        }
        if pruneSyncedAccountHosts(
            keeping: currentAccountAliasesLower,
            extraTrackedAliases: switchingAccount ? prevDeviceAliases : []
        ) {
            sshConfigChanged = true
        }
        trackedAliases = loadSyncedAccountAliases()

        let existingHosts: [SSHHost] = (try? SSHConfigParser.discover(configURL: configURL)) ?? []
        let defaultIdFile = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".ssh/id_ed25519").path
        let hasDefaultId = FileManager.default.fileExists(atPath: defaultIdFile)

        for dev in response.devices where dev.deviceId != session.deviceId && (dev.role == "host" || dev.role == "both" || desktopPlatforms.contains(dev.platform.lowercased())) && !dev.virtualIp.isEmpty {
            let alias = dev.deviceName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !alias.isEmpty else { continue }
            if !session.virtualIp.isEmpty && dev.virtualIp.caseInsensitiveCompare(session.virtualIp) == .orderedSame {
                continue
            }

            let matchedHost = existingHosts.first { h in
                let aliasHit = h.allAliases.contains { $0.caseInsensitiveCompare(alias) == .orderedSame }
                let ipHit = h.hostName.caseInsensitiveCompare(dev.virtualIp) == .orderedSame
                return aliasHit || ipHit
            }
            if matchedHost == nil {
                let draft = SSHHostDraft(
                    alias: alias,
                    hostName: dev.virtualIp,
                    user: dev.sshUser.isEmpty ? NSUserName() : dev.sshUser,
                    port: String(dev.sshPort > 0 ? dev.sshPort : 22),
                    identityFile: hasDefaultId ? "~/.ssh/id_ed25519" : ""
                )
                if (try? SSHConfigEditor.upsertHost(draft, configURL: configURL)) != nil {
                    sshConfigChanged = true
                    trackedAliases.insert(alias)
                }
            } else if let existing = matchedHost,
                      !dev.sshUser.isEmpty,
                      existing.user.caseInsensitiveCompare(dev.sshUser) != .orderedSame,
                      existing.user == NSUserName() {
                // Keep synced SSH username up to date (e.g. Windows username reported after activation)
                let draft = SSHHostDraft(
                    alias: existing.alias,
                    hostName: existing.hostName,
                    user: dev.sshUser,
                    port: String(existing.port),
                    identityFile: existing.identityFile ?? (hasDefaultId ? "~/.ssh/id_ed25519" : ""),
                    proxyJump: existing.proxyJump ?? ""
                )
                if (try? SSHConfigEditor.upsertHost(draft, configURL: configURL)) != nil {
                    sshConfigChanged = true
                }
            }

            if dev.sunshineEnabled {
                let sunExists = sunshineHostConfigs.contains {
                    $0.hostAlias.caseInsensitiveCompare(alias) == .orderedSame || $0.address == dev.virtualIp
                }
                if !sunExists {
                    let cfg = SunshineHostConfig(
                        hostAlias: alias,
                        address: dev.virtualIp,
                        httpPort: dev.sunshineHttpPort,
                        httpsPort: dev.sunshineHttpsPort,
                        serverName: alias,
                        isPaired: true
                    )
                    sunshineHostConfigs.append(cfg)
                    sunshineChanged = true
                }
            }
        }
        saveSyncedAccountAliases(trackedAliases)
        if sunshineChanged {
            try? SunshineClient.saveHosts(sunshineHostConfigs)
        }
        if sshConfigChanged {
            reloadConfiguration()
        } else {
            refreshSnapshotIdentities()
        }
    }
}
