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

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack(spacing: 8) {
                        Image(systemName: "folder.fill")
                            .foregroundStyle(AppTheme.accent)
                        Text(currentPath)
                            .font(.caption.monospaced())
                            .lineLimit(1)
                            .truncationMode(.head)
                        Spacer()
                        if currentPath != "/" && !currentPath.isEmpty {
                            Button {
                                navigateUp()
                            } label: {
                                Label(L("Up", "上级"), systemImage: "arrow.up.to.line")
                                    .font(.caption)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                        }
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
            .navigationTitle(L("Files — \(host.alias)", "文件管理 — \(host.alias)"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L("Close", "关闭")) { dismiss() }
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button {
                        showingNewFolder = true
                    } label: {
                        Image(systemName: "folder.badge.plus")
                    }
                    Button {
                        showingImporter = true
                    } label: {
                        Image(systemName: "square.and.arrow.up")
                    }
                    Button {
                        loadDirectory(currentPath)
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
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
        }
    }

    private func navigateUp() {
        let parent = (currentPath as NSString).deletingLastPathComponent
        loadDirectory(parent.isEmpty ? "/" : parent)
    }

    private func loadDirectory(_ path: String) {
        let conn = store.resolvedSSHConnection(for: host)
        guard !conn.user.isEmpty else {
            errorMessage = L("Configure SSH username first.", "请先配置 SSH 用户名。")
            return
        }
        isLoading = true
        errorMessage = nil
        statusMessage = nil
        Task {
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
    }

    private func downloadEntry(_ entry: SFTPEntry) {
        let conn = store.resolvedSSHConnection(for: host)
        let dst = FileManager.default.temporaryDirectory.appendingPathComponent(entry.name)
        statusMessage = L("Downloading \(entry.name)…", "正在下载 \(entry.name)…")
        errorMessage = nil
        Task {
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
                statusMessage = L("Downloaded \(entry.name)", "已下载 \(entry.name)")
                shareFileURL = dst
            } catch {
                statusMessage = nil
                errorMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            }
        }
    }

    private func uploadFile(_ url: URL) {
        let conn = store.resolvedSSHConnection(for: host)
        let granted = url.startAccessingSecurityScopedResource()
        let filename = url.lastPathComponent
        let remoteTarget = currentPath.hasSuffix("/") ? "\(currentPath)\(filename)" : "\(currentPath)/\(filename)"
        statusMessage = L("Uploading \(filename)…", "正在上传 \(filename)…")
        errorMessage = nil

        Task {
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
                statusMessage = L("Uploaded \(filename)", "已上传 \(filename)")
                loadDirectory(currentPath)
            } catch {
                statusMessage = nil
                errorMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            }
        }
    }

    private func createFolder(_ name: String) {
        let conn = store.resolvedSSHConnection(for: host)
        let target = currentPath.hasSuffix("/") ? "\(currentPath)\(name)" : "\(currentPath)/\(name)"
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

private struct ShareableURL: Identifiable {
    let id = UUID()
    let url: URL
}

private struct ActivityShareSheet: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [url], applicationActivities: nil)
    }
    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
