import Darwin
import Foundation

public struct FileTransferEntry: Identifiable, Hashable, Codable, Sendable {
    public let name: String
    public let path: String
    public let isDirectory: Bool
    public let size: UInt64
    public let modified: TimeInterval

    public var id: String { path }

    public init(name: String, path: String, isDirectory: Bool, size: UInt64, modified: TimeInterval) {
        self.name = name
        self.path = path
        self.isDirectory = isDirectory
        self.size = size
        self.modified = modified
    }

    enum CodingKeys: String, CodingKey {
        case name
        case path
        case isDirectory = "is_dir"
        case size
        case modified
    }
}

public enum FileTransferDirection: String, Sendable {
    case upload
    case download
}

public enum FileTransferStatus: Equatable, Sendable {
    case queued
    case transferring
    case completed
    case skipped
    case cancelled
    case failed(String)
}

public struct FileTransferTaskItem: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let fileName: String
    public let isDirectory: Bool
    public var size: UInt64
    public let direction: FileTransferDirection
    public var localPath: String
    public var remotePath: String
    public var conflictPolicy: FileConflictPolicy
    public var transport: FileTransferTransport
    public var bytesTransferred: UInt64
    public var speedBytesPerSec: Double
    public var status: FileTransferStatus

    public init(
        id: UUID = UUID(),
        fileName: String,
        isDirectory: Bool = false,
        size: UInt64,
        direction: FileTransferDirection,
        localPath: String,
        remotePath: String,
        conflictPolicy: FileConflictPolicy = .overwrite,
        transport: FileTransferTransport = .ssh,
        bytesTransferred: UInt64 = 0,
        speedBytesPerSec: Double = 0,
        status: FileTransferStatus = .queued
    ) {
        self.id = id
        self.fileName = fileName
        self.isDirectory = isDirectory
        self.size = size
        self.direction = direction
        self.localPath = localPath
        self.remotePath = remotePath
        self.conflictPolicy = conflictPolicy
        self.transport = transport
        self.bytesTransferred = bytesTransferred
        self.speedBytesPerSec = speedBytesPerSec
        self.status = status
    }

    public var progressFraction: Double {
        guard size > 0 else { return status == .completed ? 1.0 : 0.0 }
        return min(1.0, Double(bytesTransferred) / Double(size))
    }
}

public enum FileTransferError: LocalizedError {
    case sshFailed(String)
    case transferFailed(String)
    case invalidResponse(String)
    case permissionDenied(path: String, isRemote: Bool, message: String)
    case protectedSecurityPath(path: String, message: String)
    case cancelled

    public var errorDescription: String? {
        switch self {
        case .sshFailed(let msg): return msg
        case .transferFailed(let msg): return msg
        case .invalidResponse(let msg): return msg
        case .permissionDenied(_, _, let msg): return msg
        case .protectedSecurityPath(_, let msg): return msg
        case .cancelled: return "已取消传输"
        }
    }

    public var isPermissionDenied: Bool {
        if case .permissionDenied = self { return true }
        return false
    }

    public var isRemotePermissionDenied: Bool {
        if case .permissionDenied(_, let isRemote, _) = self { return isRemote }
        return false
    }

    public var isLocalPermissionDenied: Bool {
        if case .permissionDenied(_, let isRemote, _) = self { return !isRemote }
        return false
    }
}

public enum MacOSProtectedFolderAccess {
    public static let fullDiskAccessSettingsURL = URL(
        string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles"
    )!

    public static func isPOSIXPermissionErrno(_ code: Int32) -> Bool {
        code == EPERM || code == EACCES
    }

    public static func isPermissionError(_ error: Error) -> Bool {
        if let ft = error as? FileTransferError, ft.isPermissionDenied {
            return true
        }
        let ns = error as NSError
        if ns.domain == NSCocoaErrorDomain && (
            ns.code == NSFileReadNoPermissionError || ns.code == NSFileWriteNoPermissionError
        ) {
            return true
        }
        if ns.domain == NSPOSIXErrorDomain && (ns.code == Int(EPERM) || ns.code == Int(EACCES)) {
            return true
        }
        if let underlying = ns.userInfo[NSUnderlyingErrorKey] as? Error {
            return isPermissionError(underlying)
        }
        let desc = ns.localizedDescription.lowercased()
        return desc.contains("operation not permitted")
            || desc.contains("permission denied")
            || desc.contains("don’t have permission")
            || desc.contains("don't have permission")
            || desc.contains("没有查看它的权限")
            || desc.contains("没有权限")
    }

    public static func isTCCProtectedPath(_ rawPath: String) -> Bool {
        let expanded = (rawPath as NSString).expandingTildeInPath
        let std = URL(fileURLWithPath: expanded).standardizedFileURL.path
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let guarded = [
            "\(home)/Desktop",
            "\(home)/Documents",
            "\(home)/Downloads",
            "\(home)/Pictures",
            "\(home)/Movies",
            "\(home)/Music",
            "\(home)/Library",
            "/Volumes/"
        ]
        return guarded.contains { prefix in
            std == prefix || std.hasPrefix(prefix.hasSuffix("/") ? prefix : prefix + "/")
        }
    }

    /// Lightweight non-invasive check for macOS Full Disk Access.
    public static func hasFullDiskAccess() -> Bool {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let probes = [
            "\(home)/Library/Application Support/com.apple.TCC/TCC.db",
            "/Library/Application Support/com.apple.TCC/TCC.db",
            "\(home)/Library/Safari/Bookmarks.plist"
        ]
        for p in probes {
            if FileManager.default.fileExists(atPath: p) {
                return Darwin.access(p, R_OK) == 0
            }
        }
        // Fallback: check Desktop + Documents readability if present
        for dir in ["\(home)/Desktop", "\(home)/Documents", "\(home)/Downloads"] {
            if FileManager.default.fileExists(atPath: dir) {
                if (try? FileManager.default.contentsOfDirectory(atPath: dir)) == nil {
                    return false
                }
            }
        }
        return true
    }

