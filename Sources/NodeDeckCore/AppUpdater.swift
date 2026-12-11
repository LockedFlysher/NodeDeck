import CryptoKit
import Foundation

public struct GitHubReleaseAsset: Codable, Equatable, Sendable {
    public let name: String
    public let size: Int64
    public let browserDownloadUrl: String

    enum CodingKeys: String, CodingKey {
        case name
        case size
        case browserDownloadUrl = "browser_download_url"
    }

    public init(name: String, size: Int64, browserDownloadUrl: String) {
        self.name = name
        self.size = size
        self.browserDownloadUrl = browserDownloadUrl
    }
}

public struct GitHubReleaseResponse: Codable, Equatable, Sendable {
    public let tagName: String
    public let name: String?
    public let body: String?
    public let htmlUrl: String
    public let draft: Bool?
    public let prerelease: Bool?
    public let assets: [GitHubReleaseAsset]

    enum CodingKeys: String, CodingKey {
        case tagName = "tag_name"
        case name
        case body
        case htmlUrl = "html_url"
        case draft
        case prerelease
        case assets
    }
}

public struct ReleaseUpdateInfo: Equatable, Sendable {
    public let currentVersion: String
    public let latestVersion: String
    public let releaseTitle: String
    public let releaseNotes: String
    public let releaseURL: URL
    public let assetName: String
    public let assetDownloadURL: URL
    public let assetSizeBytes: Int64
    public let expectedSHA256: String?

    public init(
        currentVersion: String,
        latestVersion: String,
        releaseTitle: String,
        releaseNotes: String,
        releaseURL: URL,
        assetName: String,
        assetDownloadURL: URL,
        assetSizeBytes: Int64,
        expectedSHA256: String?
    ) {
        self.currentVersion = currentVersion
        self.latestVersion = latestVersion
        self.releaseTitle = releaseTitle
        self.releaseNotes = releaseNotes
        self.releaseURL = releaseURL
        self.assetName = assetName
        self.assetDownloadURL = assetDownloadURL
        self.assetSizeBytes = assetSizeBytes
        self.expectedSHA256 = expectedSHA256
    }
}

public enum AppUpdateState: Equatable, Sendable {
    case idle
    case checking
    case upToDate(currentVersion: String, checkedAt: Date)
    case available(ReleaseUpdateInfo)
    case downloading(ReleaseUpdateInfo, bytesReceived: Int64, totalBytes: Int64)
    case verifying(ReleaseUpdateInfo)
    case installing(ReleaseUpdateInfo)
    case error(String)

    public var availableInfo: ReleaseUpdateInfo? {
        switch self {
        case .available(let info),
             .downloading(let info, _, _),
             .verifying(let info),
             .installing(let info):
            return info
        default:
            return nil
        }
    }

    public var isBusy: Bool {
        switch self {
        case .checking, .downloading, .verifying, .installing:
            return true
        default:
            return false
        }
    }
}

public enum AppUpdaterError: LocalizedError {
    case networkError(String)
    case missingPlatformAsset
    case sha256Mismatch(expected: String, actual: String)
    case invalidBundle(String)
    case installFailed(String)

    public var errorDescription: String? {
        switch self {
        case .networkError(let msg): return msg
        case .missingPlatformAsset: return "No compatible macOS release package found in this GitHub Release."
        case .sha256Mismatch(let exp, let act):
            return "SHA-256 verification failed (expected \(exp.prefix(12))…, got \(act.prefix(12))…)."
        case .invalidBundle(let msg): return "Downloaded update package is invalid: \(msg)"
        case .installFailed(let msg): return "Failed to install update: \(msg)"
        }
    }
}

public enum AppUpdaterCore {
    public static let repoOwner = "LockedFlysher"
    public static let repoName = "NodeDeck"
    public static let latestReleaseAPIURL = URL(string: "https://api.github.com/repos/\(repoOwner)/\(repoName)/releases/latest")!
    public static let releasesPageURL = URL(string: "https://github.com/\(repoOwner)/\(repoName)/releases/latest")!

    public static func currentAppVersion(bundle: Bundle = .main) -> String {
        if let v = bundle.infoDictionary?["CFBundleShortVersionString"] as? String, !v.isEmpty {
            return normalizeVersion(v)
        }
        return "2.3.9"
    }

    public static func normalizeVersion(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("v") || s.hasPrefix("V") {
            s.removeFirst()
        }
        return s
    }

    public static func parseVersionComponents(_ raw: String) -> [Int] {
        let cleaned = normalizeVersion(raw).split(separator: "-", maxSplits: 1).first.map(String.init) ?? ""
        return cleaned.split(separator: ".").map { Int($0) ?? 0 }
    }

