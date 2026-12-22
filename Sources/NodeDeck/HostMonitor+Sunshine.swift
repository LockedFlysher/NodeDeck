import Foundation
import NodeDeckCore

struct StreamConflictPrompt: Identifiable {
    enum Kind {
        case localSingleSession(activeHostName: String)
        case remoteHostBusy
    }
    let id = UUID()
    let kind: Kind
    let targetDisplayName: String
    let hostAlias: String?
    let address: String
    let httpPort: Int
    let appTitle: String
    let width: Int
    let height: Int
    let fps: Int
    let enablePrivacyScreen: Bool
    let enableVirtualDisplay: Bool
    let virtualDisplayMode: VirtualDisplayMode
    let virtualDisplayPlacement: VirtualDisplayPlacement
    let startFullscreen: Bool
    let peerClientToken: String
    let isEphemeralAuth: Bool
}

extension HostMonitor {
    // MARK: - Native Sunshine / Moonlight Management

    func sunshineConfig(for host: SSHHost) -> SunshineHostConfig? {
        let aliasesLower = Set(host.allAliases.map { $0.lowercased() })
        return sunshineHostConfigs.first { cfg in
            aliasesLower.contains(cfg.hostAlias.lowercased()) ||
                cfg.address.caseInsensitiveCompare(host.hostName) == .orderedSame
        }
    }

    func presentPairSunshine(for host: SSHHost) {
        sunshinePairTargetHost = host
        isShowingSunshinePairSheet = true
    }

    func saveSunshineHostConfig(_ config: SunshineHostConfig) {
        var updated = sunshineHostConfigs
        if let idx = updated.firstIndex(where: {
            $0.hostAlias.caseInsensitiveCompare(config.hostAlias) == .orderedSame ||
                $0.address.caseInsensitiveCompare(config.address) == .orderedSame
        }) {
            updated[idx] = config
        } else {
            updated.append(config)
        }
        sunshineHostConfigs = updated
        Task.detached(priority: .utility) {
            try? SunshineClient.saveHosts(updated)
        }
        showFeedback(.success, "Paired native Sunshine desktop for \(config.hostAlias) (\(config.address)).")
    }

    func removeSunshineHostConfig(_ config: SunshineHostConfig) {
        sunshineHostConfigs.removeAll { $0.id == config.id }
        let updated = sunshineHostConfigs
        Task.detached(priority: .utility) {
            try? SunshineClient.saveHosts(updated)
        }
        showFeedback(.info, "Unpaired Sunshine host \(config.hostAlias).")
    }

    func refreshLocalSunshineHostState() {
        Task.detached(priority: .utility) {
            if SunshineHostManager.isAutoStartEnabled && SunshineHostManager.shared.currentState() == .stopped {
                _ = try? SunshineHostManager.shared.startHost()
            }
            let state = SunshineHostManager.shared.currentState()
            let perms = SunshineHostManager.checkPermissions()
            await MainActor.run {
                self.localSunshineHostState = state
                self.localHostPermissions = perms
            }
        }
    }

    func setLocalSunshineHostEnabled(_ enabled: Bool) {
        if enabled {
            do {
                _ = try SunshineHostManager.shared.startHost()
                refreshLocalSunshineHostState()
                Task { await syncAccountState(silent: true) }
                let perms = SunshineHostManager.checkPermissions()
                if !perms.screenRecording {
                    showFeedback(.info, AppLocalization.shared.t("已启动本机被控，请完成「录屏与系统录音」权限授权后重启生效。", "Local host started. Grant Screen Recording permission to NodeDeck."))
                } else {
                    showFeedback(.success, AppLocalization.shared.t("已开启本机被控（其他设备可直接远控这台 Mac）。", "Local Mac Host enabled."))
                }
            } catch {
                let msg = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                showFeedback(.error, msg)
            }
        } else {
            SunshineHostManager.isAutoStartEnabled = false
            SunshineHostManager.shared.stopHost()
            refreshLocalSunshineHostState()
            Task { await syncAccountState(silent: true) }
            showFeedback(.info, AppLocalization.shared.t("已关闭本机被控服务。", "Local Mac Host disabled."))
        }
    }

