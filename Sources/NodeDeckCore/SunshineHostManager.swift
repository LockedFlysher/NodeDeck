import ApplicationServices
import CoreGraphics
import Darwin
import Foundation

public enum SunshineHostState: String, Equatable, Sendable {
    case notInstalled
    case stopped
    case running
}

public struct LocalHostPermissionStatus: Equatable, Sendable {
    public let screenRecording: Bool
    public let accessibility: Bool
    public let sshRemoteLogin: Bool
    public let lastLogHint: String?

    public init(
        screenRecording: Bool = false,
        accessibility: Bool = false,
        sshRemoteLogin: Bool = false,
        lastLogHint: String? = nil
    ) {
        self.screenRecording = screenRecording
        self.accessibility = accessibility
        self.sshRemoteLogin = sshRemoteLogin
        self.lastLogHint = lastLogHint
    }
}

public final class SunshineHostManager: @unchecked Sendable {
    public static let shared = SunshineHostManager()

    private static let autoStartKey = "nodedeck.localHost.autoStartEnabled"

    private let lock = NSLock()
    private var managedProcess: Process?
    private var caffeinateProcess: Process?
    private var pendingCertReloadAfterStream = false
    private var deferredReloadWatcherActive = false
    private var lastHostStartedAt: Date? = nil

    private init() {}

    public static var isAutoStartEnabled: Bool {
        get { UserDefaults.standard.bool(forKey: autoStartKey) }
        set { UserDefaults.standard.set(newValue, forKey: autoStartKey) }
    }

    public static var bundledBinaryPath: String {
        Bundle.main.bundleURL
            .appendingPathComponent("Contents/MacOS/nodedeck-host")
            .path
    }

    public static var legacyBundledAppBinaryPath: String {
        Bundle.main.bundleURL
            .appendingPathComponent("Contents/Helpers/nodedeck-host")
            .path
    }

