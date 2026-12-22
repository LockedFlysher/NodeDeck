import CryptoKit
import Foundation

enum FileConflictPolicy: String, CaseIterable, Identifiable, Sendable {
    case overwrite
    case rename
    case skip

    var id: String { rawValue }
}

struct PeerPingResult: Sendable, Equatable {
    let hostname: String
    let platform: String
    let homeDir: String
    let rttMs: Int
    let authRequired: Bool
    let authorized: Bool
}

struct PeerAuthorizeResult: Sendable, Equatable {
    let ok: Bool
    let clientToken: String?
    let sunshinePaired: Bool
    let code: String
    let error: String?
}

struct PeerListResult: Sendable {
    let resolvedPath: String
    let homeDir: String
    let entries: [SFTPEntry]
}

struct PeerTransferProgress: Sendable, Equatable {
    let bytesTransferred: Int64
    let totalBytes: Int64
    let speedBytesPerSec: Double

    var fraction: Double {
        guard totalBytes > 0 else { return 0 }
        return min(max(Double(bytesTransferred) / Double(totalBytes), 0), 1)
    }
}

struct PeerUploadResult: Sendable {
    let finalPath: String
    let bytes: Int64
    let skipped: Bool
}

struct PeerClipboardSnapshot: Sendable, Equatable {
    let changed: Bool
    let text: String?
    let hash: String
    let empty: Bool
}

enum PeerFileError: LocalizedError {
    case invalidEndpoint
    case unauthorized
    case hostAuthRequired
    case macOSPermissionDenied(String)
    case protectedPath(String)
    case serverError(String)
    case cancelled

    var errorDescription: String? {
        switch self {
        case .invalidEndpoint:
            return "Invalid Peer File Agent address"
        case .unauthorized:
            return "Mesh file auth token rejected (sign in with the same NodeDeck account)"
        case .hostAuthRequired:
            return "需要输入此主机的访问密码后才能远程控制或访问文件"
        case .macOSPermissionDenied(let msg):
            return msg
        case .protectedPath(let msg):
            return msg
        case .serverError(let msg):
            return msg
        case .cancelled:
            return "Transfer cancelled"
        }
    }
}

/// Zero-SSH Peer File Transfer client implementing `/peer/v1` over TCP 48025 (LAN direct or EasyTier No-TUN forward).
/// Protocol-identical to macOS (`PeerFileTransfer.swift`), Windows/Linux (`peer_fs.rs`), and Android (`PeerFileClient.kt`).
final class PeerFileClient: @unchecked Sendable {
    static let shared = PeerFileClient()
    static let defaultPort = 48025
    static let maxClipboardBytes = 256 * 1024
    static let authHeader = "X-NodeDeck-Mesh-Auth"
    static let clientTokenHeader = "X-NodeDeck-Client-Token"

    private let quickSession: URLSession

    private init() {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 12
        cfg.timeoutIntervalForResource = 30
        cfg.waitsForConnectivity = false
        self.quickSession = URLSession(configuration: cfg)
    }

    static func deriveMeshToken(networkName: String, networkSecret: String) -> String {
        ffiDerivePeerAuthToken(networkName: networkName, networkSecret: networkSecret)
    }

    static func clipboardHash(_ text: String) -> String {
        ffiClipboardContentHash(text: text)
    }

    private func makeBaseURL(host: String, port: Int, path: String, queryItems: [URLQueryItem]? = nil) throws -> URL {
        var comps = URLComponents()
        comps.scheme = "http"
        comps.host = host
        comps.port = port
        comps.path = path
        if let queryItems, !queryItems.isEmpty {
            comps.queryItems = queryItems
        }
        guard let url = comps.url else { throw PeerFileError.invalidEndpoint }
        return url
    }