    func restartLocalSunshineHost() {
        SunshineHostManager.shared.stopHost()
        Task.detached(priority: .userInitiated) {
            usleep(450_000)
            _ = try? SunshineHostManager.shared.startHost()
            usleep(1_200_000)
            let state = SunshineHostManager.shared.currentState()
            let perms = SunshineHostManager.checkPermissions()
            await MainActor.run {
                self.localSunshineHostState = state
                self.localHostPermissions = perms
                Task { await self.syncAccountState(silent: true) }
            }
        }
    }

    func toggleLocalSunshineHost() {
        setLocalSunshineHostEnabled(localSunshineHostState != .running)
    }

    // MARK: - Linux Multi-User Host Isolation Profiles

    func hostProfile(for host: SSHHost) -> LinuxHostProfile {
        if let existing = hostProfiles.first(where: { profile in
            host.allAliases.contains { $0.caseInsensitiveCompare(profile.hostAlias) == .orderedSame }
        }) {
            return existing
        }
        let pairedPort = sunshineConfig(for: host)?.httpPort ?? 47989
        return LinuxHostProfile(
            hostAlias: host.alias,
            mode: .physicalDesktop,
            display: ":99",
            basePort: pairedPort,
            encoder: "auto",
            cudaDeviceIndex: "0",
            drmRenderNode: "/dev/dri/renderD128",
            virtualAudioSink: false,
            clipboardSync: true,
            autoReconcileOnStart: false
        )
    }

    func presentHostProfile(for host: SSHHost) {
        editingHostProfileTarget = host
        isShowingHostProfileSheet = true
    }

