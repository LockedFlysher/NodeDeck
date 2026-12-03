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
    case failed(String)
}

public struct FileTransferTaskItem: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let fileName: String
    public let isDirectory: Bool
    public let size: UInt64
    public let direction: FileTransferDirection
    public let localPath: String
    public let remotePath: String
    public var status: FileTransferStatus

    public init(
        id: UUID = UUID(),
        fileName: String,
        isDirectory: Bool = false,
        size: UInt64,
        direction: FileTransferDirection,
        localPath: String,
        remotePath: String,
        status: FileTransferStatus = .queued
    ) {
        self.id = id
        self.fileName = fileName
        self.isDirectory = isDirectory
        self.size = size
        self.direction = direction
        self.localPath = localPath
        self.remotePath = remotePath
        self.status = status
    }
}

public enum FileTransferError: LocalizedError {
    case sshFailed(String)
    case transferFailed(String)
    case invalidResponse(String)

    public var errorDescription: String? {
        switch self {
        case .sshFailed(let msg): return msg
        case .transferFailed(let msg): return msg
        case .invalidResponse(let msg): return msg
        }
    }
}

public enum FileTransferService {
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
        let items = try FileManager.default.contentsOfDirectory(
            at: url,
            includingPropertiesForKeys: Array(keys),
            options: []
        )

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
        try FileManager.default.createDirectory(atPath: target, withIntermediateDirectories: true)
        return target
    }

    public static func deleteLocalItem(at path: String) throws {
        try FileManager.default.removeItem(atPath: path)
    }

    // MARK: - SSH / SCP Helpers

    private static func sshBaseArgs(for host: SSHHost, forSCP: Bool) -> ([String], String) {
        var args: [String] = [
            "-o", "BatchMode=yes",
            "-o", "ConnectTimeout=10",
            "-o", "StrictHostKeyChecking=accept-new",
            "-o", "LogLevel=ERROR"
        ]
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
        let (baseArgs, dest) = sshBaseArgs(for: host, forSCP: false)
        var args = baseArgs
        args.append(dest)
        args.append(remoteCommand)
        return ProcessRunner.run(executable: "/usr/bin/ssh", arguments: args, timeout: timeout)
    }

    private struct RemoteListPayload: Decodable {
        let cwd: String
        let entries: [FileTransferEntry]
    }

    public static func listRemoteDirectory(host: SSHHost, path: String) async throws -> (cwd: String, entries: [FileTransferEntry]) {
        try await Task.detached(priority: .userInitiated) {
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
            let psData = ps.data(using: .utf16LittleEndian) ?? Data()
            let psEnc = psData.base64EncodedString()
            let psRes = runSSH(host: host, remoteCommand: "powershell -NoProfile -NonInteractive -EncodedCommand \(psEnc)", timeout: 18)
            guard !psRes.timedOut, psRes.status == 0 else {
                let err = psRes.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                throw FileTransferError.sshFailed(err.isEmpty ? "无法读取远端目录（请确认 SSH 连通）" : err)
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

    public static func createRemoteDirectory(host: SSHHost, parent: String, name: String) async throws -> String {
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanName.isEmpty, !cleanName.contains("/"), !cleanName.contains("\\") else {
            throw FileTransferError.invalidResponse("无效的文件夹名称")
        }
        let target = joinPath(parent, cleanName)
        try await Task.detached(priority: .userInitiated) {
            let pB64 = Data(target.utf8).base64EncodedString()
            if !isWindowsPath(target) {
                let cmd = "python3 -c \"import base64,os; os.makedirs(os.path.expanduser(base64.b64decode('\(pB64)').decode()), exist_ok=True)\""
                let res = runSSH(host: host, remoteCommand: cmd, timeout: 12)
                if !res.timedOut, res.status == 0 {
                    return
                }
            }
            let ps = "$p = [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('\(pB64)')); New-Item -ItemType Directory -Force -Path $p | Out-Null"
            let psEnc = (ps.data(using: .utf16LittleEndian) ?? Data()).base64EncodedString()
            let psRes = runSSH(host: host, remoteCommand: "powershell -NoProfile -NonInteractive -EncodedCommand \(psEnc)", timeout: 15)
            guard !psRes.timedOut, psRes.status == 0 else {
                throw FileTransferError.sshFailed(psRes.stderr.trimmingCharacters(in: .whitespacesAndNewlines))
            }
        }.value
        return target
    }

    public static func deleteRemoteItem(host: SSHHost, path: String) async throws {
        try await Task.detached(priority: .userInitiated) {
            let pB64 = Data(path.utf8).base64EncodedString()
            if !isWindowsPath(path) {
                let cmd = "python3 -c \"import base64,os,shutil; p=os.path.expanduser(base64.b64decode('\(pB64)').decode()); shutil.rmtree(p) if os.path.isdir(p) else os.remove(p)\""
                let res = runSSH(host: host, remoteCommand: cmd, timeout: 15)
                if !res.timedOut, res.status == 0 {
                    return
                }
            }
            let ps = "$p = [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('\(pB64)')); Remove-Item -LiteralPath $p -Recurse -Force"
            let psEnc = (ps.data(using: .utf16LittleEndian) ?? Data()).base64EncodedString()
            let psRes = runSSH(host: host, remoteCommand: "powershell -NoProfile -NonInteractive -EncodedCommand \(psEnc)", timeout: 15)
            guard !psRes.timedOut, psRes.status == 0 else {
                throw FileTransferError.sshFailed(psRes.stderr.trimmingCharacters(in: .whitespacesAndNewlines))
            }
        }.value
    }

    private static func normalizeSCPRemotePath(_ remotePath: String) -> String {
        if isWindowsPath(remotePath) {
            // OpenSSH sftp/scp on Windows expects forward slashes (e.g. C:/Users/name/file)
            return remotePath.replacingOccurrences(of: "\\", with: "/")
        }
        return remotePath
    }

    public static func uploadItem(host: SSHHost, localPath: String, remoteDir: String) async throws -> String {
        let name = baseName(of: localPath)
        let remoteDestPath = joinPath(remoteDir, name)
        try await Task.detached(priority: .userInitiated) {
            let (baseArgs, dest) = sshBaseArgs(for: host, forSCP: true)
            var args = baseArgs
            args.append("-r")
            args.append(localPath)
            let remoteDirForSCP = normalizeSCPRemotePath(remoteDir)
            args.append("\(dest):\(remoteDirForSCP)")
            let res = ProcessRunner.run(executable: "/usr/bin/scp", arguments: args, timeout: 600)
            guard !res.timedOut, res.status == 0 else {
                let err = res.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                throw FileTransferError.transferFailed(err.isEmpty ? "上传失败（exit \(res.status)）" : err)
            }
        }.value
        return remoteDestPath
    }

    public static func downloadItem(host: SSHHost, remotePath: String, localDir: String) async throws -> String {
        let name = baseName(of: remotePath)
        let localDestPath = joinPath(localDir, name)
        try await Task.detached(priority: .userInitiated) {
            try FileManager.default.createDirectory(atPath: localDir, withIntermediateDirectories: true)
            let (baseArgs, dest) = sshBaseArgs(for: host, forSCP: true)
            var args = baseArgs
            args.append("-r")
            let remoteForSCP = normalizeSCPRemotePath(remotePath)
            args.append("\(dest):\(remoteForSCP)")
            args.append(localDir)
            let res = ProcessRunner.run(executable: "/usr/bin/scp", arguments: args, timeout: 600)
            guard !res.timedOut, res.status == 0 else {
                let err = res.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                throw FileTransferError.transferFailed(err.isEmpty ? "下载失败（exit \(res.status)）" : err)
            }
        }.value
        return localDestPath
    }
}
