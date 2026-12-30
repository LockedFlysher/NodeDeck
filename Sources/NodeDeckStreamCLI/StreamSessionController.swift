import AppKit
import AVFoundation
import CMoonlightCommon
import Foundation

// MARK: - Standalone Stream Session Controller

@MainActor
final class StreamSession: ObservableObject {
    enum ConnectionState: Equatable {
        case connecting(String)
        case streaming
        case disconnected(String)
    }

    let config: StreamCLIConfig
    let texturePipe: StreamTexturePipeClient?
    let pipeline: StreamMediaPipeline
    var displayLayer: AVSampleBufferDisplayLayer { pipeline.displayLayer }

    @Published var state: ConnectionState
    @Published var stats: StreamPerformanceStats
    @Published var swapCmdToCtrl: Bool
    @Published var relativeMouseEnabled: Bool = false
    @Published var fillScreen: Bool {
        didSet { pipeline.setFillScreen(fillScreen) }
    }
    @Published var isAudioMuted: Bool = false {
        didSet { pipeline.setAudioMuted(isAudioMuted) }
    }
    @Published var isPrivacyScreenEnabled: Bool = false
    @Published var isTogglingPrivacyScreen: Bool = false
    @Published var privacyStatusMessage: String? = nil
    @Published var clipboardAutoSync: Bool = true {
        didSet { updateClipboardSyncTask() }
    }
    @Published var clipboardStatusMessage: String? = nil
    @Published var streamNoticeMessage: String? = nil

    var onWindowTitleUpdate: ((String) -> Void)?
    var onRequestAppExit: ((Int32) -> Void)?

    private var activeGeneration: UInt64 = 0
    private var hasShutDown = false
    private var hasReceivedFirstFrame = false
    private var connectTask: Task<Void, Never>?
    private var statsTask: Task<Void, Never>?
    private var routePollTask: Task<Void, Never>?
    private var clipboardPollTask: Task<Void, Never>?
    private var noticeDismissTask: Task<Void, Never>?

    private var lastSyncedChangeCount: Int = NSPasteboard.general.changeCount
    private var lastSyncedHash: String = ""
    private var lastRemoteHash: String = ""
    private var hasInitializedRemoteClipboardBaseline = false
    private var isClipboardSyncInFlight = false
    private var peerClipboardUnavailableUntil: Date = .distantPast

    var lang: StreamLanguage { config.language }
    var streamTitle: String {
        if config.secondaryDisplay {
            return lang.t("\(config.displayName) · 无线副屏", "\(config.displayName) · Side Display")
        }
        return config.displayName
    }
    var canUsePeerAPI: Bool { config.hasPeerAPI }

