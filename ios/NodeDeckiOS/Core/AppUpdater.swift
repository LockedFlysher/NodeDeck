import CryptoKit
import Foundation

struct GitHubReleaseAsset: Codable, Equatable, Sendable {
    let name: String
    let size: Int64
    let browserDownloadUrl: String

    enum CodingKeys: String, CodingKey {
        case name
        case size
        case browserDownloadUrl = "browser_download_url"
    }
}

struct GitHubReleaseResponse: Codable, Equatable, Sendable {
    let tagName: String
    let name: String?
    let body: String?
    let htmlUrl: String
    let draft: Bool?
    let assets: [GitHubReleaseAsset]

    enum CodingKeys: String, CodingKey {
        case tagName = "tag_name"
        case name
        case body
        case htmlUrl = "html_url"
        case draft
        case assets
    }
}

struct ReleaseUpdateInfo: Equatable, Sendable {
    let currentVersion: String
    let latestVersion: String
    let releaseTitle: String
    let releaseNotes: String
    let releaseURL: URL
    let assetName: String
    let assetDownloadURL: URL
    let assetSizeBytes: Int64
    let expectedSHA256: String?
}

enum AppUpdateState: Equatable, Sendable {
    case idle
    case checking
    case upToDate(currentVersion: String)
    case available(ReleaseUpdateInfo)
    case downloading(ReleaseUpdateInfo, bytesReceived: Int64, totalBytes: Int64)
    case verifying(ReleaseUpdateInfo)
    case readyToInstall(ReleaseUpdateInfo, ipaURL: URL)
    case error(String)

    var availableInfo: ReleaseUpdateInfo? {
        switch self {
        case .available(let info),
             .downloading(let info, _, _),
             .verifying(let info),
             .readyToInstall(let info, _):
            return info
        default:
            return nil
        }
    }

    var isBusy: Bool {
        switch self {
        case .checking, .downloading, .verifying:
            return true
        default:
            return false
        }
    }
}

enum AppUpdaterError: LocalizedError {
    case networkError(String)
    case missingPlatformAsset
    case sha256Mismatch(expected: String, actual: String)

    var errorDescription: String? {
        switch self {
        case .networkError(let msg): return msg
        case .missingPlatformAsset: return "No compatible iOS/iPadOS .ipa found in this GitHub Release."
        case .sha256Mismatch(let exp, let act):
            return "SHA-256 verification failed (expected \(exp.prefix(12))…, got \(act.prefix(12))…)."
        }
    }
}

enum AppUpdaterCore {
    static let repoOwner = "LockedFlysher"
    static let repoName = "NodeDeck"
    static let latestReleaseAPIURL = URL(string: "https://api.github.com/repos/\(repoOwner)/\(repoName)/releases/latest")!
    static let releasesPageURL = URL(string: "https://github.com/\(repoOwner)/\(repoName)/releases/latest")!

    static func currentAppVersion(bundle: Bundle = .main) -> String {
        if let v = bundle.infoDictionary?["CFBundleShortVersionString"] as? String, !v.isEmpty {
            return normalizeVersion(v)
        }
        return "2.3.9"
    }

    static func normalizeVersion(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("v") || s.hasPrefix("V") { s.removeFirst() }
        return s
    }

    static func parseVersionComponents(_ raw: String) -> [Int] {
        let core = normalizeVersion(raw).split(separator: "-", maxSplits: 1).first.map(String.init) ?? ""
        return core.split(separator: ".").map { Int($0) ?? 0 }
    }

    static func isNewerVersion(_ candidate: String, than current: String) -> Bool {
        let a = parseVersionComponents(candidate)
        let b = parseVersionComponents(current)
        guard !a.isEmpty, !b.isEmpty else { return false }
        let n = max(a.count, b.count)
        for i in 0..<n {
            let av = i < a.count ? a[i] : 0
            let bv = i < b.count ? b[i] : 0
            if av != bv { return av > bv }
        }
        return false
    }

