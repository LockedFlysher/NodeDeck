import SwiftUI
import UniformTypeIdentifiers

struct SFTPBrowserView: View {
    @EnvironmentObject var store: AppStore
    @Environment(\.dismiss) private var dismiss

    let host: HostRecord

    @State private var currentPath: String = "~"
    @State private var entries: [SFTPEntry] = []
    @State private var isLoading = false
    @State private var errorMessage: String?
    @State private var statusMessage: String?
    @State private var showingImporter = false
    @State private var showingNewFolder = false
    @State private var newFolderName = ""
    @State private var shareFileURL: URL?
    @State private var conflictPolicy: FileConflictPolicy = .rename
    @State private var activeTransportIsPeer = false

    // Active streaming transfer state
    @State private var activeTransferTitle: String?
    @State private var activeTransferIsUpload: Bool = false
    @State private var activeTransferProgress = PeerTransferProgress(bytesTransferred: 0, totalBytes: 0, speedBytesPerSec: 0)
    @State private var activeTransferTask: Task<Void, Never>?

    private var peerEndpoint: (host: String, port: Int, token: String)? {
        store.resolvedPeerFileEndpoint(for: host)
    }

    private var canNavigateUp: Bool {
        let trimmed = currentPath.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed == "/" || trimmed == "~" { return false }
        // Windows drive root like "C:\" or "C:/"
        if trimmed.count <= 3 && trimmed.dropFirst().hasPrefix(":") { return false }
        return true
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                stickyPathHeaderBar
                Divider()

                List {
                    if store.isEphemeralAuth(for: host), let peer = peerEndpoint {
                        Section {
                            HStack(spacing: 10) {
                                Image(systemName: "key.fill")
                                    .foregroundStyle(AppTheme.accent)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(L("Remember access password?", "是否记住此主机访问密码？"))
                                        .font(.caption.weight(.semibold))
                                    Text(L("Skip password next time.", "记住后下次将无感直连。"))
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Button(L("Remember", "记住密码")) {
                                    store.rememberHostAuth(
                                        for: host,
                                        peerHost: peer.host,
                                        peerPort: peer.port,
                                        meshToken: peer.token,
                                        clientToken: store.clientToken(for: host)
                                    )
                                }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)
                            }
                        }
                    }

                    // Active Streaming Transfer Progress Card
                    if let transferTitle = activeTransferTitle {
                        Section {
                            VStack(alignment: .leading, spacing: 8) {
                                HStack(spacing: 8) {
                                    Image(systemName: activeTransferIsUpload ? "arrow.up.circle.fill" : "arrow.down.circle.fill")
                                        .foregroundStyle(AppTheme.accent)
                                    Text(transferTitle)
                                        .font(.subheadline.weight(.semibold))
                                        .lineLimit(1)
                                    Spacer()
                                    Button(role: .destructive) {
                                        cancelActiveTransfer()
                                    } label: {
                                        Text(L("Cancel", "取消"))
                                            .font(.caption.weight(.semibold))
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.mini)
                                }

                                if activeTransferProgress.totalBytes > 0 {
                                    ProgressView(value: activeTransferProgress.fraction)
                                        .tint(AppTheme.accent)
                                } else {
                                    ProgressView()
                                }

                                HStack {
                                    if activeTransferProgress.totalBytes > 0 {
                                        let pct = Int((activeTransferProgress.fraction * 100.0).rounded())
                                        Text("\(DisplayFormat.bytes(UInt64(max(0, activeTransferProgress.bytesTransferred)))) / \(DisplayFormat.bytes(UInt64(max(0, activeTransferProgress.totalBytes)))) (\(pct)%)")
                                    } else {
                                        Text(DisplayFormat.bytes(UInt64(max(0, activeTransferProgress.bytesTransferred))))
                                    }
                                    Spacer()
                                    if activeTransferProgress.speedBytesPerSec > 0 {
                                        Text("\(DisplayFormat.bytes(UInt64(activeTransferProgress.speedBytesPerSec)))/s")
                                            .foregroundStyle(AppTheme.accent)
                                    }
                                }
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                            }
                            .padding(.vertical, 4)
                        }
                    }

                    if let statusMessage {
                        Section {
                            Label(statusMessage, systemImage: "checkmark.circle.fill")
                                .font(.caption)
                                .foregroundStyle(AppTheme.online)
                        }
                    }

                    if let errorMessage {
                        Section {
                            Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                                .font(.caption)
                                .foregroundStyle(AppTheme.offline)
                        }
                    }

                    Section {
                        if isLoading {
                            HStack {
                                Spacer()
                                ProgressView()
                                Spacer()
                            }
                            .padding(.vertical, 20)
                        } else if entries.isEmpty {
                            Text(L("Empty directory", "空目录"))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        } else {
                            ForEach(entries) { entry in
                                Button {
                                    if entry.isDir {
                                        loadDirectory(entry.path)
                                    } else {
                                        downloadEntry(entry)
                                    }
                                } label: {
                                    HStack(spacing: 12) {
                                        Image(systemName: entry.isDir ? "folder.fill" : "doc.text")
                                            .foregroundStyle(entry.isDir ? AppTheme.accent : .secondary)
                                            .frame(width: 22)
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(entry.name)
                                                .font(.subheadline)
                                                .foregroundStyle(.primary)
                                                .lineLimit(1)
                                            if !entry.isDir {
                                                Text(DisplayFormat.bytes(entry.size))
                                                    .font(.caption2.monospaced())
                                                    .foregroundStyle(.secondary)
                                            }
                                        }
                                        Spacer()
                                        if entry.isDir {
                                            Image(systemName: "chevron.right")
                                                .font(.caption)
                                                .foregroundStyle(.tertiary)
                                        } else {
                                            Image(systemName: "arrow.down.circle")
                                                .foregroundStyle(AppTheme.accent)
                                        }
                                    }
                                }
                                .disabled(activeTransferTitle != nil)
                                .swipeActions(edge: .trailing) {
                                    Button(role: .destructive) {
                                        deleteEntry(entry)
                                    } label: {
                                        Label(L("Delete", "删除"), systemImage: "trash")
                                    }
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle(L("Files — \(host.alias)", "文件传输 — \(host.alias)"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L("Close", "关闭")) {
                        cancelActiveTransfer()
                        dismiss()
                    }
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button {
                        showingNewFolder = true
                    } label: {
                        Image(systemName: "folder.badge.plus")
                    }
                    .disabled(activeTransferTitle != nil)
                    Button {
                        showingImporter = true
                    } label: {
                        Image(systemName: "square.and.arrow.up")
                    }
                    .disabled(activeTransferTitle != nil)
                }
            }
            .fileImporter(isPresented: $showingImporter, allowedContentTypes: [.item]) { result in
                if case .success(let url) = result {
                    uploadFile(url)
                }
            }
            .alert(L("New Folder", "新建文件夹"), isPresented: $showingNewFolder) {
                TextField(L("Folder name", "文件夹名称"), text: $newFolderName)
                Button(L("Cancel", "取消"), role: .cancel) { newFolderName = "" }
                Button(L("Create", "创建")) {
                    let name = newFolderName.trimmingCharacters(in: .whitespacesAndNewlines)
                    newFolderName = ""
                    if !name.isEmpty { createFolder(name) }
                }
            }
            .sheet(item: Binding(
                get: { shareFileURL.map(ShareableURL.init) },
                set: { if $0 == nil { shareFileURL = nil } }
            )) { item in
                ActivityShareSheet(url: item.url)
            }
            .onAppear {
                loadDirectory(currentPath)
            }
            .onDisappear {
                cancelActiveTransfer()
                store.revokeEphemeralHostAuth(for: host)
            }
        }
    }

    /// Sticky / pinned path breadcrumb + "返回上一级" + quick action bar outside the scrolling List.
    private var stickyPathHeaderBar: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Button {
                    navigateUp()
                } label: {
                    Label(L("Up", "返回上一级"), systemImage: "arrow.turn.up.left")
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(!canNavigateUp || isLoading)

                HStack(spacing: 6) {
                    Image(systemName: "folder.fill")
                        .font(.caption)
                        .foregroundStyle(AppTheme.accent)
                    Text(currentPath)
                        .font(.caption.monospaced())
                        .lineLimit(1)
                        .truncationMode(.head)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 6)
                .background(AppTheme.groupedBackground, in: RoundedRectangle(cornerRadius: 8, style: .continuous))

                Button {
                    loadDirectory(currentPath)
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(isLoading)
                .accessibilityLabel(L("Refresh", "刷新目录"))
            }

            HStack(spacing: 8) {
                HStack(spacing: 5) {
                    Circle()
                        .fill(activeTransportIsPeer ? AppTheme.online : AppTheme.accent)
                        .frame(width: 6, height: 6)
                    Text(activeTransportIsPeer
                        ? L("Mesh Direct (Zero-SSH)", "Mesh 直传（免 SSH）")
                        : L("SSH / SFTP", "SSH / SFTP"))
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(activeTransportIsPeer ? AppTheme.online : .secondary)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background((activeTransportIsPeer ? AppTheme.online : Color.secondary).opacity(0.14), in: Capsule())

                Spacer()

                Menu {
                    Picker(L("Upload Conflict", "上传冲突策略"), selection: $conflictPolicy) {
                        Text(L("Auto Rename", "自动重命名")).tag(FileConflictPolicy.rename)
                        Text(L("Overwrite", "直接覆盖")).tag(FileConflictPolicy.overwrite)
                        Text(L("Skip Existing", "跳过同名")).tag(FileConflictPolicy.skip)
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "doc.on.doc")
                        Text(conflictLabel(conflictPolicy))
                    }
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.secondary)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(AppTheme.cardBackground)
    }

    private func conflictLabel(_ policy: FileConflictPolicy) -> String {
        switch policy {
        case .rename: return L("Rename", "重命名")
        case .overwrite: return L("Overwrite", "覆盖")
        case .skip: return L("Skip", "跳过")
        }
    }

    private func joinRemotePath(_ dir: String, _ name: String) -> String {
        if dir.contains("\\") {
            return dir.hasSuffix("\\") ? "\(dir)\(name)" : "\(dir)\\\(name)"
        }
        return dir.hasSuffix("/") ? "\(dir)\(name)" : "\(dir)/\(name)"
    }

    private func parentRemotePath(_ path: String) -> String {
        if path.contains("\\") {
            let stripped = path.hasSuffix("\\") && path.count > 3 ? String(path.dropLast()) : path
            if let idx = stripped.lastIndex(of: "\\") {
                let prefix = String(stripped[..<idx])
                if prefix.count == 2 && prefix.hasSuffix(":") {
                    return prefix + "\\"
                }
                return prefix.isEmpty ? "\\" : prefix
            }
            return stripped
        }
        let parent = (path as NSString).deletingLastPathComponent
        if parent.count == 2 && parent.hasSuffix(":") {
            return parent + "/"
        }
        return parent.isEmpty ? "/" : parent
    }

    private func navigateUp() {
        loadDirectory(parentRemotePath(currentPath))
    }

    private func cancelActiveTransfer() {
        activeTransferTask?.cancel()
        activeTransferTask = nil
        if activeTransferTitle != nil {
            activeTransferTitle = nil
            statusMessage = L("Transfer cancelled", "传输已取消")
        }
    }

    private func loadDirectory(_ path: String) {
        isLoading = true
        errorMessage = nil
        statusMessage = nil

        if let peer = peerEndpoint {
            activeTransportIsPeer = true
            let clientTok = store.clientToken(for: host)
            Task {
                do {
                    let res = try await PeerFileClient.shared.list(
                        host: peer.host,
                        port: peer.port,
                        token: peer.token,
                        clientToken: clientTok,
                        path: path
                    )
                    currentPath = res.resolvedPath
                    entries = res.entries
                    isLoading = false
                } catch PeerFileError.hostAuthRequired {
                    isLoading = false
                    store.clearHostTokens(for: host)
                    errorMessage = L("Host access password required.", "需要输入此主机的访问密码后才能访问文件。")
                    store.pendingHostAccessRequest = HostAccessPromptRequest(
                        host: host,
                        peerHost: peer.host,
                        peerPort: peer.port,
                        meshToken: peer.token,
                        action: .fileBrowser(host: host) {
                            loadDirectory(path)
                        }
                    )
                } catch PeerFileError.macOSPermissionDenied(let msg) {
                    errorMessage = msg
                    isLoading = false
                } catch PeerFileError.protectedPath(let msg) {
                    errorMessage = msg
                    isLoading = false
                } catch {
                    // Fallback to SSH if configured
                    let conn = store.resolvedSSHConnection(for: host)
                    if !conn.user.isEmpty {
                        await loadDirectoryViaSSH(path, conn: conn)
                    } else {
                        errorMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                        isLoading = false
                    }
                }
            }
            return
        }

        activeTransportIsPeer = false
        let conn = store.resolvedSSHConnection(for: host)
        guard !conn.user.isEmpty else {
            isLoading = false
            errorMessage = L("Peer File Agent unreachable and SSH username not configured.", "Mesh 直传端口 (48025) 暂不可达，且未配置 SSH 用户名。")
            return
        }
        Task {
            await loadDirectoryViaSSH(path, conn: conn)
        }
    }

    private func loadDirectoryViaSSH(
        _ path: String,
        conn: (host: String, port: Int, user: String, password: String, keyName: String?, keyPassphrase: String)
    ) async {
        activeTransportIsPeer = false
        do {
            let res = try await SSHClient.shared.sftpList(
                host: conn.host,
                port: conn.port,
                username: conn.user,
                password: conn.password,
                privateKeyName: conn.keyName,
                keyPassphrase: conn.keyPassphrase,
                remotePath: path
            )
            currentPath = res.resolvedPath
            entries = res.entries
        } catch {
            errorMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
        isLoading = false
    }

    private func downloadEntry(_ entry: SFTPEntry) {
        let dst = FileManager.default.temporaryDirectory.appendingPathComponent(entry.name)
        errorMessage = nil
        statusMessage = nil

        if activeTransportIsPeer, let peer = peerEndpoint {
            activeTransferTitle = L("Downloading \(entry.name)", "正在下载 \(entry.name)")
            activeTransferIsUpload = false
            activeTransferProgress = PeerTransferProgress(bytesTransferred: 0, totalBytes: Int64(entry.size), speedBytesPerSec: 0)

            activeTransferTask = Task {
                do {
                    try await PeerFileClient.shared.download(
                        host: peer.host,
                        port: peer.port,
                        token: peer.token,
                        clientToken: store.clientToken(for: host),
                        remotePath: entry.path,
                        destinationURL: dst,
                        expectedSize: entry.size
                    ) { progress in
                        Task { @MainActor in
                            self.activeTransferProgress = progress
                        }
                    }
                    activeTransferTitle = nil
                    activeTransferTask = nil
                    statusMessage = L("Downloaded \(entry.name)", "已下载 \(entry.name)")
                    shareFileURL = dst
                } catch PeerFileError.cancelled {
                    activeTransferTitle = nil
                    activeTransferTask = nil
                } catch is CancellationError {
                    activeTransferTitle = nil
                    activeTransferTask = nil
                } catch {
                    activeTransferTitle = nil
                    activeTransferTask = nil
                    errorMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                }
            }
            return
        }

        let conn = store.resolvedSSHConnection(for: host)
        activeTransferTitle = L("Downloading \(entry.name)", "正在下载 \(entry.name)")
        activeTransferIsUpload = false
        activeTransferProgress = PeerTransferProgress(bytesTransferred: 0, totalBytes: Int64(entry.size), speedBytesPerSec: 0)
        activeTransferTask = Task {
            do {
                try await SSHClient.shared.sftpDownload(
                    host: conn.host,
                    port: conn.port,
                    username: conn.user,
                    password: conn.password,
                    privateKeyName: conn.keyName,
                    keyPassphrase: conn.keyPassphrase,
                    remotePath: entry.path,
                    localURL: dst
                )
                activeTransferTitle = nil
                activeTransferTask = nil
                statusMessage = L("Downloaded \(entry.name)", "已下载 \(entry.name)")
                shareFileURL = dst
            } catch {
                activeTransferTitle = nil
                activeTransferTask = nil
                errorMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            }
        }
    }

    private func uploadFile(_ url: URL) {
        let granted = url.startAccessingSecurityScopedResource()
        let filename = url.lastPathComponent
        let fileSize = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
        errorMessage = nil
        statusMessage = nil

        if activeTransportIsPeer, let peer = peerEndpoint {
            // Stage into an isolated temp directory preserving exact original filename for URLSession.uploadTask(fromFile:)
            let stagedDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("nd-upload-\(UUID().uuidString)", isDirectory: true)
            let stagedURL = stagedDir.appendingPathComponent(filename)
            do {
                try FileManager.default.createDirectory(at: stagedDir, withIntermediateDirectories: true)
                try FileManager.default.copyItem(at: url, to: stagedURL)
            } catch {
                if granted { url.stopAccessingSecurityScopedResource() }
                errorMessage = error.localizedDescription
                return
            }
            if granted { url.stopAccessingSecurityScopedResource() }

            activeTransferTitle = L("Uploading \(filename)", "正在上传 \(filename)")
            activeTransferIsUpload = true
            activeTransferProgress = PeerTransferProgress(bytesTransferred: 0, totalBytes: fileSize, speedBytesPerSec: 0)
            let targetDir = currentPath
            let policy = conflictPolicy

            activeTransferTask = Task {
                defer { try? FileManager.default.removeItem(at: stagedDir) }
                do {
                    let result = try await PeerFileClient.shared.upload(
                        host: peer.host,
                        port: peer.port,
                        token: peer.token,
                        clientToken: store.clientToken(for: host),
                        remoteDir: targetDir,
                        localURL: stagedURL,
                        conflict: policy
                    ) { progress in
                        Task { @MainActor in
                            self.activeTransferProgress = progress
                        }
                    }
                    activeTransferTitle = nil
                    activeTransferTask = nil
                    if result.skipped {
                        statusMessage = L("Skipped existing \(filename)", "已跳过同名文件 \(filename)")
                    } else {
                        statusMessage = L("Uploaded \(filename)", "已上传 \(filename)")
                    }
                    loadDirectory(targetDir)
                } catch PeerFileError.cancelled {
                    activeTransferTitle = nil
                    activeTransferTask = nil
                } catch is CancellationError {
                    activeTransferTitle = nil
                    activeTransferTask = nil
                } catch {
                    activeTransferTitle = nil
                    activeTransferTask = nil
                    errorMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                }
            }
            return
        }

        let conn = store.resolvedSSHConnection(for: host)
        let remoteTarget = joinRemotePath(currentPath, filename)
        activeTransferTitle = L("Uploading \(filename)", "正在上传 \(filename)")
        activeTransferIsUpload = true
        activeTransferProgress = PeerTransferProgress(bytesTransferred: 0, totalBytes: fileSize, speedBytesPerSec: 0)

        activeTransferTask = Task {
            defer { if granted { url.stopAccessingSecurityScopedResource() } }
            do {
                try await SSHClient.shared.sftpUpload(
                    host: conn.host,
                    port: conn.port,
                    username: conn.user,
                    password: conn.password,
                    privateKeyName: conn.keyName,
                    keyPassphrase: conn.keyPassphrase,
                    localURL: url,
                    remotePath: remoteTarget
                )
                activeTransferTitle = nil
                activeTransferTask = nil
                statusMessage = L("Uploaded \(filename)", "已上传 \(filename)")
                loadDirectory(currentPath)
            } catch {
                activeTransferTitle = nil
                activeTransferTask = nil
                errorMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            }
        }
    }

    private func createFolder(_ name: String) {
        let target = joinRemotePath(currentPath, name)
        if activeTransportIsPeer, let peer = peerEndpoint {
            Task {
                do {
                    try await PeerFileClient.shared.mkdir(host: peer.host, port: peer.port, token: peer.token, clientToken: store.clientToken(for: host), path: target)
                    loadDirectory(currentPath)
                } catch {
                    errorMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                }
            }
            return
        }

        let conn = store.resolvedSSHConnection(for: host)
        Task {
            do {
                try await SSHClient.shared.sftpMkdir(
                    host: conn.host,
                    port: conn.port,
                    username: conn.user,
                    password: conn.password,
                    privateKeyName: conn.keyName,
                    keyPassphrase: conn.keyPassphrase,
                    remotePath: target
                )
                loadDirectory(currentPath)
            } catch {
                errorMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            }
        }
    }

    private func deleteEntry(_ entry: SFTPEntry) {
        if activeTransportIsPeer, let peer = peerEndpoint {
            Task {
                do {
                    try await PeerFileClient.shared.delete(host: peer.host, port: peer.port, token: peer.token, clientToken: store.clientToken(for: host), path: entry.path)
                    loadDirectory(currentPath)
                } catch {
                    errorMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                }
            }
            return
        }

        let conn = store.resolvedSSHConnection(for: host)
        Task {
            do {
                try await SSHClient.shared.sftpDelete(
                    host: conn.host,
                    port: conn.port,
                    username: conn.user,
                    password: conn.password,
                    privateKeyName: conn.keyName,
                    keyPassphrase: conn.keyPassphrase,
                    remotePath: entry.path,
                    isDir: entry.isDir
                )
                loadDirectory(currentPath)
            } catch {
                errorMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            }
        }
    }
}

private struct ShareableURL: Identifiable, Equatable {
    var id: String { url.absoluteString }
    let url: URL
}

private struct ActivityShareSheet: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [url], applicationActivities: nil)
    }
    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