    init(config: StreamCLIConfig, texturePipe: StreamTexturePipeClient? = nil) {
        self.config = config
        self.texturePipe = texturePipe
        self.pipeline = StreamMediaPipeline(texturePipe: texturePipe, hwaccel: config.hwaccel)
        self.swapCmdToCtrl = config.defaultSwapCmdToCtrl
        self.fillScreen = config.fillScreen

        let initialRoutePair: (String, StreamTransportKind)
        if let explicitRoute = config.initialRoute, !explicitRoute.isEmpty {
            initialRoutePair = (explicitRoute, StreamTransportKind.classify(label: explicitRoute))
        } else {
            initialRoutePair = StreamTransportKind.defaultRoute(for: config.host)
        }

        self.stats = StreamPerformanceStats(
            codec: "Connecting…",
            resolution: "\(config.width)×\(config.height)",
            videoAspectRatio: Double(config.width) / Double(max(1, config.height)),
            fps: 0,
            bitrateMbps: 0,
            hostLatencyMs: 0,
            networkRttMs: 0,
            networkJitterMs: 0,
            transportRoute: initialRoutePair.0,
            transportKind: initialRoutePair.1,
            rendererStatus: "Connecting"
        )
        self.state = .connecting(
            config.language.t(
                "正在连接 \(config.displayName) (\(config.width)×\(config.height) @ \(config.fps)Hz)…",
                "Connecting to \(config.displayName) (\(config.width)×\(config.height) @ \(config.fps)Hz)…"
            )
        )

        pipeline.setFillScreen(config.fillScreen)
        texturePipe?.onMuteChanged = { [weak self] muted in
            Task { @MainActor [weak self] in
                self?.isAudioMuted = muted
            }
        }
        texturePipe?.onCtrlAltDel = { [weak self] in
            Task { @MainActor [weak self] in
                self?.sendCtrlAltDel()
            }
        }
        pipeline.onFirstFrameDecoded = { [weak self] w, h in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.hasReceivedFirstFrame = true
                if self.state != .streaming {
                    self.state = .streaming
                }
                self.stats.resolution = "\(w)×\(h)"
                if w > 0 && h > 0 {
                    self.stats.videoAspectRatio = Double(w) / Double(h)
                }
                self.pushLiveWindowTitle()
            }
        }
    }

    func start() {
        let gen = LimelightLifecycle.shared.nextGeneration()
        activeGeneration = gen
        hasShutDown = false
        hasReceivedFirstFrame = false

        startRouteFilePolling()

        let cfg = self.config
        let pipelineRef = self.pipeline

        connectTask = Task { [weak self] in
            guard let self else { return }
            let rc = await LimelightLifecycle.shared.startConnection(
                generation: gen,
                beforeStart: { [weak self] in
                    ActiveStreamBridge.shared.lock.withLock {
                        ActiveStreamBridge.shared.session = self
                        ActiveStreamBridge.shared.pipeline = pipelineRef
                        ActiveStreamBridge.shared.generation = gen
                    }
                },
                startBlock: {
                    Self.invokeLiStartConnection(config: cfg)
                }
            )

            guard !Task.isCancelled, LimelightLifecycle.shared.isCurrent(generation: gen), !self.hasShutDown else {
                return
            }

            guard let rc else { return }
            if rc != 0 {
                StreamStdout.writeLine("LiStartConnection failed: \(rc)")
                let report = StreamExitReport.remoteTermination(code: rc)
                self.state = .disconnected(cfg.language == .en ? report.messageEn : report.messageZh)
                self.shutdown(remoteTerminated: true, errorCode: rc, exitCode: 3)
                return
            }

            self.state = .streaming
            GamepadManager.shared.start()
            self.pushLiveWindowTitle()
            self.startStatsPolling()
            self.updateClipboardSyncTask()

            if self.swapCmdToCtrl {
                self.showNotice(
                    self.lang.t(
                        "⌘ → Ctrl 已开启（⌘C/V 直接复制粘贴 · ⌃⌥⇧K 切换）",
                        "⌘ → Ctrl ON (keep ⌃ as Ctrl · ⌃⌥⇧K to toggle)"
                    ),
                    autoDismissSeconds: 3.5
                )
            }
        }
    }

    private nonisolated static func invokeLiStartConnection(config: StreamCLIConfig) -> Int32 {
        var serverInfo = SERVER_INFORMATION()
        LiInitializeServerInformation(&serverInfo)

        var streamConfig = STREAM_CONFIGURATION()
        LiInitializeStreamConfiguration(&streamConfig)
        streamConfig.width = Int32(config.width)
        streamConfig.height = Int32(config.height)
        streamConfig.fps = Int32(config.fps)
        streamConfig.clientRefreshRateX100 = Int32(config.fps * 100)
        streamConfig.bitrate = Int32(config.bitrateKbps)
        if config.isMeshAddress {
            // EasyTier TUN MTU is 1360; cap RTP payload to 1024 to prevent UDP IP fragmentation
            streamConfig.packetSize = 1024
            streamConfig.streamingRemotely = STREAM_CFG_REMOTE
        } else {
            streamConfig.packetSize = 1392
            streamConfig.streamingRemotely = STREAM_CFG_AUTO
        }
        streamConfig.audioConfiguration = 0x000302CA // AUDIO_CONFIGURATION_STEREO
        streamConfig.supportedVideoFormats = config.codec.limelightSupportedFormats
        streamConfig.colorSpace = COLORSPACE_REC_709
        streamConfig.colorRange = COLOR_RANGE_LIMITED

        withUnsafeMutableBytes(of: &streamConfig.remoteInputAesKey) { dst in
            config.rikeyData.withUnsafeBytes { src in
                let count = min(dst.count, src.count)
                if let base = src.baseAddress {
                    dst.copyMemory(from: UnsafeRawBufferPointer(start: base, count: count))
                }
            }
        }

        var bigKeyId = config.rikeyId.bigEndian
        withUnsafeMutableBytes(of: &streamConfig.remoteInputAesIv) { dst in
            withUnsafeBytes(of: &bigKeyId) { src in
                if let base = src.baseAddress {
                    dst.copyMemory(from: UnsafeRawBufferPointer(start: base, count: 4))
                }
            }
        }

        var drCallbacks = DECODER_RENDERER_CALLBACKS()
        LiInitializeVideoCallbacks(&drCallbacks)
        drCallbacks.setup = cliVideoSetup
        drCallbacks.cleanup = cliVideoCleanup
        drCallbacks.submitDecodeUnit = cliSubmitDecodeUnit
        drCallbacks.capabilities = Int32(CAPABILITY_DIRECT_SUBMIT)

        var arCallbacks = AUDIO_RENDERER_CALLBACKS()
        LiInitializeAudioCallbacks(&arCallbacks)
        arCallbacks.`init` = cliAudioInit
        arCallbacks.cleanup = cliAudioCleanup
        arCallbacks.decodeAndPlaySample = cliAudioDecodeAndPlay
        arCallbacks.capabilities = Int32(CAPABILITY_DIRECT_SUBMIT)

        var clCallbacks = CONNECTION_LISTENER_CALLBACKS()
        LiInitializeConnectionCallbacks(&clCallbacks)
        clCallbacks.stageStarting = cliStageStarting
        clCallbacks.stageFailed = cliStageFailed
        clCallbacks.connectionStarted = cliConnectionStarted
        clCallbacks.connectionTerminated = cliConnectionTerminated

        return config.host.withCString { addrCStr in
            config.appVersion.withCString { appVerCStr in
                config.gfeVersion.withCString { gfeVerCStr in
                    config.rtspURL.withCString { rtspCStr in
                        serverInfo.address = addrCStr
                        serverInfo.serverInfoAppVersion = appVerCStr
                        serverInfo.serverInfoGfeVersion = gfeVerCStr
                        serverInfo.rtspSessionUrl = rtspCStr
                        serverInfo.serverCodecModeSupport = Int32(bitPattern: config.serverCodecModeSupport)

                        return LiStartConnection(
                            &serverInfo,
                            &streamConfig,
                            &clCallbacks,
                            &drCallbacks,
                            &arCallbacks,
                            nil,
                            0,
                            nil,
                            0
                        )
                    }
                }
            }
        }
    }

    // MARK: - Limelight Callback Handlers

    func updateConnectingStage(_ stageName: String) {
        guard !hasShutDown else { return }
        state = .connecting(
            lang.t("正在建立通道：\(stageName)…", "Connecting: \(stageName)…")
        )
    }

    func handleStageFailed(stageName: String, errorCode: Int32) {
        guard !hasShutDown else { return }
        state = .disconnected(
            lang.t("\(stageName) 失败（错误码 \(errorCode)）", "\(stageName) failed (error \(errorCode))")
        )
    }

    func handleConnectionStarted() {
        guard !hasShutDown else { return }
        state = .streaming
        pushLiveWindowTitle()
    }

    func handleRemoteTermination(errorCode: Int32) {
        guard !hasShutDown else { return }
        let (zh, en) = StreamExitReport.explainTerminationReason(errorCode: errorCode)
        state = .disconnected(lang.t(zh, en))
        shutdown(remoteTerminated: true, errorCode: errorCode, exitCode: 0)
    }

    // MARK: - Periodic Telemetry (500ms Texture-Pipe + 1s Stdout STATS) & Stall Recovery

    private func startStatsPolling() {
        statsTask?.cancel()
        let isTexturePipe = (texturePipe != nil)
        let tickNs: UInt64 = isTexturePipe ? 500_000_000 : 1_000_000_000

        statsTask = Task { [weak self] in
            var zeroInitialSecs = 0
            var activeStallSecs = 0
            var halfTickCount = 0
            var accumFrames1s = 0
            var accumSubmitted1s = 0

            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: tickNs)
                guard !Task.isCancelled, let self, !self.hasShutDown else { break }

                let sample = self.pipeline.sampleIntervalStats()

                if let pipe = self.texturePipe {
                    let telemetry = TextureTelemetryPayload(
                        fps: (sample.fpsDouble * 10.0).rounded() / 10.0,
                        rttMs: Double(sample.rttMs),
                        decodeMs: (sample.decodeMs * 100.0).rounded() / 100.0,
                        bitrateMbps: (sample.bitrateMbps * 100.0).rounded() / 100.0,
                        codec: sample.shortCodec,
                        width: sample.width,
                        height: sample.height,
                        dropped: sample.droppedFrames
                    )
                    pipe.enqueueTelemetry(telemetry)

                    accumFrames1s += sample.framesInInterval
                    accumSubmitted1s += sample.submittedInInterval
                    halfTickCount += 1
                    if halfTickCount < 2 {
                        continue
                    }
                    halfTickCount = 0
                } else {
                    accumFrames1s = sample.framesInInterval
                    accumSubmitted1s = sample.submittedInInterval
                }

                let framesThisSec = accumFrames1s
                let submittedThisSec = accumSubmitted1s
                accumFrames1s = 0
                accumSubmitted1s = 0

                StreamStdout.writeLine(
                    String(
                        format: "STATS fps=%d mbps=%.1f rtt=%d backend=VideoToolbox frames=%d submitted=%d",
                        isTexturePipe ? framesThisSec : sample.fps,
                        sample.bitrateMbps,
                        sample.rttMs,
                        framesThisSec,
                        submittedThisSec
                    )
                )

                var updated = self.stats
                updated.codec = sample.codec
                updated.resolution = sample.resolution
                updated.videoAspectRatio = sample.aspectRatio
                updated.fps = isTexturePipe ? framesThisSec : sample.fps
                updated.bitrateMbps = sample.bitrateMbps
                updated.hostLatencyMs = sample.hostLatencyMs
                updated.networkRttMs = sample.rttMs
                updated.networkJitterMs = sample.jitterMs
                updated.rendererStatus = sample.rendererStatus
                self.stats = updated
                self.pushLiveWindowTitle()

                if sample.totalDecodedFrames == 0 {
                    zeroInitialSecs += 1
                    if zeroInitialSecs == 3 || zeroInitialSecs == 6 || zeroInitialSecs == 9 {
                        StreamStdout.writeLine("[nodedeck-stream] No initial frame after \(zeroInitialSecs)s, requesting IDR keyframe")
                        LiRequestIdrFrame()
                    } else if zeroInitialSecs >= 12 {
                        StreamStdout.writeLine("[nodedeck-stream] Stream terminated by remote/network (code -100)")
                        self.shutdown(remoteTerminated: true, errorCode: -100, exitCode: 0)
                        break
                    }
                } else {
                    zeroInitialSecs = 0
                    if framesThisSec == 0 {
                        activeStallSecs += 1
                        if activeStallSecs == 2 || activeStallSecs == 4 || activeStallSecs == 7
                            || (activeStallSecs > 7 && (activeStallSecs - 7) % 3 == 0)
                        {
                            LiRequestIdrFrame()
                        }
                    } else {
                        activeStallSecs = 0
                    }
                }
            }
        }
    }

    // MARK: - Live Route Badge Polling (--route-file every 2s)

    private func startRouteFilePolling() {
        routePollTask?.cancel()
        guard let routeFilePath = config.routeFile, !routeFilePath.isEmpty else { return }

        routePollTask = Task { [weak self] in
            while !Task.isCancelled {
                let badge = await Task.detached(priority: .utility) { () -> String? in
                    guard let content = try? String(contentsOfFile: routeFilePath, encoding: .utf8) else {
                        return nil
                    }
                    let firstLine = content.split(whereSeparator: \.isNewline).first.map(String.init) ?? content
                    let trimmed = firstLine.trimmingCharacters(in: .whitespacesAndNewlines)
                    return trimmed.isEmpty ? nil : trimmed
                }.value

                guard !Task.isCancelled, let self, !self.hasShutDown else { break }
                if let badge, badge != self.stats.transportRoute {
                    self.stats.transportRoute = badge
                    self.stats.transportKind = StreamTransportKind.classify(label: badge)
                    self.pushLiveWindowTitle()
                }
                try? await Task.sleep(nanoseconds: 2_000_000_000)
            }
        }
    }

    private func pushLiveWindowTitle() {
        let base = config.initialWindowTitle
        guard state == .streaming else {
            onWindowTitleUpdate?(base)
            return
        }
        var parts: [String] = [base]
        if !stats.transportRoute.isEmpty {
            parts.append(stats.transportRoute)
        }
        parts.append("\(stats.fps)/\(config.fps) fps")
        parts.append(String(format: "%.1f Mbps", stats.bitrateMbps))
        if stats.networkRttMs > 0 {
            parts.append("\(stats.networkRttMs)ms")
        }
        if !stats.resolution.isEmpty {
            let shortCodec = stats.codec.replacingOccurrences(of: " (VideoToolbox)", with: "")
            parts.append("\(stats.resolution) \(shortCodec)")
        }
        onWindowTitleUpdate?(parts.joined(separator: " · "))
    }

    // MARK: - HUD Actions

    func showNotice(_ message: String, autoDismissSeconds: Double = 3.5) {
        noticeDismissTask?.cancel()
        streamNoticeMessage = message
        noticeDismissTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(autoDismissSeconds * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.streamNoticeMessage = nil
        }
    }

    func releaseMouseAndKeys() {
        relativeMouseEnabled = false
        LimelightLifecycle.shared.releaseAllRemoteModifiers()
        showNotice(
            lang.t("已释放鼠标与全部按键状态", "Released mouse lock & all held keys"),
            autoDismissSeconds: 2.0
        )
    }

    func sendCtrlAltDel() {
        let mods = Int8(MODIFIER_CTRL | MODIFIER_ALT)
        LimelightLifecycle.shared.sendInput {
            LiSendKeyboardEvent(0x2E, Int8(KEY_ACTION_DOWN), mods)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            LimelightLifecycle.shared.sendInput {
                LiSendKeyboardEvent(0x2E, Int8(KEY_ACTION_UP), mods)
            }
        }
    }

    func togglePrivacyScreen() {
        guard let peerHost = config.resolvedPeerHost,
              let peerToken = config.peerToken,
              !peerToken.isEmpty,
              !isTogglingPrivacyScreen
        else { return }

        let targetEnabled = !isPrivacyScreenEnabled
        isTogglingPrivacyScreen = true
        let port = config.peerPort
        let clientTok = config.peerClientToken

        Task { [weak self] in
            guard let self else { return }
            defer { self.isTogglingPrivacyScreen = false }
            do {
                let res = try await StreamPeerClient.setPrivacyScreen(
                    host: peerHost,
                    port: port,
                    authToken: peerToken,
                    clientToken: clientTok,
                    enabled: targetEnabled
                )
                self.isPrivacyScreenEnabled = res.privacyActive
                self.privacyStatusMessage = res.message.isEmpty ? nil : res.message
            } catch {
                self.privacyStatusMessage = self.lang.t(
                    "隐私屏通信失败：\(error.localizedDescription)",
                    "Privacy screen error: \(error.localizedDescription)"
                )
            }
        }
    }

    // MARK: - Optional PeerFS Seamless Clipboard Sync

    func handleWindowDidBecomeKey() {
        guard canUsePeerAPI, clipboardAutoSync, state == .streaming else { return }
        Task { await syncMacClipboardIfChanged(forceIfUnsynced: true) }
    }

    func handleWindowDidResignKey() {
        guard canUsePeerAPI, clipboardAutoSync, state == .streaming else { return }
        Task { await syncRemoteClipboardIfChanged() }
    }

    private func updateClipboardSyncTask() {
        clipboardPollTask?.cancel()
        clipboardPollTask = nil
        hasInitializedRemoteClipboardBaseline = false
        lastRemoteHash = ""
        lastSyncedHash = ""
        peerClipboardUnavailableUntil = .distantPast

        guard canUsePeerAPI, clipboardAutoSync else {
            clipboardStatusMessage = nil
            return
        }
        lastSyncedChangeCount = NSPasteboard.general.changeCount
        clipboardStatusMessage = lang.t("已开启 · 双向无感同步", "Active · Seamless bidirectional sync")

        clipboardPollTask = Task { [weak self] in
            guard let self else { return }
            if self.state == .streaming {
                await self.syncMacClipboardIfChanged(forceIfUnsynced: true)
            }
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 450_000_000)
                guard !Task.isCancelled, !self.hasShutDown, self.state == .streaming, self.clipboardAutoSync else {
                    continue
                }
                await self.syncMacClipboardIfChanged()
                guard !Task.isCancelled, !self.hasShutDown, self.state == .streaming, self.clipboardAutoSync else {
                    continue
                }
                await self.syncRemoteClipboardIfChanged()
            }
        }
    }

    private func syncMacClipboardIfChanged(forceIfUnsynced: Bool = false) async {
        guard !isClipboardSyncInFlight,
              Date() >= peerClipboardUnavailableUntil,
              let peerHost = config.resolvedPeerHost,
              let peerToken = config.peerToken
        else { return }

        let count = NSPasteboard.general.changeCount
        guard forceIfUnsynced || count != lastSyncedChangeCount else { return }
        lastSyncedChangeCount = count

        guard let text = NSPasteboard.general.string(forType: .string),
              !text.isEmpty,
              text.utf8.count <= StreamPeerClient.maxClipboardBytes
        else { return }

        let hash = StreamPeerClient.clipboardHash(text)
        guard hash != lastSyncedHash else { return }

        isClipboardSyncInFlight = true
        defer { isClipboardSyncInFlight = false }
        do {
            let remoteHash = try await StreamPeerClient.setClipboard(
                host: peerHost,
                port: config.peerPort,
                authToken: peerToken,
                clientToken: config.peerClientToken,
                text: text
            )
            lastSyncedHash = hash
            lastRemoteHash = remoteHash.isEmpty ? hash : remoteHash
            hasInitializedRemoteClipboardBaseline = true
            clipboardStatusMessage = lang.t("已同步到远端 (\(text.count) 字)", "Synced to host (\(text.count) chars)")
        } catch {
            peerClipboardUnavailableUntil = Date().addingTimeInterval(30)
        }
    }

    private func syncRemoteClipboardIfChanged() async {
        guard !isClipboardSyncInFlight,
              Date() >= peerClipboardUnavailableUntil,
              let peerHost = config.resolvedPeerHost,
              let peerToken = config.peerToken
        else { return }

        isClipboardSyncInFlight = true
        defer { isClipboardSyncInFlight = false }
        do {
            let since = hasInitializedRemoteClipboardBaseline ? (lastRemoteHash.isEmpty ? nil : lastRemoteHash) : nil
            let resp = try await StreamPeerClient.getClipboard(
                host: peerHost,
                port: config.peerPort,
                authToken: peerToken,
                clientToken: config.peerClientToken,
                sinceHash: since
            )
            if resp.empty {
                hasInitializedRemoteClipboardBaseline = true
                lastRemoteHash = ""
                return
            }
            if !hasInitializedRemoteClipboardBaseline {
                hasInitializedRemoteClipboardBaseline = true
                lastRemoteHash = resp.hash
                return
            }
            guard resp.changed, let remoteText = resp.text, !remoteText.isEmpty else {
                if !resp.hash.isEmpty { lastRemoteHash = resp.hash }
                return
            }
            let hash = resp.hash.isEmpty ? StreamPeerClient.clipboardHash(remoteText) : resp.hash
            guard hash != lastRemoteHash, hash != lastSyncedHash else {
                lastRemoteHash = hash
                return
            }
            guard remoteText.utf8.count <= StreamPeerClient.maxClipboardBytes else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(remoteText, forType: .string)
            lastSyncedChangeCount = NSPasteboard.general.changeCount
            lastSyncedHash = hash
            lastRemoteHash = hash
            clipboardStatusMessage = lang.t("已同步到本机 (\(remoteText.count) 字)", "Synced to Mac (\(remoteText.count) chars)")
        } catch {
            peerClipboardUnavailableUntil = Date().addingTimeInterval(30)
        }
    }

    // MARK: - Clean Idempotent Shutdown

    func shutdown(remoteTerminated: Bool, errorCode: Int32, exitCode: Int32 = 0) {
        guard !hasShutDown else { return }
        hasShutDown = true

        _ = LimelightLifecycle.shared.nextGeneration()
        connectTask?.cancel()
        connectTask = nil
        statsTask?.cancel()
        statsTask = nil
        routePollTask?.cancel()
        routePollTask = nil
        clipboardPollTask?.cancel()
        clipboardPollTask = nil
        noticeDismissTask?.cancel()
        noticeDismissTask = nil

        relativeMouseEnabled = false
        CGAssociateMouseAndMouseCursorPosition(boolean_t(1))

        ActiveStreamBridge.shared.lock.withLock {
            if ActiveStreamBridge.shared.session === self {
                ActiveStreamBridge.shared.session = nil
                ActiveStreamBridge.shared.pipeline = nil
            }
        }

        // Write --exit-file JSON BEFORE terminating so parent process always reads it reliably
        if let exitPath = config.exitFile, !exitPath.isEmpty {
            let report: StreamExitReport = remoteTerminated
                ? .remoteTermination(code: errorCode)
                : .userDisconnect()
            try? report.write(toPath: exitPath)
        }

        // Close headless texture pipe before stopping Limelight so Flutter observes clean disconnect promptly
        texturePipe?.close()

        // Release all held remote modifiers & cleanly stop Limelight C threads
        LimelightLifecycle.shared.stopConnectionSync(timeoutSeconds: 2.0)
        pipeline.cleanupAudio()
        pipeline.resetVideoState()

        onRequestAppExit?(exitCode)
    }
}
