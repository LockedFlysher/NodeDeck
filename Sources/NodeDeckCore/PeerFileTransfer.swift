import CryptoKit
import Darwin
import Foundation
import os

public enum FileConflictPolicy: String, CaseIterable, Codable, Identifiable, Sendable {
    case overwrite
    case skip
    case rename

    public var id: String { rawValue }
}

public enum FileTransferTransport: String, Equatable, Sendable {
    case peerAgent
    case ssh
}

public struct FileTransferProgress: Equatable, Sendable {
    public let bytesTransferred: UInt64
    public let totalBytes: UInt64
    public let speedBytesPerSec: Double

    public init(bytesTransferred: UInt64, totalBytes: UInt64, speedBytesPerSec: Double) {
        self.bytesTransferred = bytesTransferred
        self.totalBytes = totalBytes
        self.speedBytesPerSec = speedBytesPerSec
    }

    public var fraction: Double {
        guard totalBytes > 0 else { return 0 }
        return min(1.0, Double(bytesTransferred) / Double(totalBytes))
    }
}

public struct FileTransferOutcome: Equatable, Sendable {
    public let finalPath: String
    public let bytesTransferred: UInt64
    public let skipped: Bool

    public init(finalPath: String, bytesTransferred: UInt64, skipped: Bool = false) {
        self.finalPath = finalPath
        self.bytesTransferred = bytesTransferred
        self.skipped = skipped
    }
}

/// Thread-safe cancellation token shared between the UI and an active SSH or Peer File Agent transfer.
public final class FileTransferCancellationToken: @unchecked Sendable {
    private struct State {
        var cancelled = false
        var childPid: pid_t = 0
        var activeSocket: Int32 = -1
    }

    private let lock = OSAllocatedUnfairLock(initialState: State())

    public init() {}

    public var isCancelled: Bool {
        lock.withLock { $0.cancelled }
    }

    public func registerChildPid(_ pid: pid_t) {
        let shouldKill: Bool = lock.withLock { st in
            st.childPid = pid
            return st.cancelled
        }
        if shouldKill && pid > 0 {
            _ = kill(pid, SIGTERM)
        }
    }

    public func clearChildPid() {
        lock.withLock { $0.childPid = 0 }
    }

    public func registerSocket(_ fd: Int32) {
        let shouldShutdown: Bool = lock.withLock { st in
            st.activeSocket = fd
            return st.cancelled
        }
        if shouldShutdown && fd >= 0 {
            _ = Darwin.shutdown(fd, SHUT_RDWR)
        }
    }

    public func clearSocket() {
        lock.withLock { $0.activeSocket = -1 }
    }

    public func cancel() {
        let (pid, fd): (pid_t, Int32) = lock.withLock { st in
            st.cancelled = true
            return (st.childPid, st.activeSocket)
        }
        if pid > 0 {
            _ = kill(pid, SIGTERM)
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.35) {
                if kill(pid, 0) == 0 {
                    _ = kill(pid, SIGKILL)
                }
            }
        }
        if fd >= 0 {
            _ = Darwin.shutdown(fd, SHUT_RDWR)
        }
    }
}

public enum PeerFileAgentProtocol {
    public static let defaultPort: Int = 48025
    public static let maxClipboardBytes: Int = 256 * 1024

    /// Deterministic auth token shared across all same-account desktop devices on the EasyTier Mesh.
    /// Delegated to shared Rust `nodedeck-core` via UniFFI.
    public static func deriveAuthToken(networkName: String, networkSecret: String) -> String {
        ffiDerivePeerAuthToken(networkName: networkName, networkSecret: networkSecret)
    }

    /// Canonical SHA-256 hex digest of UTF-8 clipboard text (empty string -> "").
    /// Delegated to shared Rust `nodedeck-core` via UniFFI.
    public static func clipboardHash(_ text: String) -> String {
        ffiClipboardContentHash(text: text)
    }

    public static func constantTimeEquals(_ lhs: String, _ rhs: String) -> Bool {
        let a = Array(lhs.utf8)
        let b = Array(rhs.utf8)
        guard a.count == b.count, !a.isEmpty else { return false }
        var diff: UInt8 = 0
        for i in 0..<a.count {
            diff |= a[i] ^ b[i]
        }
        return diff == 0
    }

    /// Tailscale PeerAPI boundary: TCP 48025 MUST ONLY accept connections over the encrypted
    /// private personal EasyTier mesh (`10.99.0.0/16`) or local loopback (`127.0.0.0/8`).
    /// Delegated to shared Rust `nodedeck-core` via UniFFI.
    public static func isAllowedMeshOrLoopbackIPv4(_ ip: String) -> Bool {
        ffiIsAllowedMeshOrLoopbackIp(ipStr: ip)
    }

    /// Blocks remote file-agent read/write/delete operations against sensitive NodeDeck
    /// credentials/keys and SSH private keys / `authorized_keys`.
    /// Expands `~` and symlinks locally, then delegates path policy to shared Rust `nodedeck-core`.
    public static func isProtectedSecurityPath(_ rawPath: String) -> Bool {
        let expanded = (rawPath as NSString).expandingTildeInPath
        let standardized = URL(fileURLWithPath: expanded).standardizedFileURL.resolvingSymlinksInPath().path
        return ffiIsProtectedSecurityPath(pathStr: standardized)
    }

    /// Canonical cross-platform conflict rename helper (delegated to Rust `nodedeck-core` via UniFFI).
    public static func makeNonCollidingName(
        originalName: String,
        isDirectory: Bool,
        existingNames: Set<String>
    ) -> String {
        ffiMakeNonCollidingFilename(
            originalName: originalName,
            isDir: isDirectory,
            existingNames: Array(existingNames)
        )
    }
}

public struct PeerFileAgentPing: Decodable, Sendable {
    public let ok: Bool
    public let `protocol`: Int?
    public let platform: String?
    public let hostname: String?
    public let home: String?
    public let auth_required: Bool?
    public let authorized: Bool?
}

public struct PeerAuthorizeResponse: Decodable, Sendable {
    public let ok: Bool
    public let client_token: String?
    public let sunshine_paired: Bool?
    public let error: String?
    public let code: String?
}

public struct PeerClipboardResponse: Decodable, Equatable, Sendable {
    public let ok: Bool
    public let changed: Bool
    public let text: String?
    public let hash: String
    public let empty: Bool

    public init(ok: Bool, changed: Bool, text: String?, hash: String, empty: Bool) {
        self.ok = ok
        self.changed = changed
        self.text = text
        self.hash = hash
        self.empty = empty
    }
}

/// Authenticated Zero-SSH Peer File, Clipboard & Host Access Server (TCP 48025) running inside NodeDeck on macOS.
public final class PeerFileTransferServer: @unchecked Sendable {
    public static let shared = PeerFileTransferServer()

    private struct State {
        var authToken: String = ""
        var listenFd: Int32 = -1
        var port: Int = PeerFileAgentProtocol.defaultPort
        var running: Bool = false
        var clipboardReader: (@Sendable () -> String?)? = nil
        var clipboardWriter: (@Sendable (String) -> Bool)? = nil
        var virtualDisplayRebindHost: Bool = true
        var accessManager: HostAccessManager = .shared
        /// Called when a client successfully authenticates with the host access password and supplies a Moonlight cert.
        var certAuthorizer: (@Sendable (_ uniqueId: String, _ deviceName: String, _ certPem: String) -> Bool)? = { uniqueId, deviceName, certPem in
            SunshineHostManager.shared.syncAccountClientCertificates([
                ControlPlaneClientCert(deviceId: uniqueId, deviceName: deviceName, uniqueId: uniqueId, certPem: certPem)
            ])
        }
        /// Called when an ephemeral or revoked client disconnects so its Moonlight cert is removed from Sunshine.
        var certRevoker: (@Sendable (_ certPem: String) -> Void)? = { certPem in
            _ = SunshineHostManager.shared.revokeClientCertificates(matchingCertPem: certPem)
        }
    }

    private let lock = OSAllocatedUnfairLock(initialState: State())
    private let acceptQueue = DispatchQueue(label: "com.nodedeck.peerfs.accept", qos: .utility)

    public init() {}

    public var currentAuthToken: String {
        lock.withLock { $0.authToken }
    }

    public var boundPort: Int {
        lock.withLock { $0.port }
    }

    /// Optional hooks allowing the macOS GUI app (AppKit) or unit tests to override OS clipboard access.
    public func setClipboardHandlers(
        reader: (@Sendable () -> String?)?,
        writer: (@Sendable (String) -> Bool)?
    ) {
        lock.withLock { st in
            st.clipboardReader = reader
            st.clipboardWriter = writer
        }
    }

    /// Override HostAccessManager and Sunshine certificate pair/revoke hooks (primarily for unit tests).
    public func setHostAccessHandlers(
        manager: HostAccessManager,
        certAuthorizer: (@Sendable (_ uniqueId: String, _ deviceName: String, _ certPem: String) -> Bool)? = nil,
        certRevoker: (@Sendable (_ certPem: String) -> Void)? = nil
    ) {
        lock.withLock { st in
            st.accessManager = manager
            if let certAuthorizer { st.certAuthorizer = certAuthorizer }
            if let certRevoker { st.certRevoker = certRevoker }
        }
    }

    /// Override whether `/peer/v1/virtual-display` rebinds/restarts the local Sunshine host (primarily for unit tests).
    public func setVirtualDisplayRebindHost(_ enabled: Bool) {
        lock.withLock { st in
            st.virtualDisplayRebindHost = enabled
        }
    }

    public func configure(networkName: String, networkSecret: String, port: Int = PeerFileAgentProtocol.defaultPort) {
        let token = PeerFileAgentProtocol.deriveAuthToken(networkName: networkName, networkSecret: networkSecret)
        configure(authToken: token, port: port)
    }

    public func configure(authToken token: String, port: Int = PeerFileAgentProtocol.defaultPort) {
        let shouldStart: Bool = lock.withLock { st in
            st.authToken = token
            st.port = port
            return !token.isEmpty && !st.running
        }
        if shouldStart {
            startListening(port: port)
        } else if token.isEmpty {
            stop()
        }
    }