    static func parseSHA256Sums(_ text: String) -> [String: String] {
        var map: [String: String] = [:]
        for line in text.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !trimmed.hasPrefix("#") else { continue }
            let parts = trimmed.split(maxSplits: 1, omittingEmptySubsequences: true, whereSeparator: \.isWhitespace)
            guard parts.count == 2 else { continue }
            let hash = String(parts[0]).lowercased()
            var filename = String(parts[1]).trimmingCharacters(in: .whitespacesAndNewlines)
            if filename.hasPrefix("*") { filename.removeFirst() }
            if hash.count == 64 { map[filename] = hash }
        }
        return map
    }

    static func selectIOSAsset(from assets: [GitHubReleaseAsset]) -> GitHubReleaseAsset? {
        if let arm = assets.first(where: { $0.name.lowercased().hasPrefix("nodedeck-ios-arm64") && $0.name.lowercased().hasSuffix(".ipa") }) {
            return arm
        }
        return assets.first(where: { $0.name.lowercased().hasSuffix(".ipa") })
    }

    static func checkLatestRelease(currentVersion: String = currentAppVersion()) async throws -> ReleaseUpdateInfo? {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 12
        cfg.timeoutIntervalForResource = 20
        let session = URLSession(configuration: cfg)
        defer { session.invalidateAndCancel() }

        var req = URLRequest(url: latestReleaseAPIURL)
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.setValue("NodeDeck-iOS/\(currentVersion)", forHTTPHeaderField: "User-Agent")

        let (data, resp): (Data, URLResponse)
        do {
            (data, resp) = try await session.data(for: req)
        } catch {
            throw AppUpdaterError.networkError("Unable to reach GitHub Releases: \(error.localizedDescription)")
        }
        guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            throw AppUpdaterError.networkError("GitHub Releases API returned HTTP \(code).")
        }

        let release = try JSONDecoder().decode(GitHubReleaseResponse.self, from: data)
        if release.draft == true { return nil }

        let latestVer = normalizeVersion(release.tagName)
        guard isNewerVersion(latestVer, than: currentVersion) else { return nil }

        guard let asset = selectIOSAsset(from: release.assets),
              let dlURL = URL(string: asset.browserDownloadUrl) else {
            throw AppUpdaterError.missingPlatformAsset
        }

        var expectedHash: String? = nil
        if let sumsAsset = release.assets.first(where: { $0.name.uppercased() == "SHA256SUMS.TXT" }),
           let sumsURL = URL(string: sumsAsset.browserDownloadUrl) {
            var sumsReq = URLRequest(url: sumsURL)
            sumsReq.timeoutInterval = 8
            sumsReq.setValue("NodeDeck-iOS/\(currentVersion)", forHTTPHeaderField: "User-Agent")
            if let (sData, sResp) = try? await session.data(for: sumsReq),
               let sHttp = sResp as? HTTPURLResponse,
               (200...299).contains(sHttp.statusCode),
               let sText = String(data: sData, encoding: .utf8) {
                expectedHash = parseSHA256Sums(sText)[asset.name]
            }
        }

        return ReleaseUpdateInfo(
            currentVersion: normalizeVersion(currentVersion),
            latestVersion: latestVer,
            releaseTitle: (release.name?.isEmpty == false ? release.name! : "NodeDeck v\(latestVer)"),
            releaseNotes: release.body ?? "",
            releaseURL: URL(string: release.htmlUrl) ?? releasesPageURL,
            assetName: asset.name,
            assetDownloadURL: dlURL,
            assetSizeBytes: asset.size,
            expectedSHA256: expectedHash
        )
    }

    static func sha256Hex(of fileURL: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        var hasher = SHA256()
        while autoreleasepool(invoking: {
            let chunk = handle.readData(ofLength: 256 * 1024)
            if chunk.isEmpty { return false }
            hasher.update(data: chunk)
            return true
        }) {}
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func downloadAndVerifyIPA(
        info: ReleaseUpdateInfo,
        onProgress: @escaping @Sendable (Int64, Int64) -> Void,
        onVerifying: @escaping @Sendable () -> Void
    ) async throws -> URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let updatesDir = docs.appendingPathComponent("Updates", isDirectory: true)
        try FileManager.default.createDirectory(at: updatesDir, withIntermediateDirectories: true)
        // Clean stale IPAs
        if let existing = try? FileManager.default.contentsOfDirectory(at: updatesDir, includingPropertiesForKeys: nil) {
            for item in existing where item.lastPathComponent != info.assetName {
                try? FileManager.default.removeItem(at: item)
            }
        }
        let dstURL = updatesDir.appendingPathComponent(info.assetName)

        let delegate = IOSReleaseDownloadDelegate(
            destinationURL: dstURL,
            expectedBytes: info.assetSizeBytes,
            onProgress: onProgress
        )
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 30
        cfg.timeoutIntervalForResource = 1800
        let session = URLSession(configuration: cfg, delegate: delegate, delegateQueue: nil)

        var req = URLRequest(url: info.assetDownloadURL)
        req.setValue("NodeDeck-iOS/\(info.currentVersion)", forHTTPHeaderField: "User-Agent")

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                delegate.onComplete = { result in
                    session.invalidateAndCancel()
                    cont.resume(with: result)
                }
                let task = session.downloadTask(with: req)
                delegate.task = task
                task.resume()
            }
        } onCancel: {
            delegate.cancel()
            session.invalidateAndCancel()
        }

        onVerifying()
        if let expected = info.expectedSHA256, !expected.isEmpty {
            let actual = try sha256Hex(of: dstURL)
            guard actual.caseInsensitiveCompare(expected) == .orderedSame else {
                try? FileManager.default.removeItem(at: dstURL)
                throw AppUpdaterError.sha256Mismatch(expected: expected, actual: actual)
            }
        }
        return dstURL
    }
}

private final class IOSReleaseDownloadDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private let destinationURL: URL
    private let expectedBytes: Int64
    private let onProgress: @Sendable (Int64, Int64) -> Void
    private var moveError: Error?
    private var finished = false
    weak var task: URLSessionDownloadTask?
    var onComplete: ((Result<Void, Error>) -> Void)?

    init(
        destinationURL: URL,
        expectedBytes: Int64,
        onProgress: @escaping @Sendable (Int64, Int64) -> Void
    ) {
        self.destinationURL = destinationURL
        self.expectedBytes = expectedBytes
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
        let total = totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : expectedBytes
        onProgress(totalBytesWritten, total)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        if let http = downloadTask.response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            lock.lock()
            moveError = AppUpdaterError.networkError("Download failed (HTTP \(http.statusCode)).")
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
        guard !finished else {
            lock.unlock()
            return
        }
        finished = true
        let err = error ?? moveError
        let cb = onComplete
        onComplete = nil
        lock.unlock()

        if let err {
            cb?(.failure(err))
        } else {
            cb?(.success(()))
        }
    }
}