    /// Returns `true` strictly when `candidate` is semantically newer than `current` (e.g. `2.3.10 > 2.3.9`).
    public static func isNewerVersion(_ candidate: String, than current: String) -> Bool {
        let a = parseVersionComponents(candidate)
        let b = parseVersionComponents(current)
        guard !a.isEmpty, !b.isEmpty else { return false }
        let n = max(a.count, b.count)
        for i in 0..<n {
            let av = i < a.count ? a[i] : 0
            let bv = i < b.count ? b[i] : 0
            if av != bv {
                return av > bv
            }
        }
        return false
    }

    /// Parses standard `shasum -a 256` output (`<64-hex>  <filename>`) into `[filename: lowercaseHex]`.
    public static func parseSHA256Sums(_ text: String) -> [String: String] {
        var map: [String: String] = [:]
        for line in text.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !trimmed.hasPrefix("#") else { continue }
            let parts = trimmed.split(maxSplits: 1, omittingEmptySubsequences: true, whereSeparator: \.isWhitespace)
            guard parts.count == 2 else { continue }
            let hash = String(parts[0]).lowercased()
            var filename = String(parts[1]).trimmingCharacters(in: .whitespacesAndNewlines)
            if filename.hasPrefix("*") { filename.removeFirst() }
            if hash.count == 64 {
                map[filename] = hash
            }
        }
        return map
    }

    public static func selectMacOSAsset(from assets: [GitHubReleaseAsset]) -> GitHubReleaseAsset? {
        if let arm = assets.first(where: { $0.name.lowercased().hasPrefix("nodedeck-macos-arm64") && $0.name.lowercased().hasSuffix(".zip") }) {
            return arm
        }
        if let uni = assets.first(where: { $0.name.lowercased().hasPrefix("nodedeck-macos-universal") && $0.name.lowercased().hasSuffix(".zip") }) {
            return uni
        }
        return assets.first(where: { $0.name.lowercased().contains("macos") && $0.name.lowercased().hasSuffix(".zip") })
    }

    public static func checkLatestRelease(currentVersion: String = currentAppVersion()) async throws -> ReleaseUpdateInfo? {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 12
        cfg.timeoutIntervalForResource = 20
        let session = URLSession(configuration: cfg)
        defer { session.invalidateAndCancel() }

        var req = URLRequest(url: latestReleaseAPIURL)
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.setValue("NodeDeck/\(currentVersion)", forHTTPHeaderField: "User-Agent")

        let (data, resp): (Data, URLResponse)
        do {
            (data, resp) = try await session.data(for: req)
        } catch {
            throw AppUpdaterError.networkError("Unable to reach GitHub Releases: \(error.localizedDescription)")
        }

        guard let http = resp as? HTTPURLResponse else {
            throw AppUpdaterError.networkError("Invalid response from GitHub Releases.")
        }
        guard (200...299).contains(http.statusCode) else {
            throw AppUpdaterError.networkError("GitHub Releases API returned HTTP \(http.statusCode).")
        }

        let release = try JSONDecoder().decode(GitHubReleaseResponse.self, from: data)
        if release.draft == true { return nil }

        let latestVer = normalizeVersion(release.tagName)
        guard isNewerVersion(latestVer, than: currentVersion) else {
            return nil
        }

        guard let asset = selectMacOSAsset(from: release.assets),
              let dlURL = URL(string: asset.browserDownloadUrl) else {
            throw AppUpdaterError.missingPlatformAsset
        }

        var expectedHash: String? = nil
        if let sumsAsset = release.assets.first(where: { $0.name.uppercased() == "SHA256SUMS.TXT" }),
           let sumsURL = URL(string: sumsAsset.browserDownloadUrl) {
            var sumsReq = URLRequest(url: sumsURL)
            sumsReq.timeoutInterval = 8
            sumsReq.setValue("NodeDeck/\(currentVersion)", forHTTPHeaderField: "User-Agent")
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

    public static func sha256Hex(of fileURL: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        var hasher = SHA256()
        while autoreleasepool(invoking: {
            let chunk = handle.readData(ofLength: 256 * 1024)
            if chunk.isEmpty { return false }
            hasher.update(data: chunk)
            return true
        }) {}
        let digest = hasher.finalize()
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Downloads the macOS `.zip`, verifies SHA-256 (when published), unpacks `NodeDeck.app`
    /// into a clean staging directory, and returns the staged `NodeDeck.app` URL.
    public static func downloadAndStageMacOSUpdate(
        info: ReleaseUpdateInfo,
        onProgress: @escaping @Sendable (Int64, Int64) -> Void,
        onStageChanged: @escaping @Sendable (String) -> Void
    ) async throws -> URL {
        let workDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("nodedeck-update-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        let zipURL = workDir.appendingPathComponent(info.assetName)

        let delegate = ReleaseDownloadDelegate(
            destinationURL: zipURL,
            expectedBytes: info.assetSizeBytes,
            onProgress: onProgress
        )
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 30
        cfg.timeoutIntervalForResource = 1800
        let session = URLSession(configuration: cfg, delegate: delegate, delegateQueue: nil)

        var req = URLRequest(url: info.assetDownloadURL)
        req.setValue("NodeDeck/\(info.currentVersion)", forHTTPHeaderField: "User-Agent")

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

        onStageChanged("verifying")
        if let expected = info.expectedSHA256, !expected.isEmpty {
            let actual = try sha256Hex(of: zipURL)
            guard actual.caseInsensitiveCompare(expected) == .orderedSame else {
                try? FileManager.default.removeItem(at: workDir)
                throw AppUpdaterError.sha256Mismatch(expected: expected, actual: actual)
            }
        }

        let extractDir = workDir.appendingPathComponent("extracted", isDirectory: true)
        try FileManager.default.createDirectory(at: extractDir, withIntermediateDirectories: true)
        let ditto = ProcessRunner.run(
            executable: "/usr/bin/ditto",
            arguments: ["-x", "-k", zipURL.path, extractDir.path],
            timeout: 120
        )
        guard ditto.status == 0 else {
            try? FileManager.default.removeItem(at: workDir)
            throw AppUpdaterError.invalidBundle("Failed to unpack archive (exit \(ditto.status)).")
        }

        let stagedApp = extractDir.appendingPathComponent("NodeDeck.app", isDirectory: true)
        let stagedBinary = stagedApp.appendingPathComponent("Contents/MacOS/NodeDeck")
        guard FileManager.default.isExecutableFile(atPath: stagedBinary.path) else {
            try? FileManager.default.removeItem(at: workDir)
            throw AppUpdaterError.invalidBundle("NodeDeck.app binary missing inside archive.")
        }

        return stagedApp
    }

    /// Spawns a detached updater helper that waits for this PID to terminate, atomically replaces
    /// the `.app` bundle (with rollback protection), refreshes LaunchServices, and relaunches NodeDeck.
    public static func spawnMacOSReplaceAndRelaunch(
        stagedAppURL: URL,
        currentBundleURL: URL = Bundle.main.bundleURL
    ) throws {
        let targetAppURL: URL = {
            if currentBundleURL.pathExtension == "app",
               FileManager.default.isWritableFile(atPath: currentBundleURL.deletingLastPathComponent().path) {
                return currentBundleURL
            }
            return URL(fileURLWithPath: "/Applications/NodeDeck.app")
        }()

        let pid = ProcessInfo.processInfo.processIdentifier
        let workDir = stagedAppURL.deletingLastPathComponent().deletingLastPathComponent()
        let scriptURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("nodedeck-apply-update-\(UUID().uuidString).sh")

        func shQuote(_ s: String) -> String {
            "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
        }

        let script = """
        #!/bin/sh
        set -eu
        PID=\(pid)
        SRC=\(shQuote(stagedAppURL.path))
        DST=\(shQuote(targetAppURL.path))
        BAK="${DST}.updater-bak"
        WORK=\(shQuote(workDir.path))
        SELF=\(shQuote(scriptURL.path))
        LSREG="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"

        i=0
        while kill -0 "$PID" 2>/dev/null && [ "$i" -lt 60 ]; do
          sleep 0.2
          i=$((i + 1))
        done

        # Only restart nodedeck-host if its binary actually changed (avoid dropping active host/TCC unnecessarily).
        OLD_HOST="$DST/Contents/MacOS/nodedeck-host"
        NEW_HOST="$SRC/Contents/MacOS/nodedeck-host"
        if [ -f "$OLD_HOST" ] && [ -f "$NEW_HOST" ]; then
          OLD_SHA=$(shasum -a 256 "$OLD_HOST" 2>/dev/null | awk '{print $1}' || echo "")
          NEW_SHA=$(shasum -a 256 "$NEW_HOST" 2>/dev/null | awk '{print $1}' || echo "")
          if [ -n "$OLD_SHA" ] && [ "$OLD_SHA" != "$NEW_SHA" ]; then
            pkill -x nodedeck-host 2>/dev/null || true
            sleep 0.3
          fi
        fi

        rm -rf "$BAK"
        if [ -d "$DST" ]; then
          mv "$DST" "$BAK"
        fi

        if mv "$SRC" "$DST"; then
          rm -rf "$BAK"
        else
          if [ -d "$BAK" ]; then
            mv "$BAK" "$DST" || true
          fi
          exit 1
        fi

        xattr -dr com.apple.quarantine "$DST" 2>/dev/null || true
        if [ -x "$LSREG" ]; then
          "$LSREG" -f "$DST" 2>/dev/null || true
        fi

        open -a "$DST"
        rm -rf "$WORK" "$SELF"
        """

        try script.write(to: scriptURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: scriptURL.path)

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/sh")
        proc.arguments = [scriptURL.path]
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try proc.run()
    }
}

private final class ReleaseDownloadDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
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