    private func makeRequest(
        url: URL,
        method: String,
        token: String,
        clientToken: String = "",
        timeout: TimeInterval = 12,
        jsonBody: [String: Any]? = nil
    ) throws -> URLRequest {
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        req.httpMethod = method
        req.setValue(token, forHTTPHeaderField: Self.authHeader)
        if !clientToken.isEmpty {
            req.setValue(clientToken, forHTTPHeaderField: Self.clientTokenHeader)
        }
        if let jsonBody {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: jsonBody)
        }
        return req
    }

    func ping(host: String, port: Int = defaultPort, token: String, clientToken: String = "", timeout: TimeInterval = 1.6) async -> PeerPingResult? {
        guard !host.isEmpty, !token.isEmpty else { return nil }
        guard let url = try? makeBaseURL(host: host, port: port, path: "/peer/v1/ping"),
              let req = try? makeRequest(url: url, method: "GET", token: token, clientToken: clientToken, timeout: timeout)
        else { return nil }

        let t0 = CFAbsoluteTimeGetCurrent()
        do {
            let (data, resp) = try await quickSession.data(for: req)
            guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else { return nil }
            guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  (json["ok"] as? Bool) == true
            else { return nil }
            let rtt = max(1, Int(((CFAbsoluteTimeGetCurrent() - t0) * 1000.0).rounded()))
            return PeerPingResult(
                hostname: (json["hostname"] as? String) ?? "",
                platform: (json["platform"] as? String) ?? "",
                homeDir: (json["home"] as? String) ?? "",
                rttMs: rtt,
                authRequired: (json["auth_required"] as? Bool) ?? false,
                authorized: (json["authorized"] as? Bool) ?? false
            )
        } catch {
            return nil
        }
    }

    /// Fetches live CPU / RAM / Disk / GPU / System metrics over Zero-SSH PeerFS (`GET /peer/v1/metrics`).
    /// Works identically for Windows, macOS, and Linux hosts without requiring SSH.
    func getHostMetrics(
        host: String,
        port: Int = defaultPort,
        token: String,
        clientToken: String = "",
        timeout: TimeInterval = 3.5
    ) async -> HostMetricsSnapshot? {
        guard !host.isEmpty, !token.isEmpty else { return nil }
        guard let url = try? makeBaseURL(host: host, port: port, path: "/peer/v1/metrics"),
              let req = try? makeRequest(url: url, method: "GET", token: token, clientToken: clientToken, timeout: timeout)
        else { return nil }

        do {
            let (data, resp) = try await quickSession.data(for: req)
            guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else { return nil }
            guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  (json["ok"] as? Bool) == true
            else { return nil }

            var m = HostMetricsSnapshot()
            m.hostname = (json["hostname"] as? String) ?? ""

            let osRaw = ((json["os"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let osVer = ((json["os_version"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !osVer.isEmpty {
                m.osSummary = osVer
            } else if !osRaw.isEmpty {
                switch osRaw.lowercased() {
                case "windows", "win", "win32": m.osSummary = "Windows"
                case "macos", "darwin", "osx": m.osSummary = "macOS"
                case "linux": m.osSummary = "Linux"
                default: m.osSummary = osRaw.capitalized
                }
            }

            m.kernel = (json["kernel"] as? String) ?? ""
            m.architecture = (json["arch"] as? String) ?? ""
            m.cpuModel = (json["cpu_model"] as? String) ?? ""
            m.cpuCores = (json["cpu_cores"] as? NSNumber)?.intValue ?? 0
            if let cpuPct = (json["cpu_percent"] as? NSNumber)?.doubleValue {
                m.cpuPercent = min(max(cpuPct, 0), 100)
            }
            m.load1 = (json["load_1m"] as? NSNumber)?.doubleValue ?? 0
            m.load5 = (json["load_5m"] as? NSNumber)?.doubleValue ?? 0
            m.load15 = (json["load_15m"] as? NSNumber)?.doubleValue ?? 0

            if let upSec = (json["uptime_seconds"] as? NSNumber)?.uint64Value, upSec > 0 {
                m.uptimeSeconds = upSec
            }
            if let upStr = (json["uptime"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !upStr.isEmpty {
                m.uptimeText = upStr
                if m.uptimeSeconds == 0 {
                    m.uptimeSeconds = Self.parseUptimeStringToSeconds(upStr)
                }
            }

            let memTotalMB = (json["mem_total_mb"] as? NSNumber)?.doubleValue ?? 0
            let memUsedMB = (json["mem_used_mb"] as? NSNumber)?.doubleValue ?? 0
            if memTotalMB > 0 {
                let totalBytes = UInt64(max(0, (memTotalMB * 1_048_576.0).rounded()))
                let usedBytes = min(totalBytes, UInt64(max(0, (memUsedMB * 1_048_576.0).rounded())))
                m.memTotalBytes = totalBytes
                m.memAvailableBytes = totalBytes - usedBytes
            }

            let diskTotalGB = (json["disk_total_gb"] as? NSNumber)?.doubleValue ?? 0
            let diskFreeGB = (json["disk_free_gb"] as? NSNumber)?.doubleValue
            let diskUsedPct = (json["disk_used_pct"] as? NSNumber)?.doubleValue
            if diskTotalGB > 0 {
                let gb = 1_073_741_824.0
                let totalBytes = UInt64(max(0, (diskTotalGB * gb).rounded()))
                m.diskTotalBytes = totalBytes
                if let freeGB = diskFreeGB, freeGB >= 0 {
                    let freeBytes = min(totalBytes, UInt64((freeGB * gb).rounded()))
                    m.diskAvailableBytes = freeBytes
                    m.diskUsedBytes = totalBytes - freeBytes
                } else if let usedPct = diskUsedPct {
                    let frac = min(max(usedPct / 100.0, 0), 1)
                    let usedBytes = UInt64((Double(totalBytes) * frac).rounded())
                    m.diskUsedBytes = min(totalBytes, usedBytes)
                    m.diskAvailableBytes = totalBytes - m.diskUsedBytes
                }
            }

            if let rawGPUs = json["gpus"] as? [[String: Any]] {
                m.gpus = rawGPUs.enumerated().map { idx, item in
                    let gpuIdx = (item["index"] as? NSNumber)?.intValue ?? idx
                    let rawName = ((item["name"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    let name = rawName.isEmpty ? "GPU \(gpuIdx)" : rawName
                    let util = (item["util_percent"] as? NSNumber)?.doubleValue
                    let memUsed = (item["mem_used_mb"] as? NSNumber)?.doubleValue
                    let memTotal = (item["mem_total_mb"] as? NSNumber)?.doubleValue
                    let temp = (item["temp_c"] as? NSNumber)?.doubleValue
                    let power = (item["power_w"] as? NSNumber)?.doubleValue
                    let sleeping = (item["is_sleeping"] as? Bool) ?? false
                    return GPUInfo(
                        name: name,
                        utilization: util,
                        memoryUsedMB: memUsed,
                        memoryTotalMB: memTotal,
                        temperatureC: temp,
                        powerW: power,
                        isSleeping: sleeping
                    )
                }
            }

            m.collectedAt = Date()
            return m
        } catch {
            return nil
        }
    }

    private static func parseUptimeStringToSeconds(_ raw: String) -> UInt64 {
        var total: UInt64 = 0
        var numBuf = ""
        for ch in raw.lowercased() {
            if ch.isNumber {
                numBuf.append(ch)
            } else if !numBuf.isEmpty {
                let val = UInt64(numBuf) ?? 0
                numBuf = ""
                switch ch {
                case "d": total += val * 86_400
                case "h": total += val * 3_600
                case "m": total += val * 60
                case "s": total += val
                default: break
                }
            }
        }
        return total
    }

    func authorize(
        host: String,
        port: Int = defaultPort,
        token: String,
        password: String,
        clientId: String,
        deviceName: String,
        uniqueId: String,
        certPem: String,
        remember: Bool = false
    ) async -> PeerAuthorizeResult {
        guard !host.isEmpty, !token.isEmpty,
              let url = try? makeBaseURL(host: host, port: port, path: "/peer/v1/authorize"),
              let req = try? makeRequest(
                url: url,
                method: "POST",
                token: token,
                timeout: 12,
                jsonBody: [
                    "password": password,
                    "client_id": clientId,
                    "device_name": deviceName,
                    "unique_id": uniqueId,
                    "cert_pem": certPem,
                    "remember": remember
                ]
              )
        else {
            return PeerAuthorizeResult(ok: false, clientToken: nil, sunshinePaired: false, code: "INVALID_ARGS", error: "无效主机地址")
        }
        do {
            let (data, resp) = try await quickSession.data(for: req)
            let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
            let json = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
            let ok = (200...299).contains(status) && (json["ok"] as? Bool) == true
            return PeerAuthorizeResult(
                ok: ok,
                clientToken: json["client_token"] as? String,
                sunshinePaired: (json["sunshine_paired"] as? Bool) ?? false,
                code: (json["code"] as? String) ?? (ok ? "OK" : "HTTP_\(status)"),
                error: json["error"] as? String ?? (ok ? nil : "访问密码错误")
            )
        } catch {
            return PeerAuthorizeResult(ok: false, clientToken: nil, sunshinePaired: false, code: "NETWORK", error: error.localizedDescription)
        }
    }

    @discardableResult
    func rememberSession(host: String, port: Int = defaultPort, token: String, clientToken: String) async -> Bool {
        guard !host.isEmpty, !token.isEmpty, !clientToken.isEmpty,
              let url = try? makeBaseURL(host: host, port: port, path: "/peer/v1/remember"),
              let req = try? makeRequest(url: url, method: "POST", token: token, clientToken: clientToken, timeout: 4, jsonBody: [:])
        else { return false }
        guard let (_, resp) = try? await quickSession.data(for: req),
              let http = resp as? HTTPURLResponse else { return false }
        return (200...299).contains(http.statusCode)
    }

    @discardableResult
    func revokeSelf(host: String, port: Int = defaultPort, token: String, clientToken: String) async -> Bool {
        guard !host.isEmpty, !token.isEmpty, !clientToken.isEmpty,
              let url = try? makeBaseURL(host: host, port: port, path: "/peer/v1/revoke_self"),
              let req = try? makeRequest(url: url, method: "POST", token: token, clientToken: clientToken, timeout: 4, jsonBody: [:])
        else { return false }
        guard let (_, resp) = try? await quickSession.data(for: req),
              let http = resp as? HTTPURLResponse else { return false }
        return (200...299).contains(http.statusCode)
    }

    func getClipboard(
        host: String,
        port: Int = defaultPort,
        token: String,
        clientToken: String = "",
        sinceHash: String? = nil,
        timeout: TimeInterval = 2.0
    ) async throws -> PeerClipboardSnapshot {
        var items: [URLQueryItem]? = nil
        if let since = sinceHash, !since.isEmpty {
            items = [URLQueryItem(name: "since", value: since)]
        }
        let url = try makeBaseURL(host: host, port: port, path: "/peer/v1/clipboard", queryItems: items)
        let req = try makeRequest(url: url, method: "GET", token: token, clientToken: clientToken, timeout: timeout)
        let (data, resp) = try await quickSession.data(for: req)
        try validateHTTP(resp, data: data)

        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (json["ok"] as? Bool) == true
        else {
            throw PeerFileError.serverError(extractError(from: data) ?? "Failed to read remote clipboard")
        }
        return PeerClipboardSnapshot(
            changed: (json["changed"] as? Bool) ?? false,
            text: json["text"] as? String,
            hash: (json["hash"] as? String) ?? "",
            empty: (json["empty"] as? Bool) ?? false
        )
    }

    @discardableResult
    func setClipboard(
        host: String,
        port: Int = defaultPort,
        token: String,
        clientToken: String = "",
        text: String,
        timeout: TimeInterval = 2.5
    ) async throws -> String {
        guard text.utf8.count <= Self.maxClipboardBytes else {
            throw PeerFileError.serverError("Clipboard text exceeds 256 KB limit")
        }
        let url = try makeBaseURL(host: host, port: port, path: "/peer/v1/clipboard")
        let req = try makeRequest(url: url, method: "POST", token: token, clientToken: clientToken, timeout: timeout, jsonBody: ["text": text])
        let (data, resp) = try await quickSession.data(for: req)
        try validateHTTP(resp, data: data)

        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (json["ok"] as? Bool) == true
        else {
            throw PeerFileError.serverError(extractError(from: data) ?? "Failed to write remote clipboard")
        }
        let hash = (json["hash"] as? String) ?? ""
        return hash.isEmpty ? Self.clipboardHash(text) : hash
    }

    struct DisplayPrivacyStatus {
        let ok: Bool
        let privacyActive: Bool
        let privacyMethod: String
        let virtualDisplayActive: Bool
        let virtualDisplaySupported: Bool
        let message: String
    }

    func setPrivacyScreen(
        host: String,
        port: Int = defaultPort,
        token: String,
        clientToken: String = "",
        enabled: Bool,
        timeout: TimeInterval = 4.5
    ) async throws -> DisplayPrivacyStatus {
        let url = try makeBaseURL(host: host, port: port, path: "/peer/v1/privacy")
        let req = try makeRequest(url: url, method: "POST", token: token, clientToken: clientToken, timeout: timeout, jsonBody: ["enabled": enabled])
        let (data, resp) = try await quickSession.data(for: req)
        try validateHTTP(resp, data: data)
        let json = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
        return DisplayPrivacyStatus(
            ok: (json["ok"] as? Bool) ?? false,
            privacyActive: (json["privacy_active"] as? Bool) ?? false,
            privacyMethod: (json["privacy_method"] as? String) ?? "none",
            virtualDisplayActive: (json["virtual_display_active"] as? Bool) ?? false,
            virtualDisplaySupported: (json["virtual_display_supported"] as? Bool) ?? false,
            message: (json["message"] as? String) ?? (json["error"] as? String) ?? ""
        )
    }

    func setVirtualDisplay(
        host: String,
        port: Int = defaultPort,
        token: String,
        clientToken: String = "",
        enabled: Bool,
        width: Int = 1920,
        height: Int = 1200,
        fps: Int = 60,
        hiDPI: Bool = true,
        mode: String = "isolated",
        placement: String = "right",
        timeout: TimeInterval = 30.0
    ) async throws -> DisplayPrivacyStatus {
        let url = try makeBaseURL(host: host, port: port, path: "/peer/v1/virtual-display")
        let req = try makeRequest(
            url: url,
            method: "POST",
            token: token,
            clientToken: clientToken,
            timeout: timeout,
            jsonBody: [
                "enabled": enabled,
                "mode": mode,
                "placement": placement,
                "width": width,
                "height": height,
                "fps": fps,
                "hidpi": hiDPI
            ]
        )
        let (data, resp) = try await quickSession.data(for: req)
        try validateHTTP(resp, data: data)
        let json = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
        return DisplayPrivacyStatus(
            ok: (json["ok"] as? Bool) ?? false,
            privacyActive: (json["privacy_active"] as? Bool) ?? false,
            privacyMethod: (json["privacy_method"] as? String) ?? "none",
            virtualDisplayActive: (json["virtual_display_active"] as? Bool) ?? false,
            virtualDisplaySupported: (json["virtual_display_supported"] as? Bool) ?? false,
            message: (json["message"] as? String) ?? (json["error"] as? String) ?? ""
        )
    }

    func list(host: String, port: Int, token: String, clientToken: String = "", path: String) async throws -> PeerListResult {
        let url = try makeBaseURL(host: host, port: port, path: "/peer/v1/list")
        let req = try makeRequest(url: url, method: "POST", token: token, clientToken: clientToken, timeout: 15, jsonBody: ["path": path])
        let (data, resp) = try await quickSession.data(for: req)
        try validateHTTP(resp, data: data)

        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (json["ok"] as? Bool) == true
        else {
            throw PeerFileError.serverError(extractError(from: data) ?? "Failed to list directory")
        }

        let cwd = (json["cwd"] as? String) ?? path
        let home = (json["home"] as? String) ?? ""
        let rawEntries = (json["entries"] as? [[String: Any]]) ?? []
        let entries: [SFTPEntry] = rawEntries.compactMap { item in
            guard let name = item["name"] as? String,
                  let entryPath = item["path"] as? String
            else { return nil }
            let isDir = (item["is_dir"] as? Bool) ?? false
            let size = (item["size"] as? NSNumber)?.uint64Value ?? 0
            let modified = (item["modified"] as? NSNumber)?.uint64Value ?? 0
            return SFTPEntry(name: name, path: entryPath, isDir: isDir, size: size, mtime: modified, perms: 0)
        }.sorted { a, b in
            if a.isDir != b.isDir { return a.isDir }
            return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
        }

        return PeerListResult(resolvedPath: cwd, homeDir: home, entries: entries)
    }

    func mkdir(host: String, port: Int, token: String, clientToken: String = "", path: String) async throws {
        let url = try makeBaseURL(host: host, port: port, path: "/peer/v1/mkdir")
        let req = try makeRequest(url: url, method: "POST", token: token, clientToken: clientToken, timeout: 12, jsonBody: ["path": path])
        let (data, resp) = try await quickSession.data(for: req)
        try validateHTTP(resp, data: data)
        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           (json["ok"] as? Bool) != true {
            throw PeerFileError.serverError(extractError(from: data) ?? "Failed to create folder")
        }
    }

    func delete(host: String, port: Int, token: String, clientToken: String = "", path: String) async throws {
        let url = try makeBaseURL(host: host, port: port, path: "/peer/v1/delete")
        let req = try makeRequest(url: url, method: "POST", token: token, clientToken: clientToken, timeout: 20, jsonBody: ["path": path])
        let (data, resp) = try await quickSession.data(for: req)
        try validateHTTP(resp, data: data)
        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           (json["ok"] as? Bool) != true {
            throw PeerFileError.serverError(extractError(from: data) ?? "Failed to delete item")
        }
    }

    func upload(
        host: String,
        port: Int,
        token: String,
        clientToken: String = "",
        remoteDir: String,
        localURL: URL,
        conflict: FileConflictPolicy,
        onProgress: @escaping @Sendable (PeerTransferProgress) -> Void
    ) async throws -> PeerUploadResult {
        let filename = localURL.lastPathComponent
        let fileSize = (try? FileManager.default.attributesOfItem(atPath: localURL.path)[.size] as? NSNumber)?.int64Value ?? 0
        let url = try makeBaseURL(
            host: host,
            port: port,
            path: "/peer/v1/upload",
            queryItems: [
                URLQueryItem(name: "dir", value: remoteDir),
                URLQueryItem(name: "name", value: filename),
                URLQueryItem(name: "conflict", value: conflict.rawValue)
            ]
        )
        var req = try makeRequest(url: url, method: "POST", token: token, clientToken: clientToken, timeout: 600)
        req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        if fileSize > 0 {
            req.setValue(String(fileSize), forHTTPHeaderField: "Content-Length")
        }

        let delegate = StreamingUploadDelegate(totalBytes: fileSize, onProgress: onProgress)
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 60
        cfg.timeoutIntervalForResource = 3600
        let session = URLSession(configuration: cfg, delegate: delegate, delegateQueue: nil)

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<PeerUploadResult, Error>) in
                delegate.onFinished = { result in
                    session.invalidateAndCancel()
                    switch result {
                    case .success(let (data, resp)):
                        do {
                            try self.validateHTTP(resp, data: data)
                            guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                                  (json["ok"] as? Bool) == true
                            else {
                                throw PeerFileError.serverError(self.extractError(from: data) ?? "Upload failed")
                            }
                            let finalPath = (json["path"] as? String) ?? filename
                            let bytes = (json["bytes"] as? NSNumber)?.int64Value ?? fileSize
                            let skipped = (json["skipped"] as? Bool) ?? false
                            cont.resume(returning: PeerUploadResult(finalPath: finalPath, bytes: bytes, skipped: skipped))
                        } catch {
                            cont.resume(throwing: error)
                        }
                    case .failure(let err):
                        if (err as NSError).code == NSURLErrorCancelled {
                            cont.resume(throwing: PeerFileError.cancelled)
                        } else {
                            cont.resume(throwing: err)
                        }
                    }
                }
                let task = session.uploadTask(with: req, fromFile: localURL)
                delegate.task = task
                task.resume()
            }
        } onCancel: {
            delegate.cancel()
            session.invalidateAndCancel()
        }
    }

    func download(
        host: String,
        port: Int,
        token: String,
        clientToken: String = "",
        remotePath: String,
        destinationURL: URL,
        expectedSize: UInt64,
        onProgress: @escaping @Sendable (PeerTransferProgress) -> Void
    ) async throws {
        let url = try makeBaseURL(
            host: host,
            port: port,
            path: "/peer/v1/download",
            queryItems: [URLQueryItem(name: "path", value: remotePath)]
        )
        let req = try makeRequest(url: url, method: "GET", token: token, clientToken: clientToken, timeout: 600)

        let delegate = StreamingDownloadDelegate(
            destinationURL: destinationURL,
            expectedSize: Int64(expectedSize),
            onProgress: onProgress
        )
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 60
        cfg.timeoutIntervalForResource = 3600
        let session = URLSession(configuration: cfg, delegate: delegate, delegateQueue: nil)

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                delegate.onFinished = { result in
                    session.invalidateAndCancel()
                    switch result {
                    case .success:
                        cont.resume()
                    case .failure(let err):
                        if (err as NSError).code == NSURLErrorCancelled {
                            cont.resume(throwing: PeerFileError.cancelled)
                        } else {
                            cont.resume(throwing: err)
                        }
                    }
                }
                let task = session.downloadTask(with: req)
                delegate.task = task
                task.resume()
            }
        } onCancel: {
            delegate.cancel()
            session.invalidateAndCancel()
        }
    }

    private func validateHTTP(_ response: URLResponse?, data: Data) throws {
        guard let http = response as? HTTPURLResponse else { return }
        if http.statusCode == 403,
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let code = json["code"] as? String {
            let msg = (json["error"] as? String) ?? "Access denied"
            if code == "HOST_AUTH_REQUIRED" {
                throw PeerFileError.hostAuthRequired
            }
            if code == "MACOS_PERMISSION_DENIED" {
                throw PeerFileError.macOSPermissionDenied(msg)
            }
            if code == "PROTECTED_PATH" {
                throw PeerFileError.protectedPath(msg)
            }
        }
        if http.statusCode == 401 || http.statusCode == 403 {
            throw PeerFileError.unauthorized
        }
        guard (200...299).contains(http.statusCode) else {
            throw PeerFileError.serverError(extractError(from: data) ?? "HTTP \(http.statusCode)")
        }
    }

    private func extractError(from data: Data) -> String? {
        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let err = json["error"] as? String, !err.isEmpty {
            return err
        }
        if let str = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines), !str.isEmpty {
            return String(str.prefix(200))
        }
        return nil
    }
}

// MARK: - Streaming Transfer Delegates

private final class StreamingUploadDelegate: NSObject, URLSessionTaskDelegate, URLSessionDataDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private let startTime = CFAbsoluteTimeGetCurrent()
    private let totalBytes: Int64
    private let onProgress: @Sendable (PeerTransferProgress) -> Void
    private var responseData = Data()
    private var completed = false
    weak var task: URLSessionUploadTask?
    var onFinished: ((Result<(Data, URLResponse?), Error>) -> Void)?

    init(totalBytes: Int64, onProgress: @escaping @Sendable (PeerTransferProgress) -> Void) {
        self.totalBytes = totalBytes
        self.onProgress = onProgress
    }

    func cancel() {
        task?.cancel()
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didSendBodyData bytesSent: Int64,
        totalBytesSent: Int64,
        totalBytesExpectedToSend: Int64
    ) {
        let elapsed = max(0.05, CFAbsoluteTimeGetCurrent() - startTime)
        let total = totalBytesExpectedToSend > 0 ? totalBytesExpectedToSend : totalBytes
        onProgress(PeerTransferProgress(
            bytesTransferred: totalBytesSent,
            totalBytes: total,
            speedBytesPerSec: Double(totalBytesSent) / elapsed
        ))
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        responseData.append(data)
        lock.unlock()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        guard !completed else {
            lock.unlock()
            return
        }
        completed = true
        let data = responseData
        let cb = onFinished
        onFinished = nil
        lock.unlock()

        if let error {
            cb?(.failure(error))
        } else {
            cb?(.success((data, task.response)))
        }
    }
}

private final class StreamingDownloadDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private let startTime = CFAbsoluteTimeGetCurrent()
    private let destinationURL: URL
    private let expectedSize: Int64
    private let onProgress: @Sendable (PeerTransferProgress) -> Void
    private var moveError: Error?
    private var completed = false
    weak var task: URLSessionDownloadTask?
    var onFinished: ((Result<Void, Error>) -> Void)?

    init(
        destinationURL: URL,
        expectedSize: Int64,
        onProgress: @escaping @Sendable (PeerTransferProgress) -> Void
    ) {
        self.destinationURL = destinationURL
        self.expectedSize = expectedSize
        self.onProgress = onProgress
    }

    func cancel() {
        task?.cancel()
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        let elapsed = max(0.05, CFAbsoluteTimeGetCurrent() - startTime)
        let total = totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : expectedSize
        onProgress(PeerTransferProgress(
            bytesTransferred: totalBytesWritten,
            totalBytes: total,
            speedBytesPerSec: Double(totalBytesWritten) / elapsed
        ))
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        if let http = downloadTask.response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            let errData = (try? Data(contentsOf: location)) ?? Data()
            var err: Error? = nil
            if let json = try? JSONSerialization.jsonObject(with: errData) as? [String: Any] {
                let code = (json["code"] as? String) ?? ""
                let msg = (json["error"] as? String) ?? "Download failed (HTTP \(http.statusCode))"
                if code == "HOST_AUTH_REQUIRED" {
                    err = PeerFileError.hostAuthRequired
                } else if code == "MACOS_PERMISSION_DENIED" {
                    err = PeerFileError.macOSPermissionDenied(msg)
                } else if code == "PROTECTED_PATH" {
                    err = PeerFileError.protectedPath(msg)
                } else if !msg.isEmpty {
                    err = PeerFileError.serverError(msg)
                }
            }
            let finalErr: Error = err ?? (
                (http.statusCode == 401 || http.statusCode == 403)
                    ? PeerFileError.unauthorized
                    : PeerFileError.serverError("Download failed (HTTP \(http.statusCode))")
            )
            lock.lock()
            moveError = finalErr
            lock.unlock()
            return
        }
        do {
            let fm = FileManager.default
            if fm.fileExists(atPath: destinationURL.path) {
                try fm.removeItem(at: destinationURL)
            }
            try fm.moveItem(at: location, to: destinationURL)
        } catch {
            lock.lock()
            moveError = error
            lock.unlock()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        guard !completed else {
            lock.unlock()
            return
        }
        completed = true
        let err = error ?? moveError
        let cb = onFinished
        onFinished = nil
        lock.unlock()

        if let err {
            cb?(.failure(err))
        } else {
            cb?(.success(()))
        }
    }
}