    private func readLocalClipboardText() -> String? {
        if let reader = lock.withLock({ $0.clipboardReader }) {
            return reader()
        }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/pbpaste")
        var env = ProcessInfo.processInfo.environment
        env["LC_CTYPE"] = "UTF-8"
        env["LANG"] = "en_US.UTF-8"
        proc.environment = env
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = Pipe()
        do {
            try proc.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()
            guard proc.terminationStatus == 0 else { return nil }
            return String(data: data, encoding: .utf8)
        } catch {
            return nil
        }
    }

    private func writeLocalClipboardText(_ text: String) -> Bool {
        if let writer = lock.withLock({ $0.clipboardWriter }) {
            return writer(text)
        }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/pbcopy")
        var env = ProcessInfo.processInfo.environment
        env["LC_CTYPE"] = "UTF-8"
        env["LANG"] = "en_US.UTF-8"
        proc.environment = env
        let inPipe = Pipe()
        proc.standardInput = inPipe
        proc.standardOutput = Pipe()
        proc.standardError = Pipe()
        do {
            try proc.run()
            inPipe.fileHandleForWriting.write(Data(text.utf8))
            try? inPipe.fileHandleForWriting.close()
            proc.waitUntilExit()
            return proc.terminationStatus == 0
        } catch {
            return false
        }
    }

    public func stop() {
        let fd: Int32 = lock.withLock { st in
            st.running = false
            let cur = st.listenFd
            st.listenFd = -1
            return cur
        }
        if fd >= 0 {
            Darwin.close(fd)
        }
    }

    private func startListening(port: Int) {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(UInt16(port).bigEndian)
        addr.sin_addr.s_addr = INADDR_ANY.bigEndian

        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, Darwin.listen(fd, 32) == 0 else {
            Darwin.close(fd)
            return
        }

        var boundAddr = sockaddr_in()
        var boundLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        let actualPort: Int
        if withUnsafeMutablePointer(to: &boundAddr, {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.getsockname(fd, $0, &boundLen) == 0
            }
        }) {
            actualPort = Int(UInt16(bigEndian: boundAddr.sin_port))
        } else {
            actualPort = port
        }

        lock.withLock { st in
            st.listenFd = fd
            st.port = actualPort
            st.running = true
        }