    func saveAndReconcileHostProfile(
        _ profile: LinuxHostProfile,
        for host: SSHHost,
        force: Bool = true
    ) async -> String? {
        var updated = hostProfiles
        if let idx = updated.firstIndex(where: { $0.hostAlias.caseInsensitiveCompare(profile.hostAlias) == .orderedSame }) {
            updated[idx] = profile
        } else {
            updated.append(profile)
        }
        hostProfiles = updated
        Task.detached(priority: .utility) {
            try? LinuxHostProfileManager.saveProfiles(updated)
        }

        // Also update paired Sunshine port locally if it changed
        if var sCfg = sunshineConfig(for: host), sCfg.httpPort != profile.basePort {
            sCfg.httpPort = profile.basePort
            sCfg.httpsPort = profile.basePort - 5
            saveSunshineHostConfig(sCfg)
        }

        do {
            let outcome = try await LinuxHostProfileManager.reconcile(profile: profile, host: host, force: force)
            switch outcome {
            case .upToDate:
                showFeedback(.info, "\(host.alias) 远端配置已是最新，无需重启。")
            case .updated(let restarted):
                showFeedback(
                    .success,
                    restarted
                        ? "已同步 \(host.alias) 的多用户隔离配置并重载 nodedeck-host。"
                        : "已写入 \(host.alias) 的 host.conf 配置。"
                )
            }
            return nil
        } catch {
            return (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
    }

    /// Launches Wireless Secondary Display (无线副屏 — Extend mode): auto-matches this Mac's native
    /// resolution/HiDPI/refresh rate, extends the remote host's desktop on the chosen edge, and
    /// opens fullscreen automatically.
    func launchWirelessSecondaryDisplay(
        hostAlias: String? = nil,
        address: String,
        httpPort: Int = 47989,
        placement: VirtualDisplayPlacement? = nil
    ) {
        let native = StreamResolutionPreset.detectNativeScreenMetrics()
        let chosenPlacement = placement ?? secondaryDisplayPlacement
        launchNativeMoonlightStream(
            hostAlias: hostAlias,
            address: address,
            httpPort: httpPort,
            appTitle: "Desktop",
            width: native.width,
            height: native.height,
            fps: native.fps,
            enablePrivacyScreen: false,
            enableVirtualDisplay: true,
            virtualDisplayMode: .extend,
            virtualDisplayPlacement: chosenPlacement,
            startFullscreen: true
        )
    }

    func launchNativeMoonlightStream(
        hostAlias: String? = nil,
        address: String,
        httpPort: Int = 47989,
        appTitle: String = "Desktop",
        width: Int? = nil,
        height: Int? = nil,
        fps: Int? = nil,
        enablePrivacyScreen: Bool = false,
        enableVirtualDisplay: Bool = false,
        virtualDisplayMode: VirtualDisplayMode = .isolated,
        virtualDisplayPlacement: VirtualDisplayPlacement = .right,
        startFullscreen: Bool = false
    ) {
        let resolvedWidth = width ?? streamResolution.width
        let resolvedHeight = height ?? streamResolution.height
        let resolvedFPS = fps ?? streamRefreshRate.fps

        if !enableVirtualDisplay,
           let preset = StreamResolutionPreset(width: resolvedWidth, height: resolvedHeight),
           preset != streamResolution {
            streamResolution = preset
        }
        if !enableVirtualDisplay,
           let rate = StreamRefreshRate(rawValue: resolvedFPS),
           rate != streamRefreshRate {
            streamRefreshRate = rate
        }

        let meshToken = currentPeerFileAuthToken
        let keys = [hostAlias ?? "", address]
        let savedToken = RememberedHostAuthStore.shared.token(forKeys: keys) ?? ""

        // Zero-Trust Host Access Gate:
        // Before starting a remote desktop stream to any mesh/peer host, verify whether this client
        // is already authorized on the host (via remembered client token). If not, block launch
        // and prompt for the host's local Access Password!
        guard !meshToken.isEmpty, !address.isEmpty else {
            openAuthorizedMoonlightStream(
                hostAlias: hostAlias,
                address: address,
                httpPort: httpPort,
                appTitle: appTitle,
                width: resolvedWidth,
                height: resolvedHeight,
                fps: resolvedFPS,
                enablePrivacyScreen: enablePrivacyScreen,
                enableVirtualDisplay: enableVirtualDisplay,
                virtualDisplayMode: virtualDisplayMode,
                virtualDisplayPlacement: virtualDisplayPlacement,
                startFullscreen: startFullscreen,
                peerClientToken: savedToken,
                isEphemeralAuth: false
            )
            return
        }

        Task {
            if let ping = await PeerFileTransferClient.ping(
                host: address,
                authToken: meshToken,
                clientToken: savedToken,
                timeoutMs: 1200
            ), ping.ok {
                if ping.auth_required == false {
                    // Same-account zero-password direct connect: silently call /peer/v1/authorize
                    // with empty password to auto-sync this Mac's Sunshine mTLS cert and connect in 1 click!
                    let clientId = self.accountSession.deviceId.isEmpty ? (Host.current().localizedName ?? "mac") : self.accountSession.deviceId
                    let deviceName = self.accountSession.deviceName.isEmpty ? (Host.current().localizedName ?? "Mac") : self.accountSession.deviceName
                    let pub = EmbeddedEasyTierManager.readPublicMoonlightIdentity() ?? SunshineClient.shared.ensurePublicIdentity()
                    let autoAuth = await PeerFileTransferClient.authorize(
                        host: address,
                        authToken: meshToken,
                        password: "",
                        clientId: clientId,
                        deviceName: deviceName,
                        uniqueId: pub?.uniqueId ?? "",
                        certPem: pub?.certPem ?? "",
                        remember: true
                    )
                    var effectiveToken = savedToken
                    if autoAuth.ok, let newTok = autoAuth.client_token, !newTok.isEmpty {
                        effectiveToken = newTok
                        RememberedHostAuthStore.shared.save(token: newTok, forKeys: keys)
                    }
                    if let alias = hostAlias, self.sunshineHostConfigs.first(where: {
                        $0.hostAlias.caseInsensitiveCompare(alias) == .orderedSame ||
                        $0.address.caseInsensitiveCompare(address) == .orderedSame
                    }) == nil {
                        let cfg = SunshineHostConfig(
                            hostAlias: alias,
                            address: address,
                            httpPort: httpPort,
                            httpsPort: max(1, httpPort - 5),
                            serverName: alias,
                            isPaired: true
                        )
                        self.sunshineHostConfigs.append(cfg)
                        try? SunshineClient.saveHosts(self.sunshineHostConfigs)
                    }
                    if autoAuth.sunshine_paired == true {
                        try? await Task.sleep(nanoseconds: 450_000_000)
                    }
                    self.openAuthorizedMoonlightStream(
                        hostAlias: hostAlias,
                        address: address,
                        httpPort: httpPort,
                        appTitle: appTitle,
                        width: resolvedWidth,
                        height: resolvedHeight,
                        fps: resolvedFPS,
                        enablePrivacyScreen: enablePrivacyScreen,
                        enableVirtualDisplay: enableVirtualDisplay,
                        virtualDisplayMode: virtualDisplayMode,
                        virtualDisplayPlacement: virtualDisplayPlacement,
                        startFullscreen: startFullscreen,
                        peerClientToken: effectiveToken,
                        isEphemeralAuth: false
                    )
                    return
                } else if ping.auth_required == true, ping.authorized != true {
                    if !savedToken.isEmpty {
                        RememberedHostAuthStore.shared.remove(forKeys: keys)
                    }
                    self.pendingHostAccessRequest = HostAccessAuthRequest(
                        displayName: hostAlias ?? address,
                        address: address,
                        action: .remoteDesktop(
                            hostAlias: hostAlias,
                            address: address,
                            httpPort: httpPort,
                            appTitle: appTitle,
                            width: resolvedWidth,
                            height: resolvedHeight,
                            fps: resolvedFPS,
                            enablePrivacyScreen: enablePrivacyScreen,
                            enableVirtualDisplay: enableVirtualDisplay,
                            virtualDisplayMode: virtualDisplayMode,
                            virtualDisplayPlacement: virtualDisplayPlacement,
                            startFullscreen: startFullscreen
                        )
                    )
                    return
                }
            }

            self.openAuthorizedMoonlightStream(
                hostAlias: hostAlias,
                address: address,
                httpPort: httpPort,
                appTitle: appTitle,
                width: resolvedWidth,
                height: resolvedHeight,
                fps: resolvedFPS,
                enablePrivacyScreen: enablePrivacyScreen,
                enableVirtualDisplay: enableVirtualDisplay,
                virtualDisplayMode: virtualDisplayMode,
                virtualDisplayPlacement: virtualDisplayPlacement,
                startFullscreen: startFullscreen,
                peerClientToken: savedToken,
                isEphemeralAuth: false
            )
        }
    }

    func confirmStreamConflictPrompt(_ prompt: StreamConflictPrompt) {
        pendingStreamConflictPrompt = nil
        openAuthorizedMoonlightStream(
            hostAlias: prompt.hostAlias,
            address: prompt.address,
            httpPort: prompt.httpPort,
            appTitle: prompt.appTitle,
            width: prompt.width,
            height: prompt.height,
            fps: prompt.fps,
            enablePrivacyScreen: prompt.enablePrivacyScreen,
            enableVirtualDisplay: prompt.enableVirtualDisplay,
            virtualDisplayMode: prompt.virtualDisplayMode,
            virtualDisplayPlacement: prompt.virtualDisplayPlacement,
            startFullscreen: prompt.startFullscreen,
            peerClientToken: prompt.peerClientToken,
            isEphemeralAuth: prompt.isEphemeralAuth,
            forceTakeover: true
        )
    }

    func openAuthorizedMoonlightStream(
        hostAlias: String?,
        address: String,
        httpPort: Int,
        appTitle: String,
        width: Int,
        height: Int,
        fps: Int,
        enablePrivacyScreen: Bool,
        enableVirtualDisplay: Bool = false,
        virtualDisplayMode: VirtualDisplayMode = .isolated,
        virtualDisplayPlacement: VirtualDisplayPlacement = .right,
        startFullscreen: Bool = false,
        peerClientToken: String,
        isEphemeralAuth: Bool,
        forceTakeover: Bool = false
    ) {
        let targetName = hostAlias ?? address
        if !forceTakeover {
            // 1. Check macOS single-window client limit (moonlight-common-c single process session)
            if let activeName = MoonlightStreamWindowController.shared.activeHostDisplayName,
               let activeAddr = MoonlightStreamWindowController.shared.activeAddress,
               activeAddr != address {
                pendingStreamConflictPrompt = StreamConflictPrompt(
                    kind: .localSingleSession(activeHostName: activeName),
                    targetDisplayName: targetName,
                    hostAlias: hostAlias,
                    address: address,
                    httpPort: httpPort,
                    appTitle: appTitle,
                    width: width,
                    height: height,
                    fps: fps,
                    enablePrivacyScreen: enablePrivacyScreen,
                    enableVirtualDisplay: enableVirtualDisplay,
                    virtualDisplayMode: virtualDisplayMode,
                    virtualDisplayPlacement: virtualDisplayPlacement,
                    startFullscreen: startFullscreen,
                    peerClientToken: peerClientToken,
                    isEphemeralAuth: isEphemeralAuth
                )
                return
            }

            // 2. Live check whether target host is already in an active remote session (single-controller guard)
            Task {
                let liveInfo = try? await SunshineClient.shared.fetchServerInfo(address: address, httpPort: httpPort)
                let cachedBusy = hostAlias.flatMap { self.snapshots[$0]?.sunshineBusy } ?? false
                let isBusy = (liveInfo?.currentGame ?? 0) != 0 || (liveInfo == nil && cachedBusy)
                if let alias = hostAlias, let liveInfo {
                    self.setHostSunshineBusy(alias, busy: liveInfo.currentGame != 0)
                }
                if isBusy && MoonlightStreamWindowController.shared.activeAddress != address {
                    self.pendingStreamConflictPrompt = StreamConflictPrompt(
                        kind: .remoteHostBusy,
                        targetDisplayName: targetName,
                        hostAlias: hostAlias,
                        address: address,
                        httpPort: httpPort,
                        appTitle: appTitle,
                        width: width,
                        height: height,
                        fps: fps,
                        enablePrivacyScreen: enablePrivacyScreen,
                        enableVirtualDisplay: enableVirtualDisplay,
                        virtualDisplayMode: virtualDisplayMode,
                        virtualDisplayPlacement: virtualDisplayPlacement,
                        startFullscreen: startFullscreen,
                        peerClientToken: peerClientToken,
                        isEphemeralAuth: isEphemeralAuth
                    )
                    return
                }
                self.openAuthorizedMoonlightStream(
                    hostAlias: hostAlias,
                    address: address,
                    httpPort: httpPort,
                    appTitle: appTitle,
                    width: width,
                    height: height,
                    fps: fps,
                    enablePrivacyScreen: enablePrivacyScreen,
                    enableVirtualDisplay: enableVirtualDisplay,
                    virtualDisplayMode: virtualDisplayMode,
                    virtualDisplayPlacement: virtualDisplayPlacement,
                    startFullscreen: startFullscreen,
                    peerClientToken: peerClientToken,
                    isEphemeralAuth: isEphemeralAuth,
                    forceTakeover: true
                )
            }
            return
        }

        if let alias = hostAlias {
            setHostSunshineBusy(alias, busy: true)
        }
        let resolvedPlatform: String = {
            if let alias = hostAlias, let snap = snapshots[alias] {
                if snap.platform != .unknown { return snap.platform.rawValue }
                if let os = snap.metrics?.osName, !os.isEmpty { return os }
            }
            return ""
        }()
        MoonlightStreamWindowController.shared.openStream(
            hostAlias: hostAlias,
            address: address,
            httpPort: httpPort,
            appTitle: appTitle,
            width: width,
            height: height,
            fps: fps,
            enablePrivacyScreen: enablePrivacyScreen,
            enableVirtualDisplay: enableVirtualDisplay,
            virtualDisplayMode: virtualDisplayMode,
            virtualDisplayPlacement: virtualDisplayPlacement,
            startFullscreen: startFullscreen,
            peerClientToken: peerClientToken,
            isEphemeralAuth: isEphemeralAuth,
            remotePlatform: resolvedPlatform,
            onStreamConfigChanged: { [weak self] newWidth, newHeight, newFPS in
                guard let self, !enableVirtualDisplay else { return }
                if let preset = StreamResolutionPreset(width: newWidth, height: newHeight),
                   preset != self.streamResolution {
                    self.streamResolution = preset
                }
                if let rate = StreamRefreshRate(rawValue: newFPS),
                   rate != self.streamRefreshRate {
                    self.streamRefreshRate = rate
                }
            },
            onStreamTerminated: { [weak self] in
                guard let self, let alias = hostAlias else { return }
                Task { @MainActor in
                    self.setHostSunshineBusy(alias, busy: false)
                }
            },
            onSessionClosed: { [weak self] in
                guard let self, let alias = hostAlias else { return }
                Task { @MainActor in
                    self.setHostSunshineBusy(alias, busy: false)
                    // Wait briefly so async HTTPS /cancel lands on the remote host before re-probing /serverinfo.
                    try? await Task.sleep(nanoseconds: 700_000_000)
                    self.refresh(alias: alias)
                }
            }
        )
    }

    func verifyHostAccessPassword(_ password: String, for request: HostAccessAuthRequest, remember: Bool = true) async -> String? {
        let meshToken = currentPeerFileAuthToken
        let clientId = accountSession.deviceId.isEmpty ? (Host.current().localizedName ?? "mac") : accountSession.deviceId
        let deviceName = accountSession.deviceName.isEmpty ? (Host.current().localizedName ?? "Mac") : accountSession.deviceName
        // Ensure local Moonlight client cert exists so host can pair ONLY this client upon password verification
        let pub = EmbeddedEasyTierManager.readPublicMoonlightIdentity() ?? SunshineClient.shared.ensurePublicIdentity()

        let resp = await PeerFileTransferClient.authorize(
            host: request.address,
            authToken: meshToken,
            password: password,
            clientId: clientId,
            deviceName: deviceName,
            uniqueId: pub?.uniqueId ?? "",
            certPem: pub?.certPem ?? "",
            remember: remember
        )
        guard resp.ok, let token = resp.client_token, !token.isEmpty else {
            return resp.error ?? AppLocalization.shared.t("访问密码错误", "Invalid access password")
        }

        if remember {
            RememberedHostAuthStore.shared.save(token: token, forKeys: [request.displayName, request.address])
        }

        pendingHostAccessRequest = nil
        switch request.action {
        case .remoteDesktop(let hostAlias, let address, let httpPort, let appTitle, let width, let height, let fps, let enablePrivacyScreen, let enableVirtualDisplay, let virtualDisplayMode, let virtualDisplayPlacement, let startFullscreen):
            if remember, let alias = hostAlias {
                RememberedHostAuthStore.shared.save(token: token, forKeys: [alias, address])
            }
            // Give remote Sunshine a brief moment if it just reloaded its paired certificate list
            if resp.sunshine_paired == true {
                try? await Task.sleep(nanoseconds: 350_000_000)
            }
            openAuthorizedMoonlightStream(
                hostAlias: hostAlias,
                address: address,
                httpPort: httpPort,
                appTitle: appTitle,
                width: width,
                height: height,
                fps: fps,
                enablePrivacyScreen: enablePrivacyScreen,
                enableVirtualDisplay: enableVirtualDisplay,
                virtualDisplayMode: virtualDisplayMode,
                virtualDisplayPlacement: virtualDisplayPlacement,
                startFullscreen: startFullscreen,
                peerClientToken: token,
                isEphemeralAuth: !remember
            )
        case .fileTransfer(let host, let remoteIP):
            if remember {
                RememberedHostAuthStore.shared.save(token: token, forKeys: [host.alias, remoteIP])
            }
            openAuthorizedFileTransfer(
                for: host,
                remoteIP: remoteIP,
                peerClientToken: token,
                isEphemeralAuth: !remember
            )
        }
        return nil
    }

    /// Unified Zero-Trust Pairing: verifies target host's local Pairing Code (Access Password)
    /// via PeerFS (:48025), automatically injects this Mac's Moonlight X.509 certificate,
    /// reloads target Sunshine, and saves remembered authorization + SunshineHostConfig.
    func pairWithAccessPassword(
        _ password: String,
        for host: SSHHost,
        address: String,
        httpPort: Int = 47989,
        remember: Bool = true
    ) async throws -> String {
        let trimmedPwd = password.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedPwd.isEmpty else {
            throw SunshineError.pairingFailed(AppLocalization.shared.t("请输入对方主机的配对码（本机访问密码）。", "Please enter the host pairing code."))
        }
        let meshToken = currentPeerFileAuthToken
        guard !meshToken.isEmpty else {
            throw SunshineError.pairingFailed(AppLocalization.shared.t("未登录组网账号，无法使用配对码通道，请先登录或展开下方备用方式。", "Not signed in to a mesh account; sign in or use fallback pairing below."))
        }

        let targetAddr = address.trimmingCharacters(in: .whitespacesAndNewlines)
        let clientId = accountSession.deviceId.isEmpty ? (Host.current().localizedName ?? "mac") : accountSession.deviceId
        let deviceName = accountSession.deviceName.isEmpty ? (Host.current().localizedName ?? "Mac") : accountSession.deviceName
        let pub = EmbeddedEasyTierManager.readPublicMoonlightIdentity() ?? SunshineClient.shared.ensurePublicIdentity()

        let resp = await PeerFileTransferClient.authorize(
            host: targetAddr,
            authToken: meshToken,
            password: trimmedPwd,
            clientId: clientId,
            deviceName: deviceName,
            uniqueId: pub?.uniqueId ?? "",
            certPem: pub?.certPem ?? "",
            remember: remember
        )
        guard resp.ok, let token = resp.client_token, !token.isEmpty else {
            throw SunshineError.pairingFailed(
                resp.error ?? AppLocalization.shared.t(
                    "配对码错误，或对方主机未开启配对服务（:48025）。",
                    "Invalid pairing code, or host peer service (:48025) unreachable."
                )
            )
        }

        if remember {
            RememberedHostAuthStore.shared.save(token: token, forKeys: [host.alias, targetAddr])
        }
        let cfg = SunshineHostConfig(
            hostAlias: host.alias,
            address: targetAddr,
            httpPort: httpPort,
            httpsPort: max(1, httpPort - 5),
            serverName: host.alias
        )
        saveSunshineHostConfig(cfg)
        if resp.sunshine_paired == true {
            try? await Task.sleep(nanoseconds: 550_000_000)
        }
        refresh(alias: host.alias)
        return AppLocalization.shared.t("配对成功！\(host.alias) 已完成证书授权并就绪。", "Paired with \(host.alias) successfully.")
    }
}