    public static func friendlyPermissionMessage(for rawPath: String, isRemote: Bool) -> String {
        let folder = FileTransferService.baseName(of: rawPath)
        let target = folder.isEmpty ? rawPath : "「\(folder)」"
        if isRemote {
            return "目标 Mac 的系统隐私保护阻止了访问 \(target)。请在目标 Mac 上打开「系统设置 → 隐私与安全性 → 完全磁盘访问权限」，开启 NodeDeck 并重启后重试。"
        }
        return "macOS 隐私保护阻止了 NodeDeck 访问 \(target)。请在「系统设置 → 隐私与安全性 → 完全磁盘访问权限」中开启 NodeDeck（开启后重启 NodeDeck 即可正常传输）。"
    }

    public static func protectedSecurityPathMessage(for rawPath: String) -> String {
        let name = FileTransferService.baseName(of: rawPath)
        let target = name.isEmpty ? rawPath : "「\(name)」"
        return "安全策略已保护密钥与凭据路径 \(target)（如 .ssh 私钥或 NodeDeck 认证文件），不允许通过远端文件传输读写或删除。"
    }
}

public enum FileTransferService {
    private static var controlSocketDirectory: String {
        "/tmp/ndmux-\(getuid())"
    }

    private static var controlPathTemplate: String {
        "\(controlSocketDirectory)/%C"
    }

    private static func ensureControlDirectory() {
        let dir = controlSocketDirectory
        var isDir: ObjCBool = false
        if !FileManager.default.fileExists(atPath: dir, isDirectory: &isDir) || !isDir.boolValue {
            try? FileManager.default.createDirectory(
                atPath: dir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        }
    }

    public static func localHomeDirectory() -> String {
        FileManager.default.homeDirectoryForCurrentUser.path
    }

    public static func isWindowsPath(_ path: String) -> Bool {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.count >= 2 {
            let idx1 = trimmed.index(after: trimmed.startIndex)
            if trimmed[trimmed.startIndex].isLetter && trimmed[idx1] == ":" {
                return true
            }
        }
        return trimmed.contains("\\")
    }

    public static func parentPath(of path: String) -> String {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "~" }
        if isWindowsPath(trimmed) {
            let norm = trimmed.replacingOccurrences(of: "/", with: "\\")
            var stripped = norm
            while stripped.count > 3 && stripped.hasSuffix("\\") {
                stripped.removeLast()
            }
            if stripped.count <= 3 && stripped.hasSuffix(":\\") {
                return stripped
            }
            if let lastSlash = stripped.lastIndex(of: "\\") {
                let prefix = String(stripped[..<lastSlash])
                if prefix.count == 2 && prefix.hasSuffix(":") {
                    return prefix + "\\"
                }
                return prefix
            }
            return stripped
        } else {
            var stripped = trimmed
            while stripped.count > 1 && stripped.hasSuffix("/") {
                stripped.removeLast()
            }
            if stripped == "/" || stripped == "~" {
                return stripped
            }
            if let lastSlash = stripped.lastIndex(of: "/") {
                let prefix = String(stripped[..<lastSlash])
                return prefix.isEmpty ? "/" : prefix
            }
            return "/"
        }
    }

    public static func joinPath(_ dir: String, _ name: String) -> String {
        let trimmed = dir.trimmingCharacters(in: .whitespacesAndNewlines)
        if isWindowsPath(trimmed) {
            let sep = trimmed.contains("\\") ? "\\" : "/"
            if trimmed.hasSuffix("\\") || trimmed.hasSuffix("/") {
                return trimmed + name
            }
            return trimmed + sep + name
        } else {
            if trimmed.isEmpty || trimmed == "/" {
                return "/" + name
            }
            if trimmed.hasSuffix("/") {
                return trimmed + name
            }
            return trimmed + "/" + name
        }
    }

    public static func baseName(of path: String) -> String {
        var stripped = path.trimmingCharacters(in: .whitespacesAndNewlines)
        while stripped.count > 1 && (stripped.hasSuffix("/") || stripped.hasSuffix("\\")) {
            stripped.removeLast()
        }
        if let idx = stripped.lastIndex(where: { $0 == "/" || $0 == "\\" }) {
            let next = stripped.index(after: idx)
            if next < stripped.endIndex {
                return String(stripped[next...])
            }
        }
        return stripped
    }