        acceptQueue.async { [weak self] in
            guard let self else { return }
            while true {
                let isRunning = self.lock.withLock { $0.running }
                if !isRunning { break }

                var peerAddr = sockaddr_in()
                var peerLen = socklen_t(MemoryLayout<sockaddr_in>.size)
                let clientFd = withUnsafeMutablePointer(to: &peerAddr) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        Darwin.accept(fd, $0, &peerLen)
                    }
                }
                if clientFd < 0 {
                    if errno == EINTR { continue }
                    break
                }
                var noSigPipe: Int32 = 1
                setsockopt(clientFd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

                var ipBuf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                var addrCopy = peerAddr.sin_addr
                let peerIP = inet_ntop(AF_INET, &addrCopy, &ipBuf, socklen_t(INET_ADDRSTRLEN))
                    .map { String(cString: $0) } ?? ""

                DispatchQueue.global(qos: .userInitiated).async {
                    self.handleClient(fd: clientFd, peerIP: peerIP)
                }
            }
        }
    }

    private func handleClient(fd: Int32, peerIP: String) {
        defer { Darwin.close(fd) }

        guard PeerFileAgentProtocol.isAllowedMeshOrLoopbackIPv4(peerIP) else {
            Self.sendJSON(fd: fd, status: 403, reason: "Forbidden", payload: ["ok": false, "error": "Encrypted private mesh (10.99.x.x) or loopback required"])
            return
        }

        let expectedToken = lock.withLock { $0.authToken }
        guard !expectedToken.isEmpty else {
            Self.sendJSON(fd: fd, status: 401, reason: "Unauthorized", payload: ["ok": false, "error": "Account not signed in"])
            return
        }

        // Read HTTP headers up to \r\n\r\n
        var headerBuf = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        let sep = Data([0x0d, 0x0a, 0x0d, 0x0a])
        var headerEndRange: Range<Data.Index>? = nil
        while headerEndRange == nil {
            let n = Darwin.read(fd, &chunk, chunk.count)
            if n <= 0 { return }
            headerBuf.append(chunk, count: n)
            headerEndRange = headerBuf.range(of: sep)
            if headerBuf.count > 64 * 1024 { return }
        }
        guard let range = headerEndRange else { return }
        let headerData = headerBuf.subdata(in: 0..<range.lowerBound)
        let initialBody = headerBuf.subdata(in: range.upperBound..<headerBuf.endIndex)
        guard let headerStr = String(data: headerData, encoding: .utf8) else { return }

        let lines = headerStr.components(separatedBy: "\r\n")
        guard let reqLine = lines.first else { return }
        let reqParts = reqLine.split(separator: " ")
        guard reqParts.count >= 2 else { return }
        let method = String(reqParts[0]).uppercased()
        let rawTarget = String(reqParts[1])

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            if let colon = line.firstIndex(of: ":") {
                let k = String(line[..<colon]).trimmingCharacters(in: .whitespaces).lowercased()
                let v = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
                headers[k] = v
            }
        }

        let providedToken = headers["x-nodedeck-mesh-auth"] ?? ""
        guard PeerFileAgentProtocol.constantTimeEquals(providedToken, expectedToken) else {
            Self.sendJSON(fd: fd, status: 401, reason: "Unauthorized", payload: ["ok": false, "error": "Invalid mesh auth token"])
            return
        }

        let contentLength = UInt64(headers["content-length"] ?? "") ?? 0
        let urlComps = URLComponents(string: "http://local\(rawTarget)")
        let path = urlComps?.path ?? rawTarget
        var query: [String: String] = [:]
        for item in urlComps?.queryItems ?? [] {
            query[item.name] = item.value ?? ""
        }

        let (accessManager, certAuthorizer, certRevoker) = lock.withLock {
            ($0.accessManager, $0.certAuthorizer, $0.certRevoker)
        }
        let clientToken = headers["x-nodedeck-client-token"] ?? ""

        // Public (mesh-authenticated) routes that do not require an already-authorized client token:
        if method == "GET" && path == "/peer/v1/ping" {
            let isAuth = accessManager.isAuthorized(clientToken: clientToken)
            Self.sendJSON(fd: fd, status: 200, reason: "OK", payload: [
                "ok": true,
                "protocol": 2,
                "platform": "macos",
                "hostname": Host.current().localizedName ?? ProcessInfo.processInfo.hostName,
                "home": FileTransferService.localHomeDirectory(),
                "clipboard": true,
                "full_disk_access": MacOSProtectedFolderAccess.hasFullDiskAccess(),
                "auth_required": true,
                "authorized": isAuth
            ])
            return
        }

        if method == "POST" && path == "/peer/v1/authorize" {
            guard contentLength <= 128 * 1024,
                  let body = Self.readExactBody(fd: fd, initial: initialBody, length: contentLength),
                  let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else {
                Self.sendJSON(fd: fd, status: 400, reason: "Bad Request", payload: [
                    "ok": false, "code": "INVALID_BODY", "error": "Invalid JSON body"
                ])
                return
            }
            let password = (obj["password"] as? String) ?? ""
            let clientId = (obj["client_id"] as? String) ?? ""
            let deviceName = (obj["device_name"] as? String) ?? "NodeDeck Client"
            let uniqueId = (obj["unique_id"] as? String) ?? ""
            let certPem = (obj["cert_pem"] as? String) ?? ""
            let remember = (obj["remember"] as? Bool) ?? false

            switch accessManager.verifyPassword(password, peerIP: peerIP) {
            case .rateLimited:
                Self.sendJSON(fd: fd, status: 429, reason: "Too Many Requests", payload: [
                    "ok": false,
                    "code": "RATE_LIMITED",
                    "error": "密码错误次数过多，请 1 分钟后再试"
                ])
                return
            case .wrongPassword:
                Self.sendJSON(fd: fd, status: 403, reason: "Forbidden", payload: [
                    "ok": false,
                    "code": "WRONG_PASSWORD",
                    "error": "访问密码错误"
                ])
                return
            case .ok:
                var sunshinePaired = false
                if !certPem.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, let authorizer = certAuthorizer {
                    sunshinePaired = authorizer(uniqueId, deviceName, certPem)
                }
                let issued = accessManager.issueClientToken(
                    clientId: clientId,
                    deviceName: deviceName,
                    certPem: certPem,
                    remember: remember
                )
                Self.sendJSON(fd: fd, status: 200, reason: "OK", payload: [
                    "ok": true,
                    "client_token": issued,
                    "sunshine_paired": sunshinePaired
                ])
                return
            }
        }

        // ALL other /peer/v1/* endpoints (clipboard, file transfer, remember, revoke_self)
        // REQUIRE an authorized per-host client token!
        guard accessManager.isAuthorized(clientToken: clientToken) else {
            Self.sendJSON(fd: fd, status: 403, reason: "Forbidden", payload: [
                "ok": false,
                "code": "HOST_AUTH_REQUIRED",
                "error": "需要输入此主机的访问密码后才能远程控制或访问文件/剪贴板"
            ])
            return
        }

        switch (method, path) {
        case ("POST", "/peer/v1/remember"):
            let promoted = accessManager.promoteToRemembered(clientToken: clientToken)
            Self.sendJSON(fd: fd, status: 200, reason: "OK", payload: [
                "ok": promoted
            ])

        case ("POST", "/peer/v1/revoke_self"):
            if let certPem = accessManager.revokeClientToken(clientToken), !certPem.isEmpty {
                certRevoker?(certPem)
            }
            Self.sendJSON(fd: fd, status: 200, reason: "OK", payload: [
                "ok": true
            ])

        case ("GET", "/peer/v1/clipboard"):
            let since = (query["since"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let text = readLocalClipboardText() ?? ""
            if text.isEmpty {
                Self.sendJSON(fd: fd, status: 200, reason: "OK", payload: [
                    "ok": true,
                    "changed": false,
                    "text": "",
                    "hash": "",
                    "empty": true
                ])
            } else if text.utf8.count > PeerFileAgentProtocol.maxClipboardBytes {
                Self.sendJSON(fd: fd, status: 200, reason: "OK", payload: [
                    "ok": true,
                    "changed": false,
                    "hash": "",
                    "empty": true
                ])
            } else {
                let hash = PeerFileAgentProtocol.clipboardHash(text)
                if !since.isEmpty && since == hash {
                    Self.sendJSON(fd: fd, status: 200, reason: "OK", payload: [
                        "ok": true,
                        "changed": false,
                        "hash": hash,
                        "empty": false
                    ])
                } else {
                    Self.sendJSON(fd: fd, status: 200, reason: "OK", payload: [
                        "ok": true,
                        "changed": true,
                        "text": text,
                        "hash": hash,
                        "empty": false
                    ])
                }
            }

        case ("POST", "/peer/v1/clipboard"):
            let maxBody = UInt64(PeerFileAgentProtocol.maxClipboardBytes + 128 * 1024)
            guard contentLength <= maxBody else {
                Self.sendJSON(fd: fd, status: 413, reason: "Payload Too Large", payload: ["ok": false, "error": "Clipboard payload exceeds 256 KB limit"])
                return
            }
            guard let body = Self.readExactBody(fd: fd, initial: initialBody, length: contentLength),
                  let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                  let text = obj["text"] as? String else {
                Self.sendJSON(fd: fd, status: 400, reason: "Bad Request", payload: ["ok": false, "error": "Invalid JSON body (missing text)"])
                return
            }
            guard text.utf8.count <= PeerFileAgentProtocol.maxClipboardBytes else {
                Self.sendJSON(fd: fd, status: 413, reason: "Payload Too Large", payload: ["ok": false, "error": "Clipboard text exceeds 256 KB limit"])
                return
            }
            guard writeLocalClipboardText(text) else {
                Self.sendJSON(fd: fd, status: 500, reason: "Internal Server Error", payload: ["ok": false, "error": "Failed to write local clipboard"])
                return
            }
            let hash = PeerFileAgentProtocol.clipboardHash(text)
            Self.sendJSON(fd: fd, status: 200, reason: "OK", payload: [
                "ok": true,
                "hash": hash,
                "bytes": text.utf8.count
            ])

        case ("GET", "/peer/v1/display/status"):
            let st = DisplayPrivacyManager.shared.currentStatus()
            if let data = try? JSONEncoder().encode(st) {
                Self.sendRawJSON(fd: fd, status: 200, reason: "OK", data: data)
            } else {
                Self.sendJSON(fd: fd, status: 500, reason: "Internal Server Error", payload: ["ok": false, "message": "Failed to encode display status"])
            }

        case ("POST", "/peer/v1/privacy"):
            guard let body = Self.readExactBody(fd: fd, initial: initialBody, length: min(contentLength, 64 * 1024)),
                  let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                  let enabled = obj["enabled"] as? Bool else {
                Self.sendJSON(fd: fd, status: 400, reason: "Bad Request", payload: ["ok": false, "message": "Invalid JSON body (missing enabled)"])
                return
            }
            let st = DisplayPrivacyManager.shared.setPrivacyScreen(enabled: enabled)
            if let data = try? JSONEncoder().encode(st) {
                Self.sendRawJSON(fd: fd, status: 200, reason: "OK", data: data)
            } else {
                Self.sendJSON(fd: fd, status: 500, reason: "Internal Server Error", payload: ["ok": false, "message": "Failed to encode privacy status"])
            }

        case ("POST", "/peer/v1/virtual-display"):
            guard let body = Self.readExactBody(fd: fd, initial: initialBody, length: min(contentLength, 64 * 1024)),
                  let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                  let enabled = obj["enabled"] as? Bool else {
                Self.sendJSON(fd: fd, status: 400, reason: "Bad Request", payload: ["ok": false, "message": "Invalid JSON body (missing enabled)"])
                return
            }
            let width = (obj["width"] as? Int) ?? 1920
            let height = (obj["height"] as? Int) ?? 1200
            let fps = (obj["fps"] as? Int) ?? 60
            let hiDPI = (obj["hidpi"] as? Bool) ?? true
            let mode = VirtualDisplayMode.parse(obj["mode"] as? String)
            let placement = VirtualDisplayPlacement.parse(obj["placement"] as? String)
            let rebindHost = lock.withLock { $0.virtualDisplayRebindHost }
            let st = DisplayPrivacyManager.shared.setVirtualDisplay(
                enabled: enabled,
                width: width,
                height: height,
                fps: fps,
                hiDPI: hiDPI,
                mode: mode,
                placement: placement,
                rebindHost: rebindHost
            )
            if let data = try? JSONEncoder().encode(st) {
                Self.sendRawJSON(fd: fd, status: 200, reason: "OK", data: data)
            } else {
                Self.sendJSON(fd: fd, status: 500, reason: "Internal Server Error", payload: ["ok": false, "message": "Failed to encode virtual display status"])
            }

        case ("POST", "/peer/v1/list"):
            guard let body = Self.readExactBody(fd: fd, initial: initialBody, length: min(contentLength, 2 * 1024 * 1024)),
                  let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else {
                Self.sendJSON(fd: fd, status: 400, reason: "Bad Request", payload: ["ok": false, "error": "Invalid JSON body"])
                return
            }
            let reqPath = (obj["path"] as? String) ?? "~"
            guard !PeerFileAgentProtocol.isProtectedSecurityPath(reqPath) else {
                Self.sendJSON(fd: fd, status: 403, reason: "Forbidden", payload: [
                    "ok": false,
                    "code": "PROTECTED_PATH",
                    "path": reqPath,
                    "error": MacOSProtectedFolderAccess.protectedSecurityPathMessage(for: reqPath)
                ])
                return
            }
            do {
                let (cwd, entries) = try FileTransferService.listLocalDirectory(at: reqPath)
                let entryDicts: [[String: Any]] = entries.map {
                    ["name": $0.name, "path": $0.path, "is_dir": $0.isDirectory, "size": $0.size, "modified": Int64($0.modified)]
                }
                Self.sendJSON(fd: fd, status: 200, reason: "OK", payload: [
                    "ok": true,
                    "cwd": cwd,
                    "home": FileTransferService.localHomeDirectory(),
                    "entries": entryDicts
                ])
            } catch {
                if MacOSProtectedFolderAccess.isPermissionError(error) {
                    Self.sendJSON(fd: fd, status: 403, reason: "Forbidden", payload: [
                        "ok": false,
                        "code": "MACOS_PERMISSION_DENIED",
                        "path": reqPath,
                        "error": MacOSProtectedFolderAccess.friendlyPermissionMessage(for: reqPath, isRemote: true)
                    ])
                } else {
                    Self.sendJSON(fd: fd, status: 400, reason: "Bad Request", payload: ["ok": false, "error": error.localizedDescription])
                }
            }

        case ("POST", "/peer/v1/mkdir"):
            guard let body = Self.readExactBody(fd: fd, initial: initialBody, length: min(contentLength, 256 * 1024)),
                  let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                  let targetPath = obj["path"] as? String, !targetPath.isEmpty else {
                Self.sendJSON(fd: fd, status: 400, reason: "Bad Request", payload: ["ok": false, "error": "Missing path"])
                return
            }
            guard !PeerFileAgentProtocol.isProtectedSecurityPath(targetPath) else {
                Self.sendJSON(fd: fd, status: 403, reason: "Forbidden", payload: [
                    "ok": false,
                    "code": "PROTECTED_PATH",
                    "path": targetPath,
                    "error": MacOSProtectedFolderAccess.protectedSecurityPathMessage(for: targetPath)
                ])
                return
            }
            do {
                let expanded = (targetPath as NSString).expandingTildeInPath
                try FileManager.default.createDirectory(atPath: expanded, withIntermediateDirectories: true)
                Self.sendJSON(fd: fd, status: 200, reason: "OK", payload: ["ok": true, "path": expanded])
            } catch {
                if MacOSProtectedFolderAccess.isPermissionError(error) {
                    Self.sendJSON(fd: fd, status: 403, reason: "Forbidden", payload: [
                        "ok": false,
                        "code": "MACOS_PERMISSION_DENIED",
                        "path": targetPath,
                        "error": MacOSProtectedFolderAccess.friendlyPermissionMessage(for: targetPath, isRemote: true)
                    ])
                } else {
                    Self.sendJSON(fd: fd, status: 400, reason: "Bad Request", payload: ["ok": false, "error": error.localizedDescription])
                }
            }

        case ("POST", "/peer/v1/delete"):
            guard let body = Self.readExactBody(fd: fd, initial: initialBody, length: min(contentLength, 256 * 1024)),
                  let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                  let targetPath = obj["path"] as? String, !targetPath.isEmpty else {
                Self.sendJSON(fd: fd, status: 400, reason: "Bad Request", payload: ["ok": false, "error": "Missing path"])
                return
            }
            guard !PeerFileAgentProtocol.isProtectedSecurityPath(targetPath) else {
                Self.sendJSON(fd: fd, status: 403, reason: "Forbidden", payload: [
                    "ok": false,
                    "code": "PROTECTED_PATH",
                    "path": targetPath,
                    "error": MacOSProtectedFolderAccess.protectedSecurityPathMessage(for: targetPath)
                ])
                return
            }
            do {
                try FileTransferService.deleteLocalItem(at: (targetPath as NSString).expandingTildeInPath)
                Self.sendJSON(fd: fd, status: 200, reason: "OK", payload: ["ok": true])
            } catch {
                if MacOSProtectedFolderAccess.isPermissionError(error) {
                    Self.sendJSON(fd: fd, status: 403, reason: "Forbidden", payload: [
                        "ok": false,
                        "code": "MACOS_PERMISSION_DENIED",
                        "path": targetPath,
                        "error": MacOSProtectedFolderAccess.friendlyPermissionMessage(for: targetPath, isRemote: true)
                    ])
                } else {
                    Self.sendJSON(fd: fd, status: 400, reason: "Bad Request", payload: ["ok": false, "error": error.localizedDescription])
                }
            }

        case ("POST", "/peer/v1/stat"):
            guard let body = Self.readExactBody(fd: fd, initial: initialBody, length: min(contentLength, 256 * 1024)),
                  let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                  let targetPath = obj["path"] as? String else {
                Self.sendJSON(fd: fd, status: 400, reason: "Bad Request", payload: ["ok": false, "error": "Missing path"])
                return
            }
            guard !PeerFileAgentProtocol.isProtectedSecurityPath(targetPath) else {
                Self.sendJSON(fd: fd, status: 403, reason: "Forbidden", payload: ["ok": false, "code": "PROTECTED_PATH", "error": "Access to protected security/credential path is denied"])
                return
            }
            let expanded = (targetPath as NSString).expandingTildeInPath
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: expanded, isDirectory: &isDir) {
                let attrs = try? FileManager.default.attributesOfItem(atPath: expanded)
                let size = (attrs?[.size] as? NSNumber)?.uint64Value ?? 0
                Self.sendJSON(fd: fd, status: 200, reason: "OK", payload: [
                    "ok": true, "exists": true, "is_dir": isDir.boolValue, "size": isDir.boolValue ? 0 : size
                ])
            } else {
                Self.sendJSON(fd: fd, status: 200, reason: "OK", payload: [
                    "ok": true, "exists": false, "is_dir": false, "size": 0
                ])
            }

        case ("POST", "/peer/v1/upload"):
            let dirRaw = (query["dir"] ?? "~")
            let nameRaw = (query["name"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let policy = FileConflictPolicy(rawValue: query["conflict"] ?? "overwrite") ?? .overwrite
            guard !nameRaw.isEmpty, !nameRaw.contains("/"), !nameRaw.contains("\\") else {
                Self.sendJSON(fd: fd, status: 400, reason: "Bad Request", payload: ["ok": false, "error": "Invalid upload filename"])
                return
            }
            let dirExpanded = (dirRaw as NSString).expandingTildeInPath
            let targetUploadPath = FileTransferService.joinPath(dirExpanded, nameRaw)
            guard !PeerFileAgentProtocol.isProtectedSecurityPath(dirExpanded),
                  !PeerFileAgentProtocol.isProtectedSecurityPath(targetUploadPath) else {
                Self.sendJSON(fd: fd, status: 403, reason: "Forbidden", payload: [
                    "ok": false,
                    "code": "PROTECTED_PATH",
                    "path": targetUploadPath,
                    "error": MacOSProtectedFolderAccess.protectedSecurityPathMessage(for: targetUploadPath)
                ])
                return
            }
            do {
                try FileManager.default.createDirectory(atPath: dirExpanded, withIntermediateDirectories: true)
            } catch {
                if MacOSProtectedFolderAccess.isPermissionError(error) {
                    Self.sendJSON(fd: fd, status: 403, reason: "Forbidden", payload: [
                        "ok": false,
                        "code": "MACOS_PERMISSION_DENIED",
                        "path": dirExpanded,
                        "error": MacOSProtectedFolderAccess.friendlyPermissionMessage(for: dirExpanded, isRemote: true)
                    ])
                    return
                }
            }

            let existing = (try? FileManager.default.contentsOfDirectory(atPath: dirExpanded)) ?? []
            let existingSet = Set(existing)
            var finalName = nameRaw
            if existingSet.contains(where: { $0.caseInsensitiveCompare(nameRaw) == .orderedSame }) {
                switch policy {
                case .skip:
                    // Drain body if small or just close cleanly after response
                    Self.sendJSON(fd: fd, status: 200, reason: "OK", payload: [
                        "ok": true,
                        "path": FileTransferService.joinPath(dirExpanded, nameRaw),
                        "bytes": 0,
                        "skipped": true
                    ])
                    return
                case .rename:
                    finalName = PeerFileAgentProtocol.makeNonCollidingName(
                        originalName: nameRaw,
                        isDirectory: false,
                        existingNames: existingSet
                    )
                case .overwrite:
                    break
                }
            }

            let finalPath = FileTransferService.joinPath(dirExpanded, finalName)
            let partPath = FileTransferService.joinPath(dirExpanded, ".nodedeck-part-\(UUID().uuidString.prefix(8))")
            errno = 0
            let created = FileManager.default.createFile(atPath: partPath, contents: nil)
            let createErrno = errno
            guard created, let handle = FileHandle(forWritingAtPath: partPath) else {
                if MacOSProtectedFolderAccess.isPOSIXPermissionErrno(createErrno)
                    || MacOSProtectedFolderAccess.isTCCProtectedPath(dirExpanded) {
                    Self.sendJSON(fd: fd, status: 403, reason: "Forbidden", payload: [
                        "ok": false,
                        "code": "MACOS_PERMISSION_DENIED",
                        "path": dirExpanded,
                        "error": MacOSProtectedFolderAccess.friendlyPermissionMessage(for: dirExpanded, isRemote: true)
                    ])
                } else {
                    Self.sendJSON(fd: fd, status: 500, reason: "Internal Server Error", payload: [
                        "ok": false,
                        "error": "Failed to create destination file (errno \(createErrno))"
                    ])
                }
                return
            }

            var written: UInt64 = 0
            var failed = false
            if !initialBody.isEmpty {
                let take = Int(min(UInt64(initialBody.count), contentLength))
                if take > 0 {
                    do {
                        try handle.write(contentsOf: initialBody.prefix(take))
                        written += UInt64(take)
                    } catch {
                        failed = true
                    }
                }
            }
            var ioBuf = [UInt8](repeating: 0, count: 64 * 1024)
            while !failed && written < contentLength {
                let toRead = Int(min(UInt64(ioBuf.count), contentLength - written))
                let n = Darwin.read(fd, &ioBuf, toRead)
                if n <= 0 {
                    failed = true
                    break
                }
                do {
                    try handle.write(contentsOf: Data(bytes: ioBuf, count: n))
                    written += UInt64(n)
                } catch {
                    failed = true
                    break
                }
            }
            try? handle.close()

            if failed || written != contentLength {
                try? FileManager.default.removeItem(atPath: partPath)
                Self.sendJSON(fd: fd, status: 400, reason: "Bad Request", payload: ["ok": false, "error": "Incomplete upload stream"])
                return
            }

            do {
                if FileManager.default.fileExists(atPath: finalPath) {
                    try FileManager.default.removeItem(atPath: finalPath)
                }
                try FileManager.default.moveItem(atPath: partPath, toPath: finalPath)
                Self.sendJSON(fd: fd, status: 200, reason: "OK", payload: [
                    "ok": true, "path": finalPath, "bytes": written, "skipped": false
                ])
            } catch {
                try? FileManager.default.removeItem(atPath: partPath)
                Self.sendJSON(fd: fd, status: 500, reason: "Internal Server Error", payload: ["ok": false, "error": error.localizedDescription])
            }

        case ("GET", "/peer/v1/download"):
            guard let reqPath = query["path"], !reqPath.isEmpty else {
                Self.sendJSON(fd: fd, status: 400, reason: "Bad Request", payload: ["ok": false, "error": "Missing path"])
                return
            }
            guard !PeerFileAgentProtocol.isProtectedSecurityPath(reqPath) else {
                Self.sendJSON(fd: fd, status: 403, reason: "Forbidden", payload: [
                    "ok": false,
                    "code": "PROTECTED_PATH",
                    "path": reqPath,
                    "error": MacOSProtectedFolderAccess.protectedSecurityPathMessage(for: reqPath)
                ])
                return
            }
            let expanded = (reqPath as NSString).expandingTildeInPath
            var isDir: ObjCBool = false
            let exists = FileManager.default.fileExists(atPath: expanded, isDirectory: &isDir)
            if !exists {
                // Distinguish macOS TCC permission denial on parent folder from genuine missing file
                var st = stat()
                errno = 0
                let statRc = stat(expanded, &st)
                let statErr = errno
                if statRc != 0 && MacOSProtectedFolderAccess.isPOSIXPermissionErrno(statErr) {
                    Self.sendJSON(fd: fd, status: 403, reason: "Forbidden", payload: [
                        "ok": false,
                        "code": "MACOS_PERMISSION_DENIED",
                        "path": expanded,
                        "error": MacOSProtectedFolderAccess.friendlyPermissionMessage(for: expanded, isRemote: true)
                    ])
                } else {
                    Self.sendJSON(fd: fd, status: 404, reason: "Not Found", payload: ["ok": false, "error": "File not found"])
                }
                return
            }
            if isDir.boolValue {
                Self.sendJSON(fd: fd, status: 400, reason: "Bad Request", payload: ["ok": false, "error": "Path is a directory"])
                return
            }
            let fileSize: UInt64
            let handle: FileHandle
            do {
                let attrs = try FileManager.default.attributesOfItem(atPath: expanded)
                fileSize = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
                handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: expanded))
            } catch {
                if MacOSProtectedFolderAccess.isPermissionError(error)
                    || MacOSProtectedFolderAccess.isTCCProtectedPath(expanded) {
                    Self.sendJSON(fd: fd, status: 403, reason: "Forbidden", payload: [
                        "ok": false,
                        "code": "MACOS_PERMISSION_DENIED",
                        "path": expanded,
                        "error": MacOSProtectedFolderAccess.friendlyPermissionMessage(for: expanded, isRemote: true)
                    ])
                } else {
                    Self.sendJSON(fd: fd, status: 400, reason: "Bad Request", payload: ["ok": false, "error": error.localizedDescription])
                }
                return
            }
            defer { try? handle.close() }
            let respHeader = "HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\nContent-Length: \(fileSize)\r\nConnection: close\r\n\r\n"
            guard Self.writeAll(fd: fd, data: Data(respHeader.utf8)) else { return }
            while true {
                let data = (try? handle.read(upToCount: 64 * 1024)) ?? Data()
                if data.isEmpty { break }
                if !Self.writeAll(fd: fd, data: data) { break }
            }

        default:
            Self.sendJSON(fd: fd, status: 404, reason: "Not Found", payload: ["ok": false, "error": "Unknown endpoint"])
        }
    }

    private static func readExactBody(fd: Int32, initial: Data, length: UInt64) -> Data? {
        var out = Data()
        out.reserveCapacity(Int(length))
        if !initial.isEmpty {
            out.append(initial.prefix(Int(length)))
        }
        var buf = [UInt8](repeating: 0, count: 16 * 1024)
        while UInt64(out.count) < length {
            let need = Int(min(UInt64(buf.count), length - UInt64(out.count)))
            let n = Darwin.read(fd, &buf, need)
            if n <= 0 { return nil }
            out.append(buf, count: n)
        }
        return out
    }

    @discardableResult
    private static func writeAll(fd: Int32, data: Data) -> Bool {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return true }
            var offset = 0
            while offset < data.count {
                let w = Darwin.write(fd, base.advanced(by: offset), data.count - offset)
                if w <= 0 {
                    if errno == EINTR { continue }
                    return false
                }
                offset += w
            }
            return true
        }
    }

    private static func sendJSON(fd: Int32, status: Int, reason: String, payload: [String: Any]) {
        let body = (try? JSONSerialization.data(withJSONObject: payload)) ?? Data("{\"ok\":false}".utf8)
        sendRawJSON(fd: fd, status: status, reason: reason, data: body)
    }

    private static func sendRawJSON(fd: Int32, status: Int, reason: String, data: Data) {
        let header = "HTTP/1.1 \(status) \(reason)\r\nContent-Type: application/json\r\nContent-Length: \(data.count)\r\nConnection: close\r\n\r\n"
        _ = writeAll(fd: fd, data: Data(header.utf8))
        _ = writeAll(fd: fd, data: data)
    }
}