    public static var hostConfigDirectoryURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/NodeDeck/host", isDirectory: true)
    }

    public static var hostConfigFileURL: URL {
        hostConfigDirectoryURL.appendingPathComponent("host.conf")
    }

    public static var hostLogFileURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/nodedeck-host.log")
    }

    public static var candidateBinaries: [String] {
        [
            bundledBinaryPath,
            legacyBundledAppBinaryPath,
            Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/sunshine").path,
            "/opt/nodedeck/host/bin/nodedeck-host",
            "/opt/homebrew/bin/sunshine",
            "/usr/local/bin/sunshine",
            "/usr/bin/sunshine"
        ]
    }

    public static func findBinary() -> String? {
        candidateBinaries.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    public static func checkPermissions() -> LocalHostPermissionStatus {
        let screenOk = CGPreflightScreenCaptureAccess()
        let axOk = AXIsProcessTrusted()
        let sshOk = isLocalPortOpen(22)
        var logHint: String? = nil
        if let logData = try? Data(contentsOf: hostLogFileURL),
           let logStr = String(data: logData.suffix(8192), encoding: .utf8) {
            if logStr.contains("Found H.264 encoder") || logStr.contains("Found HEVC encoder") {
                logHint = nil
            } else if logStr.contains("No screen capture permission") || logStr.contains("TCC") {
                logHint = "TCC_DENIED"
            } else if logStr.contains("Unable to find display or encoder") {
                logHint = "ENCODER_FAILED"
            }
        }
        return LocalHostPermissionStatus(
            screenRecording: screenOk,
            accessibility: axOk,
            sshRemoteLogin: sshOk,
            lastLogHint: logHint
        )
    }

    @discardableResult
    public static func requestScreenRecordingPermission() -> Bool {
        CGRequestScreenCaptureAccess()
    }

    public static func requestAccessibilityPermission() {
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(opts)
    }

    public static func isLocalPortOpen(_ port: UInt16) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        return rc == 0
    }

    private static func unloadLegacyLaunchAgentIfPresent() {
        let plist = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/io.nodedeck.host.plist")
        if FileManager.default.fileExists(atPath: plist.path) {
            _ = ProcessRunner.run(
                executable: "/bin/launchctl",
                arguments: ["bootout", "gui/\(getuid())", plist.path],
                timeout: 3
            )
            try? FileManager.default.removeItem(at: plist)
        }
    }

    public func currentState() -> SunshineHostState {
        guard Self.findBinary() != nil else { return .notInstalled }
        let isManagedRunning = lock.withLock { managedProcess?.isRunning == true }
        if isManagedRunning { return .running }

        let pgrep = ProcessRunner.run(
            executable: "/usr/bin/pgrep",
            arguments: ["-f", "NodeDeckHost\\.app/Contents/MacOS/nodedeck-host|(^|/)nodedeck-host($| )|(^|/)sunshine($| )"],
            timeout: 2
        )
        return pgrep.status == 0 ? .running : .stopped
    }

    private static func ensureDefaultConfig() throws -> URL {
        let dir = hostConfigDirectoryURL
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let appsURL = dir.appendingPathComponent("apps.json")
        if !FileManager.default.fileExists(atPath: appsURL.path) {
            let appsJSON = """
            {
              "env": {},
              "apps": [
                {
                  "name": "Desktop",
                  "image-path": "desktop.png"
                }
              ]
            }
            """
            try appsJSON.write(to: appsURL, atomically: true, encoding: .utf8)
        }

        let confURL = hostConfigFileURL
        if !FileManager.default.fileExists(atPath: confURL.path) {
            let statePath = dir.appendingPathComponent("host_state.json").path
            let credsPath = dir.appendingPathComponent("credentials.json").path
            let pkeyPath = dir.appendingPathComponent("host.key").path
            let certPath = dir.appendingPathComponent("host.cert").path
            let hostName = Host.current().localizedName ?? ProcessInfo.processInfo.hostName
            let content = """
            # Managed by NodeDeck Built-in Host
            sunshine_name = \(hostName)
            port = 47989
            file_apps = \(appsURL.path)
            file_state = \(statePath)
            credentials_file = \(credsPath)
            pkey = \(pkeyPath)
            cert = \(certPath)
            """
            try content.write(to: confURL, atomically: true, encoding: .utf8)
        }
        return confURL
    }

    @discardableResult
    public func startHost() throws -> Int32 {
        guard let bin = Self.findBinary() else {
            throw SunshineError.launchFailed("Built-in host binary is missing. Run scripts/build-host-macos.sh and rebuild NodeDeck.")
        }
        Self.unloadLegacyLaunchAgentIfPresent()
        if currentState() == .running {
            let isManaged = lock.withLock { managedProcess?.isRunning == true }
            if isManaged {
                return lock.withLock { managedProcess?.processIdentifier ?? 0 }
            }
            // Replace unmanaged/legacy host process so TCC attributes cleanly to NodeDeck.app
            stopHost()
            usleep(350_000)
        }

        let confURL = try Self.ensureDefaultConfig()
        let logURL = Self.hostLogFileURL
        try? FileManager.default.createDirectory(at: logURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? Data().write(to: logURL)
        let logHandle = try? FileHandle(forWritingTo: logURL)
        _ = try? logHandle?.seekToEnd()

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: bin)
        proc.arguments = [confURL.path]
        proc.currentDirectoryURL = Self.hostConfigDirectoryURL
        proc.standardOutput = logHandle ?? FileHandle.nullDevice
        proc.standardError = logHandle ?? FileHandle.nullDevice
        proc.standardInput = FileHandle.nullDevice
        proc.terminationHandler = { [weak self] exited in
            guard let self else { return }
            let shouldRespawn: Bool = self.lock.withLock {
                if self.managedProcess === exited {
                    self.managedProcess = nil
                    return Self.isAutoStartEnabled
                }
                return false
            }
            if shouldRespawn {
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.5) {
                    if Self.isAutoStartEnabled && self.currentState() == .stopped {
                        _ = try? self.startHost()
                    }
                }
            }
        }

        try proc.run()
        Self.isAutoStartEnabled = true
        lock.withLock {
            managedProcess = proc
            lastHostStartedAt = Date()
        }
        return proc.processIdentifier
    }

    /// Wakes the macOS display (promoting Dark Wake to Full Wake) and keeps system/display/disk awake briefly.
    /// Replaces any prior tracked caffeinate process so periodic calls never accumulate child processes.
    public func wakeDisplayAndPreventSleep(seconds: Int = 30) {
        let clamped = max(3, min(seconds, 120))
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/caffeinate")
        proc.arguments = ["-u", "-d", "-i", "-m", "-t", String(clamped)]
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        let previous: Process? = lock.withLock {
            let prev = caffeinateProcess
            caffeinateProcess = proc
            return prev
        }
        if let previous, previous.isRunning {
            previous.terminate()
        }
        try? proc.run()
    }

    /// Waits until local `nodedeck-host` TCP port is actually accepting connections (bounded by `timeoutSeconds`).
    public func waitUntilListening(port: UInt16 = 47989, timeoutSeconds: Double = 16.0) async -> Bool {
        let deadline = Date().addingTimeInterval(max(0.5, timeoutSeconds))
        while Date() < deadline {
            if Self.isLocalPortOpen(port) {
                return true
            }
            try? await Task.sleep(nanoseconds: 300_000_000)
        }
        return Self.isLocalPortOpen(port)
    }

    /// Parses Sunshine `/serverinfo` XML to determine whether a live stream session is truly active.
    /// Requires `<currentgame>` non-zero AND `<state>` ending with `_SERVER_BUSY` when `<state>` is present,
    /// avoiding false positives when Sunshine reports `SUNSHINE_SERVER_FREE` with a stale `<currentgame>`.
    public static func isServerInfoStreamBusy(_ xml: String) -> Bool {
        var currentGame: String = ""
        if let r1 = xml.range(of: "<currentgame>"),
           let r2 = xml.range(of: "</currentgame>", range: r1.upperBound..<xml.endIndex) {
            currentGame = xml[r1.upperBound..<r2.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !currentGame.isEmpty && currentGame != "0" else {
            return false
        }
        if let s1 = xml.range(of: "<state>"),
           let s2 = xml.range(of: "</state>", range: s1.upperBound..<xml.endIndex) {
            let state = xml[s1.upperBound..<s2.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
            if !state.isEmpty {
                return state.hasSuffix("_SERVER_BUSY")
            }
        }
        return true
    }

    /// Best-effort synchronous check for whether local `nodedeck-host` currently has an active streaming session.
    /// Prevents background certificate sync from killing an active remote desktop session mid-stream.
    public func hasActiveStreamSession(port: UInt16 = 47989) -> Bool {
        guard Self.isLocalPortOpen(port),
              let url = URL(string: "http://127.0.0.1:\(port)/serverinfo") else {
            return false
        }
        let sem = DispatchSemaphore(value: 0)
        var active = false
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 0.6
        cfg.timeoutIntervalForResource = 0.8
        let session = URLSession(configuration: cfg)
        let task = session.dataTask(with: url) { data, _, _ in
            defer { sem.signal() }
            guard let data, let xml = String(data: data, encoding: .utf8) else { return }
            active = Self.isServerInfoStreamBusy(xml)
        }
        task.resume()
        _ = sem.wait(timeout: .now() + 0.85)
        session.invalidateAndCancel()
        return active
    }

    /// Parses Sunshine's leading `[YYYY-MM-DD HH:MM:SS.mmm]` log timestamp (local timezone).
    public static func parseLogTimestamp(_ line: String) -> Date? {
        guard let open = line.firstIndex(of: "["),
              let close = line.firstIndex(of: "]"),
              open < close else {
            return nil
        }
        let raw = String(line[line.index(after: open)..<close]).trimmingCharacters(in: .whitespaces)
        guard raw.count >= 19 else { return nil }
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.timeZone = TimeZone.current
        df.dateFormat = raw.contains(".") ? "yyyy-MM-dd HH:mm:ss.SSS" : "yyyy-MM-dd HH:mm:ss"
        return df.date(from: raw)
    }

    /// Inspects `nodedeck-host.log` contents to determine whether 0 clients are currently connected
    /// (i.e., the latest `CLIENT DISCONNECTED` line is newer than the latest `CLIENT CONNECTED` line
    /// since the last host startup, and at least `minGraceSeconds` have elapsed since disconnect).
    public static func isLogShowingAllClientsDisconnected(
        _ logContent: String,
        minGraceSeconds: TimeInterval = 2.0,
        now: Date = Date()
    ) -> Bool {
        var lastConnectedLineIdx: Int? = nil
        var lastDisconnectedLineIdx: Int? = nil
        var lastDisconnectedDate: Date? = nil

        let lines = logContent.components(separatedBy: .newlines)
        for (idx, line) in lines.enumerated() {
            if line.contains("Configuration UI available at") {
                lastConnectedLineIdx = nil
                lastDisconnectedLineIdx = nil
                lastDisconnectedDate = nil
                continue
            }
            if line.localizedCaseInsensitiveContains("CLIENT DISCONNECTED") {
                lastDisconnectedLineIdx = idx
                lastDisconnectedDate = parseLogTimestamp(line)
            } else if line.localizedCaseInsensitiveContains("CLIENT CONNECTED") {
                lastConnectedLineIdx = idx
            }
        }

        guard let discIdx = lastDisconnectedLineIdx else {
            return false
        }
        if let connIdx = lastConnectedLineIdx, connIdx > discIdx {
            return false
        }
        if let discDate = lastDisconnectedDate, now.timeIntervalSince(discDate) < minGraceSeconds {
            return false
        }
        return true
    }

    /// Attempts to close an orphaned Sunshine app via localhost Web API (`POST /api/apps/close`)
    /// using credentials from `sunshine_api_auth.json` if present (zero restart).
    private static func closeLocalAppViaWebAPI(webPort: UInt16) -> Bool {
        let authURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/NodeDeck/sunshine_api_auth.json")
        guard let data = try? Data(contentsOf: authURL),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let user = obj["username"] as? String, !user.isEmpty,
              let pass = obj["password"] as? String, !pass.isEmpty else {
            return false
        }
        let res = ProcessRunner.run(
            executable: "/usr/bin/curl",
            arguments: [
                "-sS", "-k", "--noproxy", "*",
                "--connect-timeout", "1",
                "--max-time", "2",
                "-u", "\(user):\(pass)",
                "-X", "POST",
                "-H", "Content-Type: application/json",
                "-d", "{}",
                "-w", "\n__ND_HTTP_CODE__:%{http_code}",
                "https://127.0.0.1:\(webPort)/api/apps/close"
            ],
            timeout: 3
        )
        guard !res.timedOut, res.status == 0,
              let marker = res.stdout.range(of: "\n__ND_HTTP_CODE__:", options: .backwards) else {
            return false
        }
        let codeStr = String(res.stdout[marker.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        return (Int(codeStr) ?? 0) == 200
    }

    /// Host-side stale-session auto-clear check:
    /// If `/serverinfo` reports `currentgame != 0` (`SUNSHINE_SERVER_BUSY`), BUT `nodedeck-host.log`
    /// shows `CLIENT DISCONNECTED` is newer than `CLIENT CONNECTED` (meaning 0 clients are actually
    /// connected, just an orphaned Desktop app), immediately clears the stale session via local
    /// `/cancel` -> local Web API `/api/apps/close` -> idle host restart fallback so the host
    /// transitions back to `FREE` within ~2-3s.
    @discardableResult
    public func cleanupStaleBusySessionIfIdle(port: UInt16 = 47989) -> Bool {
        guard currentState() == .running else { return false }
        guard hasActiveStreamSession(port: port) else { return false }
        guard let logData = try? Data(contentsOf: Self.hostLogFileURL),
              let logStr = String(data: logData.suffix(128 * 1024), encoding: .utf8),
              Self.isLogShowingAllClientsDisconnected(logStr, minGraceSeconds: 2.0) else {
            return false
        }

        // 1. Fast path: local HTTPS mTLS /cancel
        let httpsPort = Int(port) > 5 ? Int(port) - 5 : 47984
        if SunshineClient.shared.cancelSessionSync(address: "127.0.0.1", httpsPort: httpsPort, timeout: 2.0) {
            usleep(400_000)
            if !hasActiveStreamSession(port: port) {
                return true
            }
        }

        // 2. Zero-restart fallback: local Sunshine Web API /api/apps/close
        if Self.closeLocalAppViaWebAPI(webPort: port &+ 1) {
            usleep(400_000)
            if !hasActiveStreamSession(port: port) {
                return true
            }
        }

        // 3. Re-verify log before restarting idle host so we never interrupt a freshly reconnected client
        if let freshData = try? Data(contentsOf: Self.hostLogFileURL),
           let freshStr = String(data: freshData.suffix(128 * 1024), encoding: .utf8),
           Self.isLogShowingAllClientsDisconnected(freshStr, minGraceSeconds: 2.0),
           hasActiveStreamSession(port: port) {
            stopHost()
            usleep(350_000)
            _ = try? startHost()
            return true
        }
        return false
    }

    /// Returns the process start time of the currently running `nodedeck-host` (even if spawned
    /// before this NodeDeck.app instance launched) using `sysctl` `KERN_PROC_PID`.
    private func runningHostStartDate() -> Date? {
        if let managed = lock.withLock({ managedProcess }), managed.isRunning {
            if let started = lock.withLock({ lastHostStartedAt }) {
                return started
            }
            return Self.processStartDate(pid: managed.processIdentifier)
        }
        let pgrep = ProcessRunner.run(
            executable: "/usr/bin/pgrep",
            arguments: ["-x", "nodedeck-host"],
            timeout: 2
        )
        guard pgrep.status == 0,
              let firstLine = pgrep.stdout.split(whereSeparator: \.isNewline).first,
              let pid = Int32(firstLine.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            return nil
        }
        return Self.processStartDate(pid: pid)
    }

    private static func processStartDate(pid: Int32) -> Date? {
        var kp = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        let rc = mib.withUnsafeMutableBufferPointer { buf in
            sysctl(buf.baseAddress, u_int(buf.count), &kp, &size, nil, 0)
        }
        guard rc == 0, size > 0 else { return nil }
        let tv = kp.kp_proc.p_starttime
        return Date(timeIntervalSince1970: Double(tv.tv_sec) + Double(tv.tv_usec) / 1_000_000.0)
    }

    /// Returns true if `host_state.json` on disk was modified after `nodedeck-host` loaded it
    /// (e.g., a peer paired while another stream was active, or across an app restart).
    private func hostStateFileIsNewerThanRunningHost() -> Bool {
        let stateURL = Self.hostConfigDirectoryURL.appendingPathComponent("host_state.json")
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: stateURL.path),
              let mtime = attrs[.modificationDate] as? Date,
              let started = runningHostStartDate() else {
            return false
        }
        return mtime.timeIntervalSince(started) > 1.5
    }

    /// Polls every 5 seconds after a deferred certificate reload until no stream is active,
    /// then immediately reloads `nodedeck-host` so newly paired peers are trusted without manual restart.
    private func scheduleDeferredReloadWatcher() {
        let shouldStart: Bool = lock.withLock {
            if deferredReloadWatcherActive { return false }
            deferredReloadWatcherActive = true
            return true
        }
        guard shouldStart else { return }
        DispatchQueue.global(qos: .utility).async { [weak self] in
            defer {
                self?.lock.withLock { self?.deferredReloadWatcherActive = false }
            }
            for _ in 0..<720 { // up to 1 hour
                Thread.sleep(forTimeInterval: 5.0)
                guard let self else { return }
                let stillPending = self.lock.withLock { self.pendingCertReloadAfterStream }
                if !stillPending && !self.hostStateFileIsNewerThanRunningHost() {
                    return
                }
                if self.currentState() != .running {
                    self.lock.withLock { self.pendingCertReloadAfterStream = false }
                    return
                }
                if !self.hasActiveStreamSession() {
                    self.flushPendingReloadIfIdle()
                    return
                }
            }
        }
    }

    /// If a certificate update was deferred to avoid interrupting an active stream (or if
    /// `host_state.json` is newer than the running `nodedeck-host` process), applies the reload once idle.
    public func flushPendingReloadIfIdle() {
        let flagPending = lock.withLock { pendingCertReloadAfterStream }
        let needsReload = flagPending || hostStateFileIsNewerThanRunningHost()
        guard needsReload else { return }
        guard currentState() == .running else {
            lock.withLock { pendingCertReloadAfterStream = false }
            return
        }
        guard !hasActiveStreamSession() else {
            lock.withLock { pendingCertReloadAfterStream = true }
            scheduleDeferredReloadWatcher()
            return
        }
        lock.withLock { pendingCertReloadAfterStream = false }
        stopHost()
        usleep(400_000)
        _ = try? startHost()
    }

    /// Pure merge helper: injects all unique client certificates into `host_state.json` without
    /// deleting sibling devices that share the same `deviceName` (e.g. dual-boot Linux + Windows laptops).
    /// Returns `true` ONLY when at least one new certificate was added.
    @discardableResult
    public static func mergeClientCertificates(
        into stateURL: URL,
        certs: [ControlPlaneClientCert]
    ) -> Bool {
        guard !certs.isEmpty else { return false }

        var state: [String: Any] = [:]
        if let data = try? Data(contentsOf: stateURL),
           let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            state = parsed
        }
        var root = (state["root"] as? [String: Any]) ?? [:]
        if (root["uniqueid"] as? String)?.isEmpty ?? true {
            root["uniqueid"] = UUID().uuidString.uppercased()
        }
        var devices = (root["named_devices"] as? [[String: Any]]) ?? []
        var existingCerts = Set(
            devices.compactMap { ($0["cert"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        )
        var usedNames = Set(
            devices.compactMap { ($0["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        )

        var changed = false
        for cert in certs {
            let pem = cert.certPem.trimmingCharacters(in: .whitespacesAndNewlines)
            guard pem.contains("BEGIN CERTIFICATE"), !existingCerts.contains(pem) else { continue }

            let baseName = cert.deviceName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? "NodeDeck-Client"
                : cert.deviceName.trimmingCharacters(in: .whitespacesAndNewlines)
            var finalName = baseName
            if usedNames.contains(finalName) {
                let suffix = cert.deviceId.isEmpty
                    ? String(UUID().uuidString.prefix(8))
                    : cert.deviceId
                finalName = "\(baseName) (\(suffix))"
            }

            let entryUUID = cert.uniqueId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? UUID().uuidString.uppercased()
                : cert.uniqueId.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()

            devices.append([
                "name": finalName,
                "uuid": entryUUID,
                "cert": pem + "\n"
            ])
            existingCerts.insert(pem)
            usedNames.insert(finalName)
            changed = true
        }

        guard changed else { return false }
        root["named_devices"] = devices
        state["root"] = root

        try? FileManager.default.createDirectory(at: stateURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let outData = try? JSONSerialization.data(withJSONObject: state, options: [.prettyPrinted, .sortedKeys]) {
            try? outData.write(to: stateURL, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: stateURL.path)
        }
        return true
    }

    /// Injects authenticated account clients' public Moonlight X.509 certificates into local
    /// macOS NodeDeckHost's `host_state.json` so same-account devices pair automatically.
    /// Never removes same-name sibling certs (fixes dual-boot restart ping-pong) and defers reload
    /// if a streaming session is currently active.
    @discardableResult
    public func syncAccountClientCertificates(_ certs: [ControlPlaneClientCert]) -> Bool {
        guard !certs.isEmpty else { return false }
        _ = try? Self.ensureDefaultConfig()
        let stateURL = Self.hostConfigDirectoryURL.appendingPathComponent("host_state.json")

        let changed = Self.mergeClientCertificates(into: stateURL, certs: certs)
        guard changed else { return false }

        if currentState() == .running {
            if hasActiveStreamSession() {
                lock.withLock { pendingCertReloadAfterStream = true }
                scheduleDeferredReloadWatcher()
            } else {
                lock.withLock { pendingCertReloadAfterStream = false }
                stopHost()
                usleep(400_000)
                _ = try? startHost()
            }
        }
        return true
    }

    /// Removes either a single client certificate PEM (when `certPem` is non-nil) or ALL paired
    /// client certificates (when `certPem == nil`, e.g., when the host owner resets the access password).
    @discardableResult
    public func revokeClientCertificates(matchingCertPem certPem: String? = nil) -> Bool {
        let stateURL = Self.hostConfigDirectoryURL.appendingPathComponent("host_state.json")
        guard let data = try? Data(contentsOf: stateURL),
              var state = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              var root = state["root"] as? [String: Any],
              var devices = root["named_devices"] as? [[String: Any]] else {
            return false
        }
        let beforeCount = devices.count
        if let targetPem = certPem?.trimmingCharacters(in: .whitespacesAndNewlines), !targetPem.isEmpty {
            devices.removeAll { entry in
                let pem = (entry["cert"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                return pem == targetPem
            }
        } else {
            devices.removeAll()
        }
        guard devices.count != beforeCount else { return false }
        root["named_devices"] = devices
        state["root"] = root
        if let outData = try? JSONSerialization.data(withJSONObject: state, options: [.prettyPrinted, .sortedKeys]) {
            try? outData.write(to: stateURL, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: stateURL.path)
        }
        if currentState() == .running {
            if hasActiveStreamSession() {
                lock.withLock { pendingCertReloadAfterStream = true }
                scheduleDeferredReloadWatcher()
            } else {
                lock.withLock { pendingCertReloadAfterStream = false }
                stopHost()
                usleep(400_000)
                _ = try? startHost()
            }
        }
        return true
    }

    /// Returns the currently configured `output_name` in `host.conf`, if any.
    public func currentOutputName() -> String? {
        guard let confURL = try? Self.ensureDefaultConfig(),
              let raw = try? String(contentsOf: confURL, encoding: .utf8) else {
            return nil
        }
        for line in raw.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("output_name") else { continue }
            let parts = trimmed.split(separator: "=", maxSplits: 1)
            if parts.count == 2 {
                let val = parts[1].trimmingCharacters(in: .whitespacesAndNewlines)
                if !val.isEmpty { return val }
            }
        }
        return nil
    }

    /// Updates or removes `output_name = <id>` in `host.conf` so `nodedeck-host` binds to a specific
    /// `CGDirectDisplayID` (such as NodeDeck's `CGVirtualDisplay`) or falls back to the main display.
    public func setOutputName(_ outputName: String?, restartIfRunning: Bool = true) throws {
        let confURL = try Self.ensureDefaultConfig()
        let raw = (try? String(contentsOf: confURL, encoding: .utf8)) ?? ""
        var lines = raw
            .components(separatedBy: .newlines)
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("output_name") }
        // Trim trailing blank lines cleanly
        while lines.last?.trimmingCharacters(in: .whitespaces).isEmpty == true {
            lines.removeLast()
        }
        if let name = outputName?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
            lines.append("output_name = \(name)")
        }
        let updated = lines.joined(separator: "\n") + "\n"
        try updated.write(to: confURL, atomically: true, encoding: .utf8)

        if restartIfRunning && currentState() == .running {
            stopHost()
            usleep(350_000)
            _ = try? startHost()
        }
    }

    public func stopHost() {
        Self.unloadLegacyLaunchAgentIfPresent()
        let proc = lock.withLock { () -> Process? in
            let p = managedProcess
            managedProcess = nil
            return p
        }
        if let proc, proc.isRunning {
            proc.terminate()
            proc.waitUntilExit()
        }
        _ = ProcessRunner.run(executable: "/usr/bin/pkill", arguments: ["-f", "NodeDeckHost\\.app/Contents/MacOS/nodedeck-host"], timeout: 3)
        _ = ProcessRunner.run(executable: "/usr/bin/pkill", arguments: ["-f", "Contents/Helpers/nodedeck-host"], timeout: 3)
        _ = ProcessRunner.run(executable: "/usr/bin/pkill", arguments: ["-x", "nodedeck-host"], timeout: 3)
        _ = ProcessRunner.run(executable: "/usr/bin/pkill", arguments: ["-x", "sunshine"], timeout: 3)
    }
}