    public static func listLocalDirectory(at path: String) throws -> (cwd: String, entries: [FileTransferEntry]) {
        let expanded = (path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "~" : path)
        let resolved = (expanded as NSString).expandingTildeInPath
        let url = URL(fileURLWithPath: resolved).standardizedFileURL

        let keys: Set<URLResourceKey> = [
            .nameKey,
            .isDirectoryKey,
            .fileSizeKey,
            .contentModificationDateKey
        ]
        let items: [URL]
        do {
            items = try FileManager.default.contentsOfDirectory(
                at: url,
                includingPropertiesForKeys: Array(keys),
                options: []
            )
        } catch {
            if MacOSProtectedFolderAccess.isPermissionError(error) {
                throw FileTransferError.permissionDenied(
                    path: url.path,
                    isRemote: false,
                    message: MacOSProtectedFolderAccess.friendlyPermissionMessage(for: url.path, isRemote: false)
                )
            }
            throw error
        }

        var entries: [FileTransferEntry] = []
        entries.reserveCapacity(items.count)
        for itemURL in items {
            let name = itemURL.lastPathComponent
            if name == ".DS_Store" { continue }
            let vals = try? itemURL.resourceValues(forKeys: keys)
            let isDir = vals?.isDirectory ?? false
            let size = isDir ? 0 : UInt64(max(0, vals?.fileSize ?? 0))
            let modified = vals?.contentModificationDate?.timeIntervalSince1970 ?? 0
            entries.append(
                FileTransferEntry(
                    name: name,
                    path: itemURL.path,
                    isDirectory: isDir,
                    size: size,
                    modified: modified
                )
            )
        }
        entries.sort { lhs, rhs in
            if lhs.isDirectory != rhs.isDirectory {
                return lhs.isDirectory && !rhs.isDirectory
            }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
        return (url.path, entries)
    }

    public static func createLocalDirectory(parent: String, name: String) throws -> String {
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanName.isEmpty, !cleanName.contains("/"), !cleanName.contains("\\") else {
            throw FileTransferError.invalidResponse("Invalid folder name")
        }
        let target = joinPath(parent, cleanName)
        do {
            try FileManager.default.createDirectory(atPath: target, withIntermediateDirectories: true)
        } catch {
            if MacOSProtectedFolderAccess.isPermissionError(error) {
                throw FileTransferError.permissionDenied(
                    path: parent,
                    isRemote: false,
                    message: MacOSProtectedFolderAccess.friendlyPermissionMessage(for: parent, isRemote: false)
                )
            }
            throw error
        }
        return target
    }

    public static func deleteLocalItem(at path: String) throws {
        do {
            try FileManager.default.removeItem(atPath: path)
        } catch {
            if MacOSProtectedFolderAccess.isPermissionError(error) {
                throw FileTransferError.permissionDenied(
                    path: path,
                    isRemote: false,
                    message: MacOSProtectedFolderAccess.friendlyPermissionMessage(for: path, isRemote: false)
                )
            }
            throw error
        }
    }

    // MARK: - SSH / SCP Helpers (with ControlMaster Multiplexing)

    private static func sshBaseArgs(for host: SSHHost, forSCP: Bool, multiplex: Bool = true) -> ([String], String) {
        var args: [String] = [
            "-o", "BatchMode=yes",
            "-o", "ConnectTimeout=10",
            "-o", "ServerAliveInterval=10",
            "-o", "ServerAliveCountMax=2",
            "-o", "IPQoS=none",
            "-o", "StrictHostKeyChecking=accept-new",
            "-o", "LogLevel=ERROR"
        ]
        if !forSCP {
            args.insert("-T", at: 0)
        }
        if multiplex {
            ensureControlDirectory()
            args.append(contentsOf: [
                "-o", "ControlMaster=auto",
                "-o", "ControlPath=\(controlPathTemplate)",
                "-o", "ControlPersist=90"
            ])
        } else {
            args.append(contentsOf: ["-o", "ControlMaster=no"])
        }
        if host.port > 0 && host.port != 22 {
            args.append(forSCP ? "-P" : "-p")
            args.append("\(host.port)")
        }
        if let idFile = host.identityFile, !idFile.isEmpty {
            args.append("-i")
            args.append((idFile as NSString).expandingTildeInPath)
        }
        if let jump = host.proxyJump, !jump.isEmpty {
            args.append("-J")
            args.append(jump)
        }
        let dest: String
        if !host.user.isEmpty && !host.hostName.isEmpty {
            dest = "\(host.user)@\(host.hostName)"
        } else {
            dest = host.alias
        }
        return (args, dest)
    }

    private static func runSSH(host: SSHHost, remoteCommand: String, timeout: TimeInterval = 15) -> ProcessRunResult {
        let (baseArgs, dest) = sshBaseArgs(for: host, forSCP: false, multiplex: true)
        var args = baseArgs
        args.append(dest)
        args.append(remoteCommand)
        return ProcessRunner.run(executable: "/usr/bin/ssh", arguments: args, timeout: timeout)
    }

    private static func encodePSUTF16LE(_ script: String) -> String {
        var utf16le = Data()
        utf16le.reserveCapacity(script.utf16.count * 2)
        for unit in script.utf16 {
            var le = unit.littleEndian
            withUnsafeBytes(of: &le) { utf16le.append(contentsOf: $0) }
        }
        return utf16le.base64EncodedString()
    }

    private struct RemoteListPayload: Decodable {
        let cwd: String
        let entries: [FileTransferEntry]
    }

    public static func detectBestTransport(
        peerAddress: String?,
        peerAuthToken: String,
        peerClientToken: String = ""
    ) async -> FileTransferTransport {
        if let addr = peerAddress, !addr.isEmpty, !peerAuthToken.isEmpty {
            if let ping = await PeerFileTransferClient.ping(
                host: addr,
                authToken: peerAuthToken,
                clientToken: peerClientToken,
                timeoutMs: 900
            ), ping.ok, (ping.auth_required != true || ping.authorized == true) {
                return .peerAgent
            }
        }
        return .ssh
    }

    public static func listRemoteDirectory(
        host: SSHHost,
        path: String,
        peerAddress: String? = nil,
        peerAuthToken: String = "",
        peerClientToken: String = ""
    ) async throws -> (cwd: String, entries: [FileTransferEntry]) {
        if let addr = peerAddress, !addr.isEmpty, !peerAuthToken.isEmpty {
            do {
                return try await PeerFileTransferClient.listDirectory(
                    host: addr,
                    authToken: peerAuthToken,
                    clientToken: peerClientToken,
                    path: path
                )
            } catch let err as FileTransferError {
                switch err {
                case .permissionDenied, .protectedSecurityPath:
                    throw err
                default:
                    break
                }
            } catch {
                // Fall through to SSH if Peer File Agent is unreachable
            }
        }

        return try await Task.detached(priority: .userInitiated) {
            let reqPath = path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "~" : path
            let pB64 = Data(reqPath.utf8).base64EncodedString()

            // Try POSIX python3 first (fast, exact epoch mtime)
            if !isWindowsPath(reqPath) {
                let py = """
                import base64, json, os, stat
                req = base64.b64decode('\(pB64)').decode('utf-8')
                target = os.path.abspath(os.path.expanduser(req or '~'))
                items = []
                for name in sorted(os.listdir(target), key=lambda x: x.lower()):
                    full = os.path.join(target, name)
                    try:
                        st = os.stat(full)
                        items.append({
                            'name': name,
                            'path': full,
                            'is_dir': stat.S_ISDIR(st.st_mode),
                            'size': 0 if stat.S_ISDIR(st.st_mode) else int(st.st_size),
                            'modified': int(st.st_mtime)
                        })
                    except Exception:
                        pass
                items.sort(key=lambda x: (not x['is_dir'], x['name'].lower()))
                print(json.dumps({'cwd': target, 'entries': items}, ensure_ascii=False))
                """
                let pyB64 = Data(py.utf8).base64EncodedString()
                let cmd = "python3 -c \"import base64; exec(base64.b64decode('\(pyB64)').decode())\""
                let res = runSSH(host: host, remoteCommand: cmd, timeout: 15)
                if !res.timedOut, res.status == 0,
                   let jsonLine = res.stdout.split(whereSeparator: \.isNewline).reversed().first(where: { $0.trimmingCharacters(in: .whitespaces).hasPrefix("{") }),
                   let data = String(jsonLine).data(using: .utf8),
                   let parsed = try? JSONDecoder().decode(RemoteListPayload.self, from: data)
                {
                    return (parsed.cwd, parsed.entries)
                }
            }

            // Fallback: PowerShell (Windows OpenSSH remote host without Python)
            let ps = """
            $ProgressPreference = 'SilentlyContinue'
            [Console]::OutputEncoding = [System.Text.Encoding]::UTF8
            $req = [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('\(pB64)'))
            if ([string]::IsNullOrWhiteSpace($req) -or $req -eq '~') { $target = $HOME } else { $target = $req }
            $resolved = (Resolve-Path -LiteralPath $target).Path
            $items = @()
            Get-ChildItem -LiteralPath $resolved -Force -ErrorAction SilentlyContinue | ForEach-Object {
                $isDir = $_.PSIsContainer
                $epoch = [int64]($_.LastWriteTimeUtc - [datetime]'1970-01-01T00:00:00Z').TotalSeconds
                $sz = if ($isDir) { 0 } else { [int64]$_.Length }
                $items += [ordered]@{ name=$_.Name; path=$_.FullName; is_dir=$isDir; size=$sz; modified=$epoch }
            }
            $items = @($items | Sort-Object @{Expression={-not $_.is_dir}}, @{Expression={$_.name.ToLower()}})
            @{ cwd=$resolved; entries=$items } | ConvertTo-Json -Depth 4 -Compress
            """
            let psEnc = encodePSUTF16LE(ps)
            let psRes = runSSH(host: host, remoteCommand: "powershell -NoProfile -NonInteractive -EncodedCommand \(psEnc)", timeout: 18)
            guard !psRes.timedOut, psRes.status == 0 else {
                let err = psRes.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                throw FileTransferError.sshFailed(err.isEmpty ? "无法读取远端目录（请确认 SSH 或 NodeDeck 直传服务连通）" : err)
            }
            guard let jsonLine = psRes.stdout.split(whereSeparator: \.isNewline).reversed().first(where: { $0.trimmingCharacters(in: .whitespaces).hasPrefix("{") }),
                  let data = String(jsonLine).data(using: .utf8),
                  let parsed = try? JSONDecoder().decode(RemoteListPayload.self, from: data)
            else {
                throw FileTransferError.invalidResponse("远端目录返回格式异常")
            }
            return (parsed.cwd, parsed.entries)
        }.value
    }

    public static func createRemoteDirectory(
        host: SSHHost,
        parent: String,
        name: String,
        peerAddress: String? = nil,
        peerAuthToken: String = "",
        peerClientToken: String = ""
    ) async throws -> String {
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanName.isEmpty, !cleanName.contains("/"), !cleanName.contains("\\") else {
            throw FileTransferError.invalidResponse("无效的文件夹名称")
        }
        let target = joinPath(parent, cleanName)
        if let addr = peerAddress, !addr.isEmpty, !peerAuthToken.isEmpty {
            do {
                try await PeerFileTransferClient.createDirectory(
                    host: addr, authToken: peerAuthToken, clientToken: peerClientToken, path: target
                )
                return target
            } catch let err as FileTransferError {
                switch err {
                case .permissionDenied, .protectedSecurityPath:
                    throw err
                default:
                    break
                }
            } catch {
                // Fall through to SSH if Peer File Agent is unreachable
            }
        }

        try await Task.detached(priority: .userInitiated) {
            let pB64 = Data(target.utf8).base64EncodedString()
            if !isWindowsPath(target) {
                let cmd = "python3 -c \"import base64,os; os.makedirs(os.path.expanduser(base64.b64decode('\(pB64)').decode()), exist_ok=True)\""
                let res = runSSH(host: host, remoteCommand: cmd, timeout: 12)
                if !res.timedOut, res.status == 0 {
                    return
                }
            }
            let ps = "$ProgressPreference='SilentlyContinue'; $p = [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('\(pB64)')); New-Item -ItemType Directory -Force -Path $p | Out-Null"
            let psEnc = encodePSUTF16LE(ps)
            let psRes = runSSH(host: host, remoteCommand: "powershell -NoProfile -NonInteractive -EncodedCommand \(psEnc)", timeout: 15)
            guard !psRes.timedOut, psRes.status == 0 else {
                throw FileTransferError.sshFailed(psRes.stderr.trimmingCharacters(in: .whitespacesAndNewlines))
            }
        }.value
        return target
    }

    public static func deleteRemoteItem(
        host: SSHHost,
        path: String,
        peerAddress: String? = nil,
        peerAuthToken: String = "",
        peerClientToken: String = ""
    ) async throws {
        if let addr = peerAddress, !addr.isEmpty, !peerAuthToken.isEmpty {
            do {
                try await PeerFileTransferClient.deleteItem(
                    host: addr, authToken: peerAuthToken, clientToken: peerClientToken, path: path
                )
                return
            } catch let err as FileTransferError {
                switch err {
                case .permissionDenied, .protectedSecurityPath:
                    throw err
                default:
                    break
                }
            } catch {
                // Fall through to SSH if Peer File Agent is unreachable
            }
        }

        try await Task.detached(priority: .userInitiated) {
            let pB64 = Data(path.utf8).base64EncodedString()
            if !isWindowsPath(path) {
                let cmd = "python3 -c \"import base64,os,shutil; p=os.path.expanduser(base64.b64decode('\(pB64)').decode()); shutil.rmtree(p) if os.path.isdir(p) else os.remove(p)\""
                let res = runSSH(host: host, remoteCommand: cmd, timeout: 15)
                if !res.timedOut, res.status == 0 {
                    return
                }
            }
            let ps = "$ProgressPreference='SilentlyContinue'; $p = [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('\(pB64)')); Remove-Item -LiteralPath $p -Recurse -Force"
            let psEnc = encodePSUTF16LE(ps)
            let psRes = runSSH(host: host, remoteCommand: "powershell -NoProfile -NonInteractive -EncodedCommand \(psEnc)", timeout: 15)
            guard !psRes.timedOut, psRes.status == 0 else {
                throw FileTransferError.sshFailed(psRes.stderr.trimmingCharacters(in: .whitespacesAndNewlines))
            }
        }.value
    }

    private static func normalizeSCPRemotePath(_ remotePath: String) -> String {
        if isWindowsPath(remotePath) {
            return remotePath.replacingOccurrences(of: "\\", with: "/")
        }
        return remotePath
    }

    private static func computeLocalDirectorySize(_ path: String) -> UInt64 {
        var total: UInt64 = 0
        let url = URL(fileURLWithPath: path)
        if let enumerator = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey]) {
            for case let fileURL as URL in enumerator {
                if let vals = try? fileURL.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey]),
                   vals.isDirectory != true {
                    total &+= UInt64(max(0, vals.fileSize ?? 0))
                }
            }
        }
        return total
    }

    // MARK: - Streaming Upload & Download (Progress + Speed + Cancel + Conflict Policy)

    public static func uploadItemWithProgress(
        host: SSHHost,
        localPath: String,
        remoteDir: String,
        conflict: FileConflictPolicy = .overwrite,
        peerAddress: String? = nil,
        peerAuthToken: String = "",
        peerClientToken: String = "",
        cancelToken: FileTransferCancellationToken? = nil,
        onProgress: (@Sendable (FileTransferProgress) -> Void)? = nil
    ) async throws -> FileTransferOutcome {
        if cancelToken?.isCancelled == true {
            throw FileTransferError.cancelled
        }
        // 1. Prefer Zero-SSH Peer File Agent when available and authorized
        if let addr = peerAddress, !addr.isEmpty, !peerAuthToken.isEmpty {
            if let ping = await PeerFileTransferClient.ping(
                host: addr, authToken: peerAuthToken, clientToken: peerClientToken, timeoutMs: 900
            ), ping.ok, (ping.auth_required != true || ping.authorized == true) {
                return try await PeerFileTransferClient.uploadItem(
                    host: addr,
                    authToken: peerAuthToken,
                    clientToken: peerClientToken,
                    localPath: localPath,
                    remoteDir: remoteDir,
                    conflict: conflict,
                    cancelToken: cancelToken,
                    onProgress: onProgress
                )
            }
        }

        // 2. Multiplexed SSH Streaming (files) or cancellable SCP (folders)
        var isDirObj: ObjCBool = false
        guard FileManager.default.fileExists(atPath: localPath, isDirectory: &isDirObj) else {
            throw FileTransferError.transferFailed("本地文件不存在: \(localPath)")
        }
        let isDir = isDirObj.boolValue
        // Pre-flight macOS TCC readability check so protected folders never fail obscurely inside scp/ssh
        do {
            if isDir {
                _ = try FileManager.default.contentsOfDirectory(atPath: localPath)
            } else {
                let h = try FileHandle(forReadingFrom: URL(fileURLWithPath: localPath))
                try? h.close()
            }
        } catch {
            if MacOSProtectedFolderAccess.isPermissionError(error)
                || MacOSProtectedFolderAccess.isTCCProtectedPath(localPath) {
                throw FileTransferError.permissionDenied(
                    path: localPath,
                    isRemote: false,
                    message: MacOSProtectedFolderAccess.friendlyPermissionMessage(for: localPath, isRemote: false)
                )
            }
            throw error
        }
        let itemName = baseName(of: localPath)

        // Resolve conflict against remote directory
        var finalName = itemName
        if conflict != .overwrite {
            let (_, existingEntries) = (try? await listRemoteDirectory(host: host, path: remoteDir)) ?? (remoteDir, [])
            let existingNames = Set(existingEntries.map(\.name))
            if existingNames.contains(where: { $0.caseInsensitiveCompare(itemName) == .orderedSame }) {
                switch conflict {
                case .skip:
                    return FileTransferOutcome(finalPath: joinPath(remoteDir, itemName), bytesTransferred: 0, skipped: true)
                case .rename:
                    finalName = PeerFileAgentProtocol.makeNonCollidingName(originalName: itemName, isDirectory: isDir, existingNames: existingNames)
                case .overwrite:
                    break
                }
            }
        }
        let remoteDestPath = joinPath(remoteDir, finalName)

        if !isDir && !isWindowsPath(remoteDestPath) {
            return try await streamSSHUploadSingleFile(
                host: host,
                localFilePath: localPath,
                remoteDestPath: remoteDestPath,
                cancelToken: cancelToken,
                onProgress: onProgress
            )
        }

        // Windows OpenSSH (native sftp-server.exe via scp, avoids PowerShell stdin/ConPTY stalls)
        // and recursive directory uploads via cancellable scp
        return try await Task.detached(priority: .userInitiated) {
            let startedAt = Date()
            let totalBytes: UInt64
            if isDir {
                totalBytes = computeLocalDirectorySize(localPath)
            } else {
                let attrs = try? FileManager.default.attributesOfItem(atPath: localPath)
                totalBytes = (attrs?[.size] as? NSNumber)?.uint64Value ?? 0
            }
            onProgress?(FileTransferProgress(bytesTransferred: 0, totalBytes: totalBytes, speedBytesPerSec: 0))

            let (baseArgs, dest) = sshBaseArgs(for: host, forSCP: true, multiplex: false)
            var args = baseArgs
            if isDir {
                args.append("-r")
            }
            args.append(localPath)
            let remoteTargetForSCP = normalizeSCPRemotePath(finalName == itemName ? remoteDir : remoteDestPath)
            args.append("\(dest):\(remoteTargetForSCP)")

            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/scp")
            proc.arguments = args
            let errPipe = Pipe()
            proc.standardOutput = FileHandle.nullDevice
            proc.standardError = errPipe
            proc.standardInput = FileHandle.nullDevice
            try proc.run()
            cancelToken?.registerChildPid(proc.processIdentifier)
            defer { cancelToken?.clearChildPid() }
            proc.waitUntilExit()

            if cancelToken?.isCancelled == true {
                throw FileTransferError.cancelled
            }
            if proc.terminationStatus != 0 {
                let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
                let err = String(decoding: errData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                throw FileTransferError.transferFailed(err.isEmpty ? "上传失败（exit \(proc.terminationStatus)）" : err)
            }
            let elapsed = max(0.05, Date().timeIntervalSince(startedAt))
            onProgress?(FileTransferProgress(bytesTransferred: totalBytes, totalBytes: totalBytes, speedBytesPerSec: Double(totalBytes) / elapsed))
            return FileTransferOutcome(finalPath: remoteDestPath, bytesTransferred: totalBytes, skipped: false)
        }.value
    }

    public static func downloadItemWithProgress(
        host: SSHHost,
        remotePath: String,
        localDir: String,
        isDirectoryHint: Bool = false,
        sizeHint: UInt64 = 0,
        conflict: FileConflictPolicy = .overwrite,
        peerAddress: String? = nil,
        peerAuthToken: String = "",
        peerClientToken: String = "",
        cancelToken: FileTransferCancellationToken? = nil,
        onProgress: (@Sendable (FileTransferProgress) -> Void)? = nil
    ) async throws -> FileTransferOutcome {
        if cancelToken?.isCancelled == true {
            throw FileTransferError.cancelled
        }
        // 1. Prefer Zero-SSH Peer File Agent when available and authorized
        if let addr = peerAddress, !addr.isEmpty, !peerAuthToken.isEmpty {
            if let ping = await PeerFileTransferClient.ping(
                host: addr, authToken: peerAuthToken, clientToken: peerClientToken, timeoutMs: 900
            ), ping.ok, (ping.auth_required != true || ping.authorized == true) {
                return try await PeerFileTransferClient.downloadItem(
                    host: addr,
                    authToken: peerAuthToken,
                    clientToken: peerClientToken,
                    remotePath: remotePath,
                    localDir: localDir,
                    conflict: conflict,
                    cancelToken: cancelToken,
                    onProgress: onProgress
                )
            }
        }

        // 2. Resolve local conflict policy
        try FileManager.default.createDirectory(atPath: localDir, withIntermediateDirectories: true)
        let itemName = baseName(of: remotePath)
        let existingNames = Set((try? FileManager.default.contentsOfDirectory(atPath: localDir)) ?? [])
        var finalName = itemName
        if existingNames.contains(where: { $0.caseInsensitiveCompare(itemName) == .orderedSame }) {
            switch conflict {
            case .skip:
                return FileTransferOutcome(finalPath: joinPath(localDir, itemName), bytesTransferred: 0, skipped: true)
            case .rename:
                finalName = PeerFileAgentProtocol.makeNonCollidingName(originalName: itemName, isDirectory: isDirectoryHint, existingNames: existingNames)
            case .overwrite:
                break
            }
        }
        let localDestPath = joinPath(localDir, finalName)

        if !isDirectoryHint && !isWindowsPath(remotePath) {
            return try await streamSSHDownloadSingleFile(
                host: host,
                remoteFilePath: remotePath,
                localDestPath: localDestPath,
                expectedSize: sizeHint,
                cancelToken: cancelToken,
                onProgress: onProgress
            )
        }

        // Windows OpenSSH (native sftp-server.exe via scp) and recursive directory download via cancellable scp
        return try await Task.detached(priority: .userInitiated) {
            let startedAt = Date()
            let (baseArgs, dest) = sshBaseArgs(for: host, forSCP: true, multiplex: false)
            var args = baseArgs
            if isDirectoryHint {
                args.append("-r")
            }
            args.append("\(dest):\(normalizeSCPRemotePath(remotePath))")
            args.append(finalName == itemName ? localDir : localDestPath)

            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/scp")
            proc.arguments = args
            let errPipe = Pipe()
            proc.standardOutput = FileHandle.nullDevice
            proc.standardError = errPipe
            proc.standardInput = FileHandle.nullDevice
            try proc.run()
            cancelToken?.registerChildPid(proc.processIdentifier)
            defer { cancelToken?.clearChildPid() }

            // Poll growing destination size every 120ms for live byte progress & speed during scp download
            while proc.isRunning {
                if cancelToken?.isCancelled == true {
                    proc.terminate()
                    break
                }
                if !isDirectoryHint,
                   let attrs = try? FileManager.default.attributesOfItem(atPath: localDestPath),
                   let curBytes = (attrs[.size] as? NSNumber)?.uint64Value {
                    let elapsed = max(0.05, Date().timeIntervalSince(startedAt))
                    onProgress?(FileTransferProgress(
                        bytesTransferred: curBytes,
                        totalBytes: max(sizeHint, curBytes),
                        speedBytesPerSec: Double(curBytes) / elapsed
                    ))
                }
                usleep(120_000)
            }
            proc.waitUntilExit()

            if cancelToken?.isCancelled == true {
                try? FileManager.default.removeItem(atPath: localDestPath)
                throw FileTransferError.cancelled
            }
            if proc.terminationStatus != 0 {
                let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
                let err = String(decoding: errData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                throw FileTransferError.transferFailed(err.isEmpty ? "下载失败（exit \(proc.terminationStatus)）" : err)
            }
            let totalBytes: UInt64
            if isDirectoryHint {
                totalBytes = computeLocalDirectorySize(localDestPath)
            } else {
                let attrs = try? FileManager.default.attributesOfItem(atPath: localDestPath)
                totalBytes = (attrs?[.size] as? NSNumber)?.uint64Value ?? sizeHint
            }
            let elapsed = max(0.05, Date().timeIntervalSince(startedAt))
            onProgress?(FileTransferProgress(bytesTransferred: totalBytes, totalBytes: max(sizeHint, totalBytes), speedBytesPerSec: Double(totalBytes) / elapsed))
            return FileTransferOutcome(finalPath: localDestPath, bytesTransferred: totalBytes, skipped: false)
        }.value
    }

    private static func streamSSHUploadSingleFile(
        host: SSHHost,
        localFilePath: String,
        remoteDestPath: String,
        cancelToken: FileTransferCancellationToken?,
        onProgress: (@Sendable (FileTransferProgress) -> Void)?
    ) async throws -> FileTransferOutcome {
        try await Task.detached(priority: .userInitiated) {
            let attrs = try FileManager.default.attributesOfItem(atPath: localFilePath)
            let fileSize = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
            guard let fileHandle = FileHandle(forReadingAtPath: localFilePath) else {
                throw FileTransferError.transferFailed("无法读取本地文件: \(localFilePath)")
            }
            defer { try? fileHandle.close() }

            let (baseArgs, dest) = sshBaseArgs(for: host, forSCP: false, multiplex: false)
            var args = baseArgs
            args.append(dest)
            let isWinRemote = isWindowsPath(remoteDestPath)
            if isWinRemote {
                let pB64 = Data(remoteDestPath.utf8).base64EncodedString()
                let ps = """
                $ErrorActionPreference='Stop'
                $ProgressPreference='SilentlyContinue'
                $dst=[System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('\(pB64)'))
                $tmp=$dst + '.ndpart'
                $rem=[int64]\(fileSize)
                $fs=[System.IO.File]::Create($tmp)
                try {
                    $inp=[Console]::OpenStandardInput()
                    [Console]::Out.WriteLine('ND_READY'); [Console]::Out.Flush()
                    $buf=New-Object byte[] 65536
                    while ($rem -gt 0) {
                        $want=[int][Math]::Min([int64]$buf.Length, $rem)
                        $n=$inp.Read($buf, 0, $want)
                        if ($n -le 0) { break }
                        $fs.Write($buf, 0, $n)
                        $rem -= $n
                    }
                } finally { $fs.Dispose() }
                if ($rem -ne 0) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue; throw "Incomplete upload ($rem bytes remaining)" }
                if (Test-Path -LiteralPath $dst) { Remove-Item -LiteralPath $dst -Force }
                Move-Item -LiteralPath $tmp -Destination $dst -Force
                """
                args.append(contentsOf: ["powershell", "-NoProfile", "-NonInteractive", "-EncodedCommand", encodePSUTF16LE(ps)])
            } else {
                let tmpRemote = remoteDestPath + ".ndpart"
                args.append("printf 'ND_READY\\n' && cat > \(Shell.quote(tmpRemote)) && mv -f \(Shell.quote(tmpRemote)) \(Shell.quote(remoteDestPath))")
            }

            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
            proc.arguments = args
            let inPipe = Pipe()
            let outPipe = Pipe()
            let errPipe = Pipe()
            proc.standardInput = inPipe
            proc.standardOutput = outPipe
            proc.standardError = errPipe
            final class ErrBox: @unchecked Sendable {
                private let lock = NSLock()
                private var buf = Data()
                func append(_ d: Data) { lock.lock(); buf.append(d); lock.unlock() }
                func text() -> String {
                    lock.lock(); defer { lock.unlock() }
                    return String(decoding: buf, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                }
            }
            let errBox = ErrBox()
            errPipe.fileHandleForReading.readabilityHandler = { h in
                let d = h.availableData
                if d.isEmpty { h.readabilityHandler = nil } else { errBox.append(d) }
            }
            try proc.run()
            cancelToken?.registerChildPid(proc.processIdentifier)
            defer {
                cancelToken?.clearChildPid()
                errPipe.fileHandleForReading.readabilityHandler = nil
            }

            // Wait until remote shell/PowerShell prints ND_READY so stdin bytes are never sent before
            // the remote reader is open (prevents Windows OpenSSH early-EOF hangs and ensures real transfer speed).
            let outHandle = outPipe.fileHandleForReading
            var readyBuf = Data()
            let readyMarker = Data("ND_READY".utf8)
            while readyBuf.range(of: readyMarker) == nil {
                if cancelToken?.isCancelled == true { break }
                let d = outHandle.availableData
                if d.isEmpty { break }
                readyBuf.append(d)
                if readyBuf.count > 4096 { break }
            }
            let transferStartedAt = Date()

            let writeHandle = inPipe.fileHandleForWriting
            var sent: UInt64 = 0
            var lastReport = Date.distantPast
            var writeFailed = false

            while sent < fileSize {
                if cancelToken?.isCancelled == true {
                    break
                }
                let chunk = (try? fileHandle.read(upToCount: 32 * 1024)) ?? Data()
                if chunk.isEmpty { break }
                do {
                    try writeHandle.write(contentsOf: chunk)
                    sent += UInt64(chunk.count)
                } catch {
                    writeFailed = true
                    break
                }
                let now = Date()
                if now.timeIntervalSince(lastReport) >= 0.08 || sent >= fileSize {
                    lastReport = now
                    let elapsed = max(0.05, now.timeIntervalSince(transferStartedAt))
                    onProgress?(FileTransferProgress(
                        bytesTransferred: sent,
                        totalBytes: fileSize,
                        speedBytesPerSec: Double(sent) / elapsed
                    ))
                }
            }
            try? writeHandle.close()
            proc.waitUntilExit()
            errPipe.fileHandleForReading.readabilityHandler = nil

            if cancelToken?.isCancelled == true {
                throw FileTransferError.cancelled
            }
            if writeFailed || proc.terminationStatus != 0 {
                let err = errBox.text()
                throw FileTransferError.transferFailed(err.isEmpty ? "上传失败（exit \(proc.terminationStatus)）" : err)
            }
            let elapsed = max(0.05, Date().timeIntervalSince(transferStartedAt))
            onProgress?(FileTransferProgress(bytesTransferred: fileSize, totalBytes: fileSize, speedBytesPerSec: Double(fileSize) / elapsed))
            return FileTransferOutcome(finalPath: remoteDestPath, bytesTransferred: fileSize, skipped: false)
        }.value
    }

    private static func streamSSHDownloadSingleFile(
        host: SSHHost,
        remoteFilePath: String,
        localDestPath: String,
        expectedSize: UInt64,
        cancelToken: FileTransferCancellationToken?,
        onProgress: (@Sendable (FileTransferProgress) -> Void)?
    ) async throws -> FileTransferOutcome {
        try await Task.detached(priority: .userInitiated) {
            let startedAt = Date()
            let partPath = localDestPath + ".ndpart-\(UUID().uuidString.prefix(6))"
            guard FileManager.default.createFile(atPath: partPath, contents: nil),
                  let outHandle = FileHandle(forWritingAtPath: partPath) else {
                throw FileTransferError.transferFailed("无法创建本地文件: \(localDestPath)")
            }

            let (baseArgs, dest) = sshBaseArgs(for: host, forSCP: false, multiplex: false)
            var args = baseArgs
            args.append(dest)
            if isWindowsPath(remoteFilePath) {
                let pB64 = Data(remoteFilePath.utf8).base64EncodedString()
                let ps = """
                $ErrorActionPreference='Stop'
                $ProgressPreference='SilentlyContinue'
                $src=[System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('\(pB64)'))
                $fs=[System.IO.File]::OpenRead($src)
                try { $fs.CopyTo([Console]::OpenStandardOutput()) } finally { $fs.Dispose() }
                """
                args.append(contentsOf: ["powershell", "-NoProfile", "-NonInteractive", "-EncodedCommand", encodePSUTF16LE(ps)])
            } else {
                args.append("cat \(Shell.quote(remoteFilePath))")
            }

            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
            proc.arguments = args
            let outPipe = Pipe()
            let errPipe = Pipe()
            proc.standardInput = FileHandle.nullDevice
            proc.standardOutput = outPipe
            proc.standardError = errPipe
            final class DlErrBox: @unchecked Sendable {
                private let lock = NSLock()
                private var buf = Data()
                func append(_ d: Data) { lock.lock(); buf.append(d); lock.unlock() }
                func text() -> String {
                    lock.lock(); defer { lock.unlock() }
                    return String(decoding: buf, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                }
            }
            let errBox = DlErrBox()
            errPipe.fileHandleForReading.readabilityHandler = { h in
                let d = h.availableData
                if d.isEmpty { h.readabilityHandler = nil } else { errBox.append(d) }
            }
            try proc.run()
            cancelToken?.registerChildPid(proc.processIdentifier)
            defer {
                cancelToken?.clearChildPid()
                errPipe.fileHandleForReading.readabilityHandler = nil
            }

            let readHandle = outPipe.fileHandleForReading
            var received: UInt64 = 0
            var lastReport = Date.distantPast
            var ioFailed = false

            while true {
                if cancelToken?.isCancelled == true { break }
                let chunk = (try? readHandle.read(upToCount: 64 * 1024)) ?? Data()
                if chunk.isEmpty { break }
                do {
                    try outHandle.write(contentsOf: chunk)
                    received += UInt64(chunk.count)
                } catch {
                    ioFailed = true
                    break
                }
                let now = Date()
                if now.timeIntervalSince(lastReport) >= 0.08 {
                    lastReport = now
                    let elapsed = max(0.05, now.timeIntervalSince(startedAt))
                    onProgress?(FileTransferProgress(
                        bytesTransferred: received,
                        totalBytes: max(expectedSize, received),
                        speedBytesPerSec: Double(received) / elapsed
                    ))
                }
            }
            try? outHandle.close()
            proc.waitUntilExit()
            errPipe.fileHandleForReading.readabilityHandler = nil

            if cancelToken?.isCancelled == true {
                try? FileManager.default.removeItem(atPath: partPath)
                throw FileTransferError.cancelled
            }
            if ioFailed || proc.terminationStatus != 0 {
                try? FileManager.default.removeItem(atPath: partPath)
                let err = errBox.text()
                throw FileTransferError.transferFailed(err.isEmpty ? "下载失败（exit \(proc.terminationStatus)）" : err)
            }
            if FileManager.default.fileExists(atPath: localDestPath) {
                try FileManager.default.removeItem(atPath: localDestPath)
            }
            try FileManager.default.moveItem(atPath: partPath, toPath: localDestPath)
            let elapsed = max(0.05, Date().timeIntervalSince(startedAt))
            onProgress?(FileTransferProgress(bytesTransferred: received, totalBytes: max(expectedSize, received), speedBytesPerSec: Double(received) / elapsed))
            return FileTransferOutcome(finalPath: localDestPath, bytesTransferred: received, skipped: false)
        }.value
    }

    // Backwards-compatible simple wrappers
    public static func uploadItem(host: SSHHost, localPath: String, remoteDir: String) async throws -> String {
        let out = try await uploadItemWithProgress(host: host, localPath: localPath, remoteDir: remoteDir)
        return out.finalPath
    }

    public static func downloadItem(host: SSHHost, remotePath: String, localDir: String) async throws -> String {
        let out = try await downloadItemWithProgress(host: host, remotePath: remotePath, localDir: localDir)
        return out.finalPath
    }
}