/// Streaming client for the Zero-SSH Peer File Agent (TCP 48025).
public enum PeerFileTransferClient {
    private static func connectTCP(host: String, port: Int, timeoutMs: Int32 = 1500) -> Int32 {
        guard !host.isEmpty, port > 0 && port <= 65535 else { return -1 }
        var hints = addrinfo(
            ai_flags: 0, ai_family: AF_INET, ai_socktype: SOCK_STREAM, ai_protocol: IPPROTO_TCP,
            ai_addrlen: 0, ai_canonname: nil, ai_addr: nil, ai_next: nil
        )
        var res: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, String(port), &hints, &res) == 0, let addr = res else { return -1 }
        defer { freeaddrinfo(addr) }

        let fd = socket(addr.pointee.ai_family, addr.pointee.ai_socktype, addr.pointee.ai_protocol)
        guard fd >= 0 else { return -1 }
        var noSig: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSig, socklen_t(MemoryLayout<Int32>.size))

        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)

        let rc = Darwin.connect(fd, addr.pointee.ai_addr, addr.pointee.ai_addrlen)
        if rc != 0 {
            if errno != EINPROGRESS {
                Darwin.close(fd)
                return -1
            }
            var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            guard poll(&pfd, 1, timeoutMs) > 0 else {
                Darwin.close(fd)
                return -1
            }
            var soErr: Int32 = 0
            var soLen = socklen_t(MemoryLayout<Int32>.size)
            guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &soErr, &soLen) == 0, soErr == 0 else {
                Darwin.close(fd)
                return -1
            }
        }
        // Switch back to blocking mode with sensible socket read/write timeouts
        _ = fcntl(fd, F_SETFL, flags)
        var tv = timeval(tv_sec: 15, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        return fd
    }

    private static func writeAll(fd: Int32, data: Data) -> Bool {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return true }
            var offset = 0
            while offset < data.count {
                let w = Darwin.write(fd, base.advanced(by: offset), data.count - offset)
                if w <= 0 {
                    if errno == EINTR { continue }
                    return false
                }
                offset += w
            }
            return true
        }
    }

    private static func readHTTPResponseHeaders(fd: Int32) -> (status: Int, contentLength: UInt64?, initialBody: Data)? {
        var buf = Data()
        var tmp = [UInt8](repeating: 0, count: 4096)
        let sep = Data([0x0d, 0x0a, 0x0d, 0x0a])
        var sepRange: Range<Data.Index>? = nil
        while sepRange == nil {
            let n = Darwin.read(fd, &tmp, tmp.count)
            if n <= 0 { return nil }
            buf.append(tmp, count: n)
            sepRange = buf.range(of: sep)
            if buf.count > 64 * 1024 { return nil }
        }
        guard let range = sepRange,
              let headerStr = String(data: buf.subdata(in: 0..<range.lowerBound), encoding: .utf8) else {
            return nil
        }
        let lines = headerStr.components(separatedBy: "\r\n")
        let statusParts = (lines.first ?? "").split(separator: " ")
        let status = statusParts.count >= 2 ? (Int(statusParts[1]) ?? 0) : 0
        var cl: UInt64? = nil
        for line in lines.dropFirst() {
            if let colon = line.firstIndex(of: ":") {
                let k = String(line[..<colon]).trimmingCharacters(in: .whitespaces).lowercased()
                if k == "content-length" {
                    cl = UInt64(String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces))
                }
            }
        }
        return (status, cl, buf.subdata(in: range.upperBound..<buf.endIndex))
    }

    private static func jsonRequest(
        host: String,
        port: Int = PeerFileAgentProtocol.defaultPort,
        authToken: String,
        clientToken: String = "",
        method: String,
        path: String,
        body: [String: Any]? = nil,
        timeoutMs: Int32 = 1500
    ) throws -> Data {
        guard !authToken.isEmpty else {
            throw FileTransferError.transferFailed("Missing mesh auth token")
        }
        let fd = connectTCP(host: host, port: port, timeoutMs: timeoutMs)
        guard fd >= 0 else {
            throw FileTransferError.transferFailed("Peer File Agent unreachable at \(host):\(port)")
        }
        defer { Darwin.close(fd) }

        let bodyData = try body.map { try JSONSerialization.data(withJSONObject: $0) } ?? Data()
        var req = "\(method) \(path) HTTP/1.1\r\nHost: \(host):\(port)\r\nX-NodeDeck-Mesh-Auth: \(authToken)\r\nConnection: close\r\n"
        if !clientToken.isEmpty {
            req += "X-NodeDeck-Client-Token: \(clientToken)\r\n"
        }
        if body != nil {
            req += "Content-Type: application/json\r\nContent-Length: \(bodyData.count)\r\n"
        }
        req += "\r\n"
        guard writeAll(fd: fd, data: Data(req.utf8)),
              (bodyData.isEmpty || writeAll(fd: fd, data: bodyData)) else {
            throw FileTransferError.transferFailed("Failed to send Peer File Agent request")
        }
        guard let (status, cl, initial) = readHTTPResponseHeaders(fd: fd) else {
            throw FileTransferError.invalidResponse("Empty response from Peer File Agent")
        }
        var out = initial
        var tmp = [UInt8](repeating: 0, count: 16 * 1024)
        while true {
            if let cl, UInt64(out.count) >= cl { break }
            let n = Darwin.read(fd, &tmp, tmp.count)
            if n <= 0 { break }
            out.append(tmp, count: n)
        }
        if status < 200 || status >= 300 {
            if let obj = try? JSONSerialization.jsonObject(with: out) as? [String: Any] {
                let code = (obj["code"] as? String) ?? ""
                let err = (obj["error"] as? String) ?? "Peer File Agent HTTP \(status)"
                let errPath = (obj["path"] as? String) ?? ""
                if code == "MACOS_PERMISSION_DENIED" {
                    throw FileTransferError.permissionDenied(path: errPath, isRemote: true, message: err)
                }
                if code == "PROTECTED_PATH" {
                    throw FileTransferError.protectedSecurityPath(path: errPath, message: err)
                }
                throw FileTransferError.transferFailed(err)
            }
            throw FileTransferError.transferFailed("Peer File Agent HTTP \(status)")
        }
        return out
    }

    public static func ping(
        host: String,
        port: Int = PeerFileAgentProtocol.defaultPort,
        authToken: String,
        clientToken: String = "",
        timeoutMs: Int32 = 900
    ) async -> PeerFileAgentPing? {
        guard !host.isEmpty, !authToken.isEmpty else { return nil }
        return await Task.detached(priority: .utility) {
            guard let data = try? jsonRequest(
                host: host, port: port, authToken: authToken, clientToken: clientToken,
                method: "GET", path: "/peer/v1/ping", timeoutMs: timeoutMs
            ) else { return nil }
            return try? JSONDecoder().decode(PeerFileAgentPing.self, from: data)
        }.value
    }

    /// Authenticates this client against a remote host using that host's local Access Password,
    /// pairing ONLY this client's Sunshine certificate and returning a `client_token`.
    public static func authorize(
        host: String,
        port: Int = PeerFileAgentProtocol.defaultPort,
        authToken: String,
        password: String,
        clientId: String,
        deviceName: String,
        uniqueId: String,
        certPem: String,
        remember: Bool,
        timeoutMs: Int32 = 5000
    ) async -> PeerAuthorizeResponse {
        guard !host.isEmpty, !authToken.isEmpty else {
            return PeerAuthorizeResponse(ok: false, client_token: nil, sunshine_paired: nil, error: "未登录或主机地址无效", code: "INVALID_ARGS")
        }
        return await Task.detached(priority: .userInitiated) {
            let fd = connectTCP(host: host, port: port, timeoutMs: timeoutMs)
            guard fd >= 0 else {
                return PeerAuthorizeResponse(ok: false, client_token: nil, sunshine_paired: nil, error: "无法连接远端主机的访问验证服务 (\(host):\(port))", code: "UNREACHABLE")
            }
            defer { Darwin.close(fd) }
            let payload: [String: Any] = [
                "password": password,
                "client_id": clientId,
                "device_name": deviceName,
                "unique_id": uniqueId,
                "cert_pem": certPem,
                "remember": remember
            ]
            guard let bodyData = try? JSONSerialization.data(withJSONObject: payload) else {
                return PeerAuthorizeResponse(ok: false, client_token: nil, sunshine_paired: nil, error: "编码请求失败", code: "ENCODE_ERR")
            }
            let req = "POST /peer/v1/authorize HTTP/1.1\r\nHost: \(host):\(port)\r\nX-NodeDeck-Mesh-Auth: \(authToken)\r\nContent-Type: application/json\r\nContent-Length: \(bodyData.count)\r\nConnection: close\r\n\r\n"
            guard writeAll(fd: fd, data: Data(req.utf8)), writeAll(fd: fd, data: bodyData),
                  let (status, cl, initial) = readHTTPResponseHeaders(fd: fd) else {
                return PeerAuthorizeResponse(ok: false, client_token: nil, sunshine_paired: nil, error: "验证请求通信失败", code: "IO_ERR")
            }
            var out = initial
            var tmp = [UInt8](repeating: 0, count: 4096)
            while true {
                if let cl, UInt64(out.count) >= cl { break }
                let n = Darwin.read(fd, &tmp, tmp.count)
                if n <= 0 { break }
                out.append(tmp, count: n)
            }
            if let decoded = try? JSONDecoder().decode(PeerAuthorizeResponse.self, from: out) {
                return decoded
            }
            return PeerAuthorizeResponse(ok: status >= 200 && status < 300, client_token: nil, sunshine_paired: nil, error: "验证响应无效 (HTTP \(status))", code: "HTTP_\(status)")
        }.value
    }

    @discardableResult
    public static func rememberSession(
        host: String,
        port: Int = PeerFileAgentProtocol.defaultPort,
        authToken: String,
        clientToken: String,
        timeoutMs: Int32 = 2500
    ) async -> Bool {
        guard !host.isEmpty, !authToken.isEmpty, !clientToken.isEmpty else { return false }
        return await Task.detached(priority: .userInitiated) {
            (try? jsonRequest(
                host: host, port: port, authToken: authToken, clientToken: clientToken,
                method: "POST", path: "/peer/v1/remember", body: [:], timeoutMs: timeoutMs
            )) != nil
        }.value
    }

    @discardableResult
    public static func revokeSelf(
        host: String,
        port: Int = PeerFileAgentProtocol.defaultPort,
        authToken: String,
        clientToken: String,
        timeoutMs: Int32 = 2500
    ) async -> Bool {
        guard !host.isEmpty, !authToken.isEmpty, !clientToken.isEmpty else { return false }
        return await Task.detached(priority: .utility) {
            (try? jsonRequest(
                host: host, port: port, authToken: authToken, clientToken: clientToken,
                method: "POST", path: "/peer/v1/revoke_self", body: [:], timeoutMs: timeoutMs
            )) != nil
        }.value
    }

    private struct PeerListResponse: Decodable {
        let ok: Bool
        let cwd: String
        let entries: [FileTransferEntry]
    }

    public static func listDirectory(
        host: String,
        port: Int = PeerFileAgentProtocol.defaultPort,
        authToken: String,
        clientToken: String = "",
        path: String
    ) async throws -> (cwd: String, entries: [FileTransferEntry]) {
        try await Task.detached(priority: .userInitiated) {
            let data = try jsonRequest(
                host: host, port: port, authToken: authToken, clientToken: clientToken,
                method: "POST", path: "/peer/v1/list", body: ["path": path], timeoutMs: 3000
            )
            let parsed = try JSONDecoder().decode(PeerListResponse.self, from: data)
            return (parsed.cwd, parsed.entries)
        }.value
    }

    public static func createDirectory(
        host: String,
        port: Int = PeerFileAgentProtocol.defaultPort,
        authToken: String,
        clientToken: String = "",
        path: String
    ) async throws {
        try await Task.detached(priority: .userInitiated) {
            _ = try jsonRequest(
                host: host, port: port, authToken: authToken, clientToken: clientToken,
                method: "POST", path: "/peer/v1/mkdir", body: ["path": path], timeoutMs: 3000
            )
        }.value
    }

    public static func deleteItem(
        host: String,
        port: Int = PeerFileAgentProtocol.defaultPort,
        authToken: String,
        clientToken: String = "",
        path: String
    ) async throws {
        try await Task.detached(priority: .userInitiated) {
            _ = try jsonRequest(
                host: host, port: port, authToken: authToken, clientToken: clientToken,
                method: "POST", path: "/peer/v1/delete", body: ["path": path], timeoutMs: 5000
            )
        }.value
    }

    private struct PeerClipboardSetResponse: Decodable {
        let ok: Bool
        let hash: String?
    }

    /// Reads the remote peer's clipboard over Zero-SSH TCP 48025.
    /// Pass `sinceHash` to skip transferring payload when remote clipboard is unchanged.
    public static func getClipboard(
        host: String,
        port: Int = PeerFileAgentProtocol.defaultPort,
        authToken: String,
        clientToken: String = "",
        sinceHash: String? = nil,
        timeoutMs: Int32 = 1200
    ) async throws -> PeerClipboardResponse {
        try await Task.detached(priority: .utility) {
            let path: String
            if let since = sinceHash, !since.isEmpty {
                path = "/peer/v1/clipboard?since=\(urlQueryEncode(since))"
            } else {
                path = "/peer/v1/clipboard"
            }
            let data = try jsonRequest(
                host: host, port: port, authToken: authToken, clientToken: clientToken,
                method: "GET", path: path, timeoutMs: timeoutMs
            )
            return try JSONDecoder().decode(PeerClipboardResponse.self, from: data)
        }.value
    }

    /// Writes plain UTF-8 text to the remote peer's clipboard over Zero-SSH TCP 48025.
    @discardableResult
    public static func setClipboard(
        host: String,
        port: Int = PeerFileAgentProtocol.defaultPort,
        authToken: String,
        clientToken: String = "",
        text: String,
        timeoutMs: Int32 = 1800
    ) async throws -> String {
        guard text.utf8.count <= PeerFileAgentProtocol.maxClipboardBytes else {
            throw FileTransferError.transferFailed("Clipboard text exceeds 256 KB limit")
        }
        return try await Task.detached(priority: .userInitiated) {
            let data = try jsonRequest(
                host: host, port: port, authToken: authToken, clientToken: clientToken,
                method: "POST", path: "/peer/v1/clipboard",
                body: ["text": text],
                timeoutMs: timeoutMs
            )
            let resp = try JSONDecoder().decode(PeerClipboardSetResponse.self, from: data)
            return resp.hash ?? PeerFileAgentProtocol.clipboardHash(text)
        }.value
    }

    /// Toggles remote host privacy screen over Zero-SSH TCP 48025.
    public static func setPrivacyScreen(
        host: String,
        port: Int = PeerFileAgentProtocol.defaultPort,
        authToken: String,
        clientToken: String = "",
        enabled: Bool,
        timeoutMs: Int32 = 4000
    ) async throws -> DisplayPrivacyStatus {
        try await Task.detached(priority: .userInitiated) {
            let data = try jsonRequest(
                host: host, port: port, authToken: authToken, clientToken: clientToken,
                method: "POST", path: "/peer/v1/privacy",
                body: ["enabled": enabled],
                timeoutMs: timeoutMs
            )
            return try JSONDecoder().decode(DisplayPrivacyStatus.self, from: data)
        }.value
    }

    /// Queries remote host display & virtual display capability/status over Zero-SSH TCP 48025.
    public static func getDisplayStatus(
        host: String,
        port: Int = PeerFileAgentProtocol.defaultPort,
        authToken: String,
        clientToken: String = "",
        timeoutMs: Int32 = 4000
    ) async throws -> DisplayPrivacyStatus {
        try await Task.detached(priority: .userInitiated) {
            let data = try jsonRequest(
                host: host, port: port, authToken: authToken, clientToken: clientToken,
                method: "GET", path: "/peer/v1/display/status",
                body: nil,
                timeoutMs: timeoutMs
            )
            return try JSONDecoder().decode(DisplayPrivacyStatus.self, from: data)
        }.value
    }

    /// Enables, repositions, or disables a virtual display (extended secondary screen or isolated privacy display)
    /// on the remote host over Zero-SSH TCP 48025.
    public static func setVirtualDisplay(
        host: String,
        port: Int = PeerFileAgentProtocol.defaultPort,
        authToken: String,
        clientToken: String = "",
        enabled: Bool,
        width: Int = 1920,
        height: Int = 1200,
        fps: Int = 60,
        hiDPI: Bool = true,
        mode: VirtualDisplayMode = .isolated,
        placement: VirtualDisplayPlacement = .right,
        timeoutMs: Int32 = 30000
    ) async throws -> DisplayPrivacyStatus {
        try await Task.detached(priority: .userInitiated) {
            let data = try jsonRequest(
                host: host, port: port, authToken: authToken, clientToken: clientToken,
                method: "POST", path: "/peer/v1/virtual-display",
                body: [
                    "enabled": enabled,
                    "mode": mode.rawValue,
                    "placement": placement.rawValue,
                    "width": width,
                    "height": height,
                    "fps": fps,
                    "hidpi": hiDPI
                ],
                timeoutMs: timeoutMs
            )
            return try JSONDecoder().decode(DisplayPrivacyStatus.self, from: data)
        }.value
    }

    private struct PeerUploadResponse: Decodable {
        let ok: Bool
        let path: String
        let bytes: UInt64
        let skipped: Bool?
    }

    private static func urlQueryEncode(_ s: String) -> String {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "&=?+#")
        return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s
    }

    private static func uploadSingleFile(
        host: String,
        port: Int,
        authToken: String,
        clientToken: String = "",
        localFilePath: String,
        remoteDir: String,
        remoteName: String,
        conflict: FileConflictPolicy,
        baseOffset: UInt64,
        aggregateTotal: UInt64,
        startedAt: Date,
        cancelToken: FileTransferCancellationToken?,
        onProgress: (@Sendable (FileTransferProgress) -> Void)?
    ) throws -> FileTransferOutcome {
        if cancelToken?.isCancelled == true {
            throw FileTransferError.cancelled
        }
        let attrs = try FileManager.default.attributesOfItem(atPath: localFilePath)
        let fileSize = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
        if conflict == .skip {
            let destPath = FileTransferService.joinPath(remoteDir, remoteName)
            if let statData = try? jsonRequest(
                host: host, port: port, authToken: authToken, clientToken: clientToken,
                method: "POST", path: "/peer/v1/stat", body: ["path": destPath], timeoutMs: 3000
            ),
               let st = try? JSONDecoder().decode(PeerStatResponse.self, from: statData),
               st.exists {
                return FileTransferOutcome(finalPath: destPath, bytesTransferred: 0, skipped: true)
            }
        }
        let handle: FileHandle
        do {
            handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: localFilePath))
        } catch {
            if MacOSProtectedFolderAccess.isPermissionError(error)
                || MacOSProtectedFolderAccess.isTCCProtectedPath(localFilePath) {
                throw FileTransferError.permissionDenied(
                    path: localFilePath,
                    isRemote: false,
                    message: MacOSProtectedFolderAccess.friendlyPermissionMessage(for: localFilePath, isRemote: false)
                )
            }
            throw FileTransferError.transferFailed("无法读取本地文件: \(localFilePath) (\(error.localizedDescription))")
        }
        defer { try? handle.close() }

        let fd = connectTCP(host: host, port: port, timeoutMs: 4000)
        guard fd >= 0 else {
            throw FileTransferError.transferFailed("Peer File Agent 连接失败 (\(host):\(port))")
        }
        cancelToken?.registerSocket(fd)
        defer {
            cancelToken?.clearSocket()
            Darwin.close(fd)
        }

        let target = "/peer/v1/upload?dir=\(urlQueryEncode(remoteDir))&name=\(urlQueryEncode(remoteName))&conflict=\(conflict.rawValue)"
        var reqHeader = "POST \(target) HTTP/1.1\r\nHost: \(host):\(port)\r\nX-NodeDeck-Mesh-Auth: \(authToken)\r\n"
        if !clientToken.isEmpty {
            reqHeader += "X-NodeDeck-Client-Token: \(clientToken)\r\n"
        }
        reqHeader += "Content-Type: application/octet-stream\r\nContent-Length: \(fileSize)\r\nConnection: close\r\n\r\n"
        guard writeAll(fd: fd, data: Data(reqHeader.utf8)) else {
            throw cancelToken?.isCancelled == true ? FileTransferError.cancelled : FileTransferError.transferFailed("上传请求发送失败")
        }

        var sent: UInt64 = 0
        var lastReport = Date.distantPast
        while sent < fileSize {
            if cancelToken?.isCancelled == true {
                throw FileTransferError.cancelled
            }
            let chunk = (try? handle.read(upToCount: 64 * 1024)) ?? Data()
            if chunk.isEmpty { break }
            if !writeAll(fd: fd, data: chunk) {
                throw cancelToken?.isCancelled == true ? FileTransferError.cancelled : FileTransferError.transferFailed("上传流中断")
            }
            sent += UInt64(chunk.count)
            let now = Date()
            if now.timeIntervalSince(lastReport) >= 0.08 || sent >= fileSize {
                lastReport = now
                let elapsed = max(0.05, now.timeIntervalSince(startedAt))
                let aggSent = baseOffset + sent
                onProgress?(FileTransferProgress(
                    bytesTransferred: aggSent,
                    totalBytes: max(aggregateTotal, aggSent),
                    speedBytesPerSec: Double(aggSent) / elapsed
                ))
            }
        }

        guard let (status, cl, initial) = readHTTPResponseHeaders(fd: fd) else {
            throw cancelToken?.isCancelled == true ? FileTransferError.cancelled : FileTransferError.invalidResponse("远端未返回上传结果")
        }
        var respData = initial
        var tmp = [UInt8](repeating: 0, count: 4096)
        while true {
            if let cl, UInt64(respData.count) >= cl { break }
            let n = Darwin.read(fd, &tmp, tmp.count)
            if n <= 0 { break }
            respData.append(tmp, count: n)
        }
        guard status >= 200 && status < 300,
              let parsed = try? JSONDecoder().decode(PeerUploadResponse.self, from: respData),
              parsed.ok else {
            if let obj = try? JSONSerialization.jsonObject(with: respData) as? [String: Any] {
                let code = (obj["code"] as? String) ?? ""
                let err = (obj["error"] as? String) ?? "远端接收失败 (HTTP \(status))"
                let errPath = (obj["path"] as? String) ?? remoteDir
                if code == "MACOS_PERMISSION_DENIED" {
                    throw FileTransferError.permissionDenied(path: errPath, isRemote: true, message: err)
                }
                if code == "PROTECTED_PATH" {
                    throw FileTransferError.protectedSecurityPath(path: errPath, message: err)
                }
                throw FileTransferError.transferFailed(err)
            }
            throw FileTransferError.transferFailed("远端接收失败 (HTTP \(status))")
        }
        return FileTransferOutcome(finalPath: parsed.path, bytesTransferred: parsed.bytes, skipped: parsed.skipped ?? false)
    }

    private static func collectLocalDirectoryTree(
        at localPath: String
    ) throws -> (subdirs: [String], files: [(local: String, relDir: String, name: String, size: UInt64)]) {
        var files: [(local: String, relDir: String, name: String, size: UInt64)] = []
        var subdirs: [String] = []
        let baseURL = URL(fileURLWithPath: localPath).standardizedFileURL
        // Fail fast if macOS TCC blocks listing the root folder itself (prevents silent 0-file upload!)
        do {
            _ = try FileManager.default.contentsOfDirectory(atPath: baseURL.path)
        } catch {
            if MacOSProtectedFolderAccess.isPermissionError(error)
                || MacOSProtectedFolderAccess.isTCCProtectedPath(baseURL.path) {
                throw FileTransferError.permissionDenied(
                    path: baseURL.path,
                    isRemote: false,
                    message: MacOSProtectedFolderAccess.friendlyPermissionMessage(for: baseURL.path, isRemote: false)
                )
            }
            throw error
        }

        var firstPermissionError: Error? = nil
        if let enumerator = FileManager.default.enumerator(
            at: baseURL,
            includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey],
            options: [],
            errorHandler: { url, err in
                if firstPermissionError == nil && MacOSProtectedFolderAccess.isPermissionError(err) {
                    firstPermissionError = FileTransferError.permissionDenied(
                        path: url.path,
                        isRemote: false,
                        message: MacOSProtectedFolderAccess.friendlyPermissionMessage(for: url.path, isRemote: false)
                    )
                }
                return true
            }
        ) {
            for case let fileURL as URL in enumerator {
                let rel = fileURL.path.replacingOccurrences(of: baseURL.path, with: "").trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                guard !rel.isEmpty else { continue }
                let vals = try? fileURL.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey])
                if vals?.isDirectory == true {
                    subdirs.append(rel)
                } else {
                    let parentRel = (rel as NSString).deletingLastPathComponent
                    let fname = fileURL.lastPathComponent
                    files.append((fileURL.path, parentRel, fname, UInt64(max(0, vals?.fileSize ?? 0))))
                }
            }
        }
        if let permErr = firstPermissionError, files.isEmpty && subdirs.isEmpty {
            throw permErr
        }
        return (subdirs, files)
    }

    public static func uploadItem(
        host: String,
        port: Int = PeerFileAgentProtocol.defaultPort,
        authToken: String,
        clientToken: String = "",
        localPath: String,
        remoteDir: String,
        conflict: FileConflictPolicy = .overwrite,
        cancelToken: FileTransferCancellationToken? = nil,
        onProgress: (@Sendable (FileTransferProgress) -> Void)? = nil
    ) async throws -> FileTransferOutcome {
        try await Task.detached(priority: .userInitiated) {
            let startedAt = Date()
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: localPath, isDirectory: &isDir) else {
                throw FileTransferError.transferFailed("本地文件不存在: \(localPath)")
            }
            let itemName = FileTransferService.baseName(of: localPath)
            if !isDir.boolValue {
                let attrs = try? FileManager.default.attributesOfItem(atPath: localPath)
                let size = (attrs?[.size] as? NSNumber)?.uint64Value ?? 0
                return try uploadSingleFile(
                    host: host, port: port, authToken: authToken, clientToken: clientToken,
                    localFilePath: localPath, remoteDir: remoteDir, remoteName: itemName,
                    conflict: conflict, baseOffset: 0, aggregateTotal: size,
                    startedAt: startedAt, cancelToken: cancelToken, onProgress: onProgress
                )
            }

            // Verify local folder is readable BEFORE creating an empty remote folder!
            let (subdirs, files) = try collectLocalDirectoryTree(at: localPath)

            // Recursive folder upload over Peer File Agent
            let remoteListData = try jsonRequest(
                host: host, port: port, authToken: authToken, clientToken: clientToken,
                method: "POST", path: "/peer/v1/list", body: ["path": remoteDir], timeoutMs: 3000
            )
            let remoteEntries = (try? JSONDecoder().decode(PeerListResponse.self, from: remoteListData))?.entries ?? []
            let existingNames = Set(remoteEntries.map(\.name))
            var targetFolderName = itemName
            if existingNames.contains(where: { $0.caseInsensitiveCompare(itemName) == .orderedSame }) {
                switch conflict {
                case .skip:
                    return FileTransferOutcome(finalPath: FileTransferService.joinPath(remoteDir, itemName), bytesTransferred: 0, skipped: true)
                case .rename:
                    targetFolderName = PeerFileAgentProtocol.makeNonCollidingName(originalName: itemName, isDirectory: true, existingNames: existingNames)
                case .overwrite:
                    break
                }
            }
            let rootRemoteDir = FileTransferService.joinPath(remoteDir, targetFolderName)
            _ = try jsonRequest(host: host, port: port, authToken: authToken, clientToken: clientToken, method: "POST", path: "/peer/v1/mkdir", body: ["path": rootRemoteDir], timeoutMs: 3000)

            for sd in subdirs {
                if cancelToken?.isCancelled == true { throw FileTransferError.cancelled }
                var cur = rootRemoteDir
                for part in sd.split(separator: "/") {
                    cur = FileTransferService.joinPath(cur, String(part))
                }
                _ = try jsonRequest(host: host, port: port, authToken: authToken, clientToken: clientToken, method: "POST", path: "/peer/v1/mkdir", body: ["path": cur], timeoutMs: 3000)
            }

            let totalBytes = files.reduce(UInt64(0)) { $0 + $1.size }
            var offset: UInt64 = 0
            for f in files {
                if cancelToken?.isCancelled == true { throw FileTransferError.cancelled }
                var destDir = rootRemoteDir
                if !f.relDir.isEmpty {
                    for part in f.relDir.split(separator: "/") {
                        destDir = FileTransferService.joinPath(destDir, String(part))
                    }
                }
                _ = try uploadSingleFile(
                    host: host, port: port, authToken: authToken, clientToken: clientToken,
                    localFilePath: f.local, remoteDir: destDir, remoteName: f.name,
                    conflict: .overwrite, baseOffset: offset, aggregateTotal: totalBytes,
                    startedAt: startedAt, cancelToken: cancelToken, onProgress: onProgress
                )
                offset += f.size
            }
            return FileTransferOutcome(finalPath: rootRemoteDir, bytesTransferred: offset, skipped: false)
        }.value
    }

    private static func downloadSingleFile(
        host: String,
        port: Int,
        authToken: String,
        clientToken: String = "",
        remotePath: String,
        localDir: String,
        localName: String,
        conflict: FileConflictPolicy,
        baseOffset: UInt64,
        aggregateTotal: UInt64,
        startedAt: Date,
        cancelToken: FileTransferCancellationToken?,
        onProgress: (@Sendable (FileTransferProgress) -> Void)?
    ) throws -> FileTransferOutcome {
        if cancelToken?.isCancelled == true { throw FileTransferError.cancelled }
        do {
            try FileManager.default.createDirectory(atPath: localDir, withIntermediateDirectories: true)
        } catch {
            if MacOSProtectedFolderAccess.isPermissionError(error)
                || MacOSProtectedFolderAccess.isTCCProtectedPath(localDir) {
                throw FileTransferError.permissionDenied(
                    path: localDir,
                    isRemote: false,
                    message: MacOSProtectedFolderAccess.friendlyPermissionMessage(for: localDir, isRemote: false)
                )
            }
            throw error
        }
        let existing = Set((try? FileManager.default.contentsOfDirectory(atPath: localDir)) ?? [])
        var finalName = localName
        if existing.contains(where: { $0.caseInsensitiveCompare(localName) == .orderedSame }) {
            switch conflict {
            case .skip:
                return FileTransferOutcome(finalPath: FileTransferService.joinPath(localDir, localName), bytesTransferred: 0, skipped: true)
            case .rename:
                finalName = PeerFileAgentProtocol.makeNonCollidingName(originalName: localName, isDirectory: false, existingNames: existing)
            case .overwrite:
                break
            }
        }
        let finalPath = FileTransferService.joinPath(localDir, finalName)
        let partPath = FileTransferService.joinPath(localDir, ".nodedeck-dl-\(UUID().uuidString.prefix(8))")

        let fd = connectTCP(host: host, port: port, timeoutMs: 4000)
        guard fd >= 0 else {
            throw FileTransferError.transferFailed("Peer File Agent 连接失败 (\(host):\(port))")
        }
        cancelToken?.registerSocket(fd)
        defer {
            cancelToken?.clearSocket()
            Darwin.close(fd)
        }

        let target = "/peer/v1/download?path=\(urlQueryEncode(remotePath))"
        var req = "GET \(target) HTTP/1.1\r\nHost: \(host):\(port)\r\nX-NodeDeck-Mesh-Auth: \(authToken)\r\n"
        if !clientToken.isEmpty {
            req += "X-NodeDeck-Client-Token: \(clientToken)\r\n"
        }
        req += "Connection: close\r\n\r\n"
        guard writeAll(fd: fd, data: Data(req.utf8)) else {
            throw cancelToken?.isCancelled == true ? FileTransferError.cancelled : FileTransferError.transferFailed("下载请求发送失败")
        }
        guard let (status, cl, initial) = readHTTPResponseHeaders(fd: fd) else {
            throw cancelToken?.isCancelled == true ? FileTransferError.cancelled : FileTransferError.transferFailed("远端下载失败")
        }
        if status < 200 || status >= 300 {
            var errData = initial
            var tmp = [UInt8](repeating: 0, count: 4096)
            while errData.count < 64 * 1024 {
                if let cl, UInt64(errData.count) >= cl { break }
                let n = Darwin.read(fd, &tmp, tmp.count)
                if n <= 0 { break }
                errData.append(tmp, count: n)
            }
            if let obj = try? JSONSerialization.jsonObject(with: errData) as? [String: Any] {
                let code = (obj["code"] as? String) ?? ""
                let err = (obj["error"] as? String) ?? "远端下载失败 (HTTP \(status))"
                let errPath = (obj["path"] as? String) ?? remotePath
                if code == "MACOS_PERMISSION_DENIED" {
                    throw FileTransferError.permissionDenied(path: errPath, isRemote: true, message: err)
                }
                if code == "PROTECTED_PATH" {
                    throw FileTransferError.protectedSecurityPath(path: errPath, message: err)
                }
                throw FileTransferError.transferFailed(err)
            }
            throw cancelToken?.isCancelled == true ? FileTransferError.cancelled : FileTransferError.transferFailed("远端下载失败 (HTTP \(status))")
        }

        let expectedBytes = cl ?? 0
        let effTotal = max(aggregateTotal, baseOffset + expectedBytes)
        errno = 0
        let createdLocal = FileManager.default.createFile(atPath: partPath, contents: nil)
        let localErrno = errno
        guard createdLocal, let handle = FileHandle(forWritingAtPath: partPath) else {
            if MacOSProtectedFolderAccess.isPOSIXPermissionErrno(localErrno)
                || MacOSProtectedFolderAccess.isTCCProtectedPath(localDir) {
                throw FileTransferError.permissionDenied(
                    path: localDir,
                    isRemote: false,
                    message: MacOSProtectedFolderAccess.friendlyPermissionMessage(for: localDir, isRemote: false)
                )
            }
            throw FileTransferError.transferFailed("无法创建本地目标文件 (errno \(localErrno))")
        }

        var received: UInt64 = 0
        var failed = false
        if !initial.isEmpty {
            do {
                try handle.write(contentsOf: initial)
                received += UInt64(initial.count)
            } catch {
                failed = true
            }
        }
        var buf = [UInt8](repeating: 0, count: 64 * 1024)
        var lastReport = Date.distantPast
        while !failed {
            if let cl, received >= cl { break }
            if cancelToken?.isCancelled == true {
                failed = true
                break
            }
            let n = Darwin.read(fd, &buf, buf.count)
            if n == 0 { break }
            if n < 0 {
                if errno == EINTR { continue }
                failed = true
                break
            }
            do {
                try handle.write(contentsOf: Data(bytes: buf, count: n))
                received += UInt64(n)
            } catch {
                failed = true
                break
            }
            let now = Date()
            if now.timeIntervalSince(lastReport) >= 0.08 || (cl != nil && received >= cl!) {
                lastReport = now
                let elapsed = max(0.05, now.timeIntervalSince(startedAt))
                let agg = baseOffset + received
                onProgress?(FileTransferProgress(
                    bytesTransferred: agg,
                    totalBytes: max(effTotal, agg),
                    speedBytesPerSec: Double(agg) / elapsed
                ))
            }
        }
        try? handle.close()

        if cancelToken?.isCancelled == true {
            try? FileManager.default.removeItem(atPath: partPath)
            throw FileTransferError.cancelled
        }
        if failed || (cl != nil && received != cl!) {
            try? FileManager.default.removeItem(atPath: partPath)
            throw FileTransferError.transferFailed("下载流不完整")
        }
        if FileManager.default.fileExists(atPath: finalPath) {
            try FileManager.default.removeItem(atPath: finalPath)
        }
        try FileManager.default.moveItem(atPath: partPath, toPath: finalPath)
        return FileTransferOutcome(finalPath: finalPath, bytesTransferred: received, skipped: false)
    }

    private struct PeerStatResponse: Decodable {
        let ok: Bool
        let exists: Bool
        let is_dir: Bool
        let size: UInt64
    }

    public static func downloadItem(
        host: String,
        port: Int = PeerFileAgentProtocol.defaultPort,
        authToken: String,
        clientToken: String = "",
        remotePath: String,
        localDir: String,
        conflict: FileConflictPolicy = .overwrite,
        cancelToken: FileTransferCancellationToken? = nil,
        onProgress: (@Sendable (FileTransferProgress) -> Void)? = nil
    ) async throws -> FileTransferOutcome {
        try await Task.detached(priority: .userInitiated) {
            let startedAt = Date()
            let statData = try jsonRequest(
                host: host, port: port, authToken: authToken, clientToken: clientToken,
                method: "POST", path: "/peer/v1/stat", body: ["path": remotePath], timeoutMs: 3000
            )
            let st = try JSONDecoder().decode(PeerStatResponse.self, from: statData)
            guard st.exists else {
                throw FileTransferError.transferFailed("远端项目不存在: \(remotePath)")
            }
            let itemName = FileTransferService.baseName(of: remotePath)
            if !st.is_dir {
                return try downloadSingleFile(
                    host: host, port: port, authToken: authToken, clientToken: clientToken,
                    remotePath: remotePath, localDir: localDir, localName: itemName,
                    conflict: conflict, baseOffset: 0, aggregateTotal: st.size,
                    startedAt: startedAt, cancelToken: cancelToken, onProgress: onProgress
                )
            }

            // Recursive folder download over Peer File Agent
            try FileManager.default.createDirectory(atPath: localDir, withIntermediateDirectories: true)
            let existing = Set((try? FileManager.default.contentsOfDirectory(atPath: localDir)) ?? [])
            var folderName = itemName
            if existing.contains(where: { $0.caseInsensitiveCompare(itemName) == .orderedSame }) {
                switch conflict {
                case .skip:
                    return FileTransferOutcome(finalPath: FileTransferService.joinPath(localDir, itemName), bytesTransferred: 0, skipped: true)
                case .rename:
                    folderName = PeerFileAgentProtocol.makeNonCollidingName(originalName: itemName, isDirectory: true, existingNames: existing)
                case .overwrite:
                    break
                }
            }
            let rootLocalDir = FileTransferService.joinPath(localDir, folderName)
            try FileManager.default.createDirectory(atPath: rootLocalDir, withIntermediateDirectories: true)

            var queue: [(remote: String, local: String)] = [(remotePath, rootLocalDir)]
            var files: [(remote: String, localDir: String, name: String, size: UInt64)] = []
            while let cur = queue.first {
                queue.removeFirst()
                if cancelToken?.isCancelled == true { throw FileTransferError.cancelled }
                let listData = try jsonRequest(
                    host: host, port: port, authToken: authToken, clientToken: clientToken,
                    method: "POST", path: "/peer/v1/list", body: ["path": cur.remote], timeoutMs: 3000
                )
                let entries = (try? JSONDecoder().decode(PeerListResponse.self, from: listData))?.entries ?? []
                for e in entries {
                    if e.isDirectory {
                        let subLocal = FileTransferService.joinPath(cur.local, e.name)
                        try FileManager.default.createDirectory(atPath: subLocal, withIntermediateDirectories: true)
                        queue.append((e.path, subLocal))
                    } else {
                        files.append((e.path, cur.local, e.name, e.size))
                    }
                }
            }
            let totalBytes = files.reduce(UInt64(0)) { $0 + $1.size }
            var offset: UInt64 = 0
            for f in files {
                if cancelToken?.isCancelled == true { throw FileTransferError.cancelled }
                let out = try downloadSingleFile(
                    host: host, port: port, authToken: authToken, clientToken: clientToken,
                    remotePath: f.remote, localDir: f.localDir, localName: f.name,
                    conflict: .overwrite, baseOffset: offset, aggregateTotal: totalBytes,
                    startedAt: startedAt, cancelToken: cancelToken, onProgress: onProgress
                )
                offset += out.bytesTransferred
            }
            return FileTransferOutcome(finalPath: rootLocalDir, bytesTransferred: offset, skipped: false)
        }.value
    }
}
