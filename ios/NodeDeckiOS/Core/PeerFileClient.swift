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
    case serverError(String)
    case cancelled

    var errorDescription: String? {
        switch self {
        case .invalidEndpoint:
            return "Invalid Peer File Agent address"
        case .unauthorized:
            return "Mesh file auth token rejected (sign in with the same NodeDeck account)"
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

    private let quickSession: URLSession

    private init() {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 12
        cfg.timeoutIntervalForResource = 30
        cfg.waitsForConnectivity = false
        self.quickSession = URLSession(configuration: cfg)
    }

    static func deriveMeshToken(networkName: String, networkSecret: String) -> String {
        let name = networkName.trimmingCharacters(in: .whitespacesAndNewlines)
        let secret = networkSecret.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !secret.isEmpty else { return "" }
        let input = "nodedeck-peer-fs-v1:\(name):\(secret)"
        let digest = SHA256.hash(data: Data(input.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    static func clipboardHash(_ text: String) -> String {
        guard !text.isEmpty else { return "" }
        let digest = SHA256.hash(data: Data(text.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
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
        timeout: TimeInterval = 12,
        jsonBody: [String: Any]? = nil
    ) throws -> URLRequest {
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        req.httpMethod = method
        req.setValue(token, forHTTPHeaderField: Self.authHeader)
        if let jsonBody {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: jsonBody)
        }
        return req
    }

    func ping(host: String, port: Int = defaultPort, token: String, timeout: TimeInterval = 1.6) async -> PeerPingResult? {
        guard !host.isEmpty, !token.isEmpty else { return nil }
        guard let url = try? makeBaseURL(host: host, port: port, path: "/peer/v1/ping"),
              let req = try? makeRequest(url: url, method: "GET", token: token, timeout: timeout)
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
                rttMs: rtt
            )
        } catch {
            return nil
        }
    }

    func getClipboard(
        host: String,
        port: Int = defaultPort,
        token: String,
        sinceHash: String? = nil,
        timeout: TimeInterval = 2.0
    ) async throws -> PeerClipboardSnapshot {
        var items: [URLQueryItem]? = nil
        if let since = sinceHash, !since.isEmpty {
            items = [URLQueryItem(name: "since", value: since)]
        }
        let url = try makeBaseURL(host: host, port: port, path: "/peer/v1/clipboard", queryItems: items)
        let req = try makeRequest(url: url, method: "GET", token: token, timeout: timeout)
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
        text: String,
        timeout: TimeInterval = 2.5
    ) async throws -> String {
        guard text.utf8.count <= Self.maxClipboardBytes else {
            throw PeerFileError.serverError("Clipboard text exceeds 256 KB limit")
        }
        let url = try makeBaseURL(host: host, port: port, path: "/peer/v1/clipboard")
        let req = try makeRequest(url: url, method: "POST", token: token, timeout: timeout, jsonBody: ["text": text])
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

    func list(host: String, port: Int, token: String, path: String) async throws -> PeerListResult {
        let url = try makeBaseURL(host: host, port: port, path: "/peer/v1/list")
        let req = try makeRequest(url: url, method: "POST", token: token, timeout: 15, jsonBody: ["path": path])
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

    func mkdir(host: String, port: Int, token: String, path: String) async throws {
        let url = try makeBaseURL(host: host, port: port, path: "/peer/v1/mkdir")
        let req = try makeRequest(url: url, method: "POST", token: token, timeout: 12, jsonBody: ["path": path])
        let (data, resp) = try await quickSession.data(for: req)
        try validateHTTP(resp, data: data)
        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           (json["ok"] as? Bool) != true {
            throw PeerFileError.serverError(extractError(from: data) ?? "Failed to create folder")
        }
    }

    func delete(host: String, port: Int, token: String, path: String) async throws {
        let url = try makeBaseURL(host: host, port: port, path: "/peer/v1/delete")
        let req = try makeRequest(url: url, method: "POST", token: token, timeout: 20, jsonBody: ["path": path])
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
        var req = try makeRequest(url: url, method: "POST", token: token, timeout: 600)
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
        let req = try makeRequest(url: url, method: "GET", token: token, timeout: 600)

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
            let err: Error = (http.statusCode == 401 || http.statusCode == 403)
                ? PeerFileError.unauthorized
                : PeerFileError.serverError("Download failed (HTTP \(http.statusCode))")
            lock.lock()
            moveError = err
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
