import AppKit
import NodeDeckCore
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class FileTransferWindowController {
    static let shared = FileTransferWindowController()

    private var windows: [String: NSWindow] = [:]
    private var viewModels: [String: FileTransferViewModel] = [:]
    private var closeObservers: [String: NSObjectProtocol] = [:]

    func openWindow(
        for host: SSHHost,
        localDeviceName: String,
        localIP: String,
        remoteIP: String,
        peerAuthToken: String = "",
        peerClientToken: String = "",
        isEphemeralAuth: Bool = false
    ) {
        if let existing = windows[host.alias], existing.isVisible {
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let alias = host.alias
        if let oldObs = closeObservers.removeValue(forKey: alias) {
            NotificationCenter.default.removeObserver(oldObs)
        }

        let vm = FileTransferViewModel(
            host: host,
            localDeviceName: localDeviceName,
            localIP: localIP,
            remoteIP: remoteIP,
            peerAuthToken: peerAuthToken,
            peerClientToken: peerClientToken,
            isEphemeralAuth: isEphemeralAuth
        )
        let rootView = FileTransferWindowView(vm: vm)
        let hosting = NSHostingController(rootView: rootView)

        let window = NSWindow(contentViewController: hosting)
        let l10n = AppLocalization.shared
        window.title = l10n.t("文件传输 — \(host.alias)", "File Transfer — \(host.alias)")
        window.setContentSize(NSSize(width: 1080, height: 700))
        window.minSize = NSSize(width: 900, height: 580)
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.isReleasedWhenClosed = false
        window.center()

        let observer = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification,
            object: window,
            queue: .main
        ) { [weak self, weak vm] _ in
            Task { @MainActor in
                if let obs = self?.closeObservers.removeValue(forKey: alias) {
                    NotificationCenter.default.removeObserver(obs)
                }
                self?.viewModels.removeValue(forKey: alias)
                self?.windows.removeValue(forKey: alias)
                vm?.cleanupOnClose()
            }
        }

        closeObservers[alias] = observer
        viewModels[alias] = vm
        windows[alias] = window
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func closeAll(synchronousRevoke: Bool = false) {
        let aliases = Array(windows.keys)
        for alias in aliases {
            if let obs = closeObservers.removeValue(forKey: alias) {
                NotificationCenter.default.removeObserver(obs)
            }
            let vm = viewModels.removeValue(forKey: alias)
            let win = windows.removeValue(forKey: alias)
            vm?.cleanupOnClose(synchronousRevoke: synchronousRevoke)
            win?.close()
        }
    }
}

@MainActor
final class FileTransferViewModel: ObservableObject {
    let host: SSHHost
    let localDeviceName: String
    let localIP: String
    let remoteIP: String
    let peerAuthToken: String
    private(set) var peerClientToken: String
    private var isEphemeralAuth: Bool
    private var hasRememberedThisSession: Bool = false

    @Published var activeTransport: FileTransferTransport = .ssh
    @Published var conflictPolicy: FileConflictPolicy = .overwrite
    @Published var showRememberPasswordPrompt: Bool = false

    @Published var localPath: String = FileTransferService.localHomeDirectory()
    @Published var localPathInput: String = FileTransferService.localHomeDirectory()
    @Published var localEntries: [FileTransferEntry] = []
    @Published var localSelection: Set<String> = []
    @Published var localHistory: [String] = []
    @Published var localLoading: Bool = false
    @Published var localError: String? = nil
    @Published var localErrorIsPermission: Bool = false

    @Published var remotePath: String = "~"
    @Published var remotePathInput: String = "~"
    @Published var remoteEntries: [FileTransferEntry] = []
    @Published var remoteSelection: Set<String> = []
    @Published var remoteHistory: [String] = []
    @Published var remoteLoading: Bool = false
    @Published var remoteError: String? = nil
    @Published var remoteErrorIsPermission: Bool = false

    @Published var transferPermissionAlert: (isRemote: Bool, message: String)? = nil

    @Published var tasks: [FileTransferTaskItem] = []

    @Published var newFolderTargetIsRemote: Bool? = nil
    @Published var newFolderName: String = ""

    private var isProcessingQueue = false
    private var activeCancelTokens: [UUID: FileTransferCancellationToken] = [:]

    init(
        host: SSHHost,
        localDeviceName: String,
        localIP: String,
        remoteIP: String,
        peerAuthToken: String = "",
        peerClientToken: String = "",
        isEphemeralAuth: Bool = false
    ) {
        self.host = host
        self.localDeviceName = localDeviceName
        self.localIP = localIP
        self.remoteIP = remoteIP
        self.peerAuthToken = peerAuthToken
        self.peerClientToken = peerClientToken
        self.isEphemeralAuth = isEphemeralAuth
        self.hasRememberedThisSession = !isEphemeralAuth
        self.showRememberPasswordPrompt = isEphemeralAuth && !peerClientToken.isEmpty
    }

    func rememberHostPassword() {
        let addr = remoteIP
        let alias = host.alias
        let meshTok = peerAuthToken
        let clientTok = peerClientToken
        showRememberPasswordPrompt = false
        guard !addr.isEmpty, !clientTok.isEmpty else { return }
        hasRememberedThisSession = true
        isEphemeralAuth = false
        RememberedHostAuthStore.shared.save(token: clientTok, forKeys: [alias, addr])
        Task.detached(priority: .userInitiated) {
            _ = await PeerFileTransferClient.rememberSession(host: addr, authToken: meshTok, clientToken: clientTok)
        }
    }

    func dismissRememberPasswordPrompt() {
        showRememberPasswordPrompt = false
    }

    func openMacFullDiskAccessSettings() {
        NSWorkspace.shared.open(MacOSProtectedFolderAccess.fullDiskAccessSettingsURL)
    }

    func revealNodeDeckInFinder() {
        NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
    }

    func dismissTransferPermissionAlert() {
        transferPermissionAlert = nil
    }

    func cleanupOnClose(synchronousRevoke: Bool = false) {
        // Cancel all active/queued transfer tokens BEFORE revoking ephemeral auth so no in-flight
        // child scp/ssh process or TCP socket continues running after the window closes.
        let tokens = Array(activeCancelTokens.values)
        activeCancelTokens.removeAll()
        for token in tokens {
            token.cancel()
        }
        for idx in tasks.indices {
            if tasks[idx].status == .queued || tasks[idx].status == .transferring {
                tasks[idx].status = .cancelled
                tasks[idx].speedBytesPerSec = 0
            }
        }

        guard isEphemeralAuth && !hasRememberedThisSession && !peerClientToken.isEmpty && !remoteIP.isEmpty else { return }
        let addr = remoteIP
        let meshTok = peerAuthToken
        let clientTok = peerClientToken
        peerClientToken = ""
        isEphemeralAuth = false
        if synchronousRevoke {
            PeerFileTransferClient.revokeSelfSync(host: addr, authToken: meshTok, clientToken: clientTok, timeout: 1.5)
        } else {
            Task.detached(priority: .utility) {
                _ = await PeerFileTransferClient.revokeSelf(host: addr, authToken: meshTok, clientToken: clientTok)
            }
        }
    }

    func initialLoad() {
        loadLocal(path: localPath, pushHistory: false)
        let rIP = remoteIP
        let tok = peerAuthToken
        let cTok = peerClientToken
        Task {
            self.activeTransport = await FileTransferService.detectBestTransport(
                peerAddress: rIP,
                peerAuthToken: tok,
                peerClientToken: cTok
            )
            self.loadRemote(path: self.remotePath, pushHistory: false)
        }
    }

    // MARK: - Local Navigation

    func loadLocal(path: String, pushHistory: Bool = true) {
        let prev = localPath
        localLoading = true
        localError = nil
        localErrorIsPermission = false
        do {
            let (cwd, entries) = try FileTransferService.listLocalDirectory(at: path)
            if pushHistory && cwd != prev && !prev.isEmpty {
                localHistory.append(prev)
            }
            localPath = cwd
            localPathInput = cwd
            localEntries = entries
            localSelection = localSelection.intersection(Set(entries.map(\.path)))
        } catch {
            let isPerm = MacOSProtectedFolderAccess.isPermissionError(error)
            localErrorIsPermission = isPerm
            localError = isPerm
                ? ((error as? FileTransferError)?.errorDescription ?? MacOSProtectedFolderAccess.friendlyPermissionMessage(for: path, isRemote: false))
                : error.localizedDescription
        }
        localLoading = false
    }

    func localGoBack() {
        guard let prev = localHistory.popLast() else { return }
        loadLocal(path: prev, pushHistory: false)
    }

    func localGoUp() {
        let parent = FileTransferService.parentPath(of: localPath)
        if parent != localPath {
            loadLocal(path: parent, pushHistory: true)
        }
    }

    func localGoHome() {
        loadLocal(path: FileTransferService.localHomeDirectory(), pushHistory: true)
    }

    func toggleLocalSelection(_ entry: FileTransferEntry, additive: Bool) {
        if additive {
            if localSelection.contains(entry.path) {
                localSelection.remove(entry.path)
            } else {
                localSelection.insert(entry.path)
            }
        } else {
            localSelection = [entry.path]
        }
    }

    func deleteLocal(_ entry: FileTransferEntry) {
        do {
            try FileTransferService.deleteLocalItem(at: entry.path)
            localSelection.remove(entry.path)
            loadLocal(path: localPath, pushHistory: false)
        } catch {
            let isPerm = MacOSProtectedFolderAccess.isPermissionError(error)
            localErrorIsPermission = isPerm
            localError = isPerm
                ? ((error as? FileTransferError)?.errorDescription ?? MacOSProtectedFolderAccess.friendlyPermissionMessage(for: entry.path, isRemote: false))
                : error.localizedDescription
        }
    }

    // MARK: - Remote Navigation

    func loadRemote(path: String, pushHistory: Bool = true) {
        let prev = remotePath
        remoteLoading = true
        remoteError = nil
        remoteErrorIsPermission = false
        let targetHost = host
        let peerIP = remoteIP
        let authTok = peerAuthToken
        let clientTok = peerClientToken
        Task {
            do {
                let (cwd, entries) = try await FileTransferService.listRemoteDirectory(
                    host: targetHost,
                    path: path,
                    peerAddress: peerIP,
                    peerAuthToken: authTok,
                    peerClientToken: clientTok
                )
                if pushHistory && cwd != prev && !prev.isEmpty {
                    self.remoteHistory.append(prev)
                }
                self.remotePath = cwd
                self.remotePathInput = cwd
                self.remoteEntries = entries
                self.remoteSelection = self.remoteSelection.intersection(Set(entries.map(\.path)))
            } catch {
                let isPerm = (error as? FileTransferError)?.isPermissionDenied == true
                    || MacOSProtectedFolderAccess.isPermissionError(error)
                self.remoteErrorIsPermission = isPerm
                self.remoteError = error.localizedDescription
            }
            self.remoteLoading = false
        }
    }

    func remoteGoBack() {
        guard let prev = remoteHistory.popLast() else { return }
        loadRemote(path: prev, pushHistory: false)
    }

    func remoteGoUp() {
        let parent = FileTransferService.parentPath(of: remotePath)
        if parent != remotePath {
            loadRemote(path: parent, pushHistory: true)
        }
    }

    func remoteGoHome() {
        loadRemote(path: "~", pushHistory: true)
    }

    func toggleRemoteSelection(_ entry: FileTransferEntry, additive: Bool) {
        if additive {
            if remoteSelection.contains(entry.path) {
                remoteSelection.remove(entry.path)
            } else {
                remoteSelection.insert(entry.path)
            }
        } else {
            remoteSelection = [entry.path]
        }
    }

    func deleteRemote(_ entry: FileTransferEntry) {
        let targetHost = host
        let peerIP = remoteIP
        let authTok = peerAuthToken
        let clientTok = peerClientToken
        Task {
            do {
                try await FileTransferService.deleteRemoteItem(
                    host: targetHost,
                    path: entry.path,
                    peerAddress: peerIP,
                    peerAuthToken: authTok,
                    peerClientToken: clientTok
                )
                self.remoteSelection.remove(entry.path)
                self.loadRemote(path: self.remotePath, pushHistory: false)
            } catch {
                self.remoteError = error.localizedDescription
            }
        }
    }

    // MARK: - New Folder

    func promptNewFolder(isRemote: Bool) {
        newFolderName = ""
        newFolderTargetIsRemote = isRemote
    }

    func confirmNewFolder() {
        guard let isRemote = newFolderTargetIsRemote else { return }
        let name = newFolderName.trimmingCharacters(in: .whitespacesAndNewlines)
        newFolderTargetIsRemote = nil
        guard !name.isEmpty else { return }
        if isRemote {
            let targetHost = host
            let parent = remotePath
            let peerIP = remoteIP
            let authTok = peerAuthToken
            let clientTok = peerClientToken
            Task {
                do {
                    _ = try await FileTransferService.createRemoteDirectory(
                        host: targetHost,
                        parent: parent,
                        name: name,
                        peerAddress: peerIP,
                        peerAuthToken: authTok,
                        peerClientToken: clientTok
                    )
                    self.loadRemote(path: parent, pushHistory: false)
                } catch {
                    self.remoteError = error.localizedDescription
                }
            }
        } else {
            do {
                _ = try FileTransferService.createLocalDirectory(parent: localPath, name: name)
                loadLocal(path: localPath, pushHistory: false)
            } catch {
                localError = error.localizedDescription
            }
        }
    }

    // MARK: - Transfers

    func transferSelectedLocalToRemote() {
        let items = localEntries.filter { localSelection.contains($0.path) }
        guard !items.isEmpty else { return }
        enqueueUploads(items)
    }

    func enqueueUploads(_ entries: [FileTransferEntry]) {
        for entry in entries {
            let remoteDest = FileTransferService.joinPath(remotePath, entry.name)
            let task = FileTransferTaskItem(
                fileName: entry.name,
                isDirectory: entry.isDirectory,
                size: entry.size,
                direction: .upload,
                localPath: entry.path,
                remotePath: remoteDest,
                conflictPolicy: conflictPolicy,
                transport: activeTransport,
                status: .queued
            )
            tasks.insert(task, at: 0)
        }
        processQueueIfNeeded()
    }

    func enqueueDroppedLocalURLs(_ urls: [URL]) {
        var entries: [FileTransferEntry] = []
        for url in urls {
            let vals = try? url.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey])
            entries.append(
                FileTransferEntry(
                    name: url.lastPathComponent,
                    path: url.path,
                    isDirectory: vals?.isDirectory ?? false,
                    size: UInt64(max(0, vals?.fileSize ?? 0)),
                    modified: vals?.contentModificationDate?.timeIntervalSince1970 ?? 0
                )
            )
        }
        enqueueUploads(entries)
    }

    func transferSelectedRemoteToLocal() {
        let items = remoteEntries.filter { remoteSelection.contains($0.path) }
        guard !items.isEmpty else { return }
        enqueueDownloads(items)
    }

    func enqueueDownloads(_ entries: [FileTransferEntry]) {
        for entry in entries {
            let localDest = FileTransferService.joinPath(localPath, entry.name)
            let task = FileTransferTaskItem(
                fileName: entry.name,
                isDirectory: entry.isDirectory,
                size: entry.size,
                direction: .download,
                localPath: localDest,
                remotePath: entry.path,
                conflictPolicy: conflictPolicy,
                transport: activeTransport,
                status: .queued
            )
            tasks.insert(task, at: 0)
        }
        processQueueIfNeeded()
    }

    func cancelTask(_ taskID: UUID) {
        if let token = activeCancelTokens[taskID] {
            token.cancel()
        }
        if let idx = tasks.firstIndex(where: { $0.id == taskID }) {
            if tasks[idx].status == .queued || tasks[idx].status == .transferring {
                tasks[idx].status = .cancelled
                tasks[idx].speedBytesPerSec = 0
            }
        }
    }

    func clearCompletedTasks() {
        tasks.removeAll { item in
            switch item.status {
            case .completed, .failed, .skipped, .cancelled:
                return true
            case .queued, .transferring:
                return false
            }
        }
    }

    private func processQueueIfNeeded() {
        guard !isProcessingQueue else { return }
        isProcessingQueue = true
        let targetHost = host
        let peerIP = remoteIP
        let authTok = peerAuthToken
        let clientTok = peerClientToken

        Task { [weak self] in
            guard let self else { return }
            while let idx = self.tasks.lastIndex(where: { $0.status == .queued }) {
                let taskID = self.tasks[idx].id
                let item = self.tasks[idx]
                self.tasks[idx].status = .transferring
                let cancelToken = FileTransferCancellationToken()
                self.activeCancelTokens[taskID] = cancelToken

                let progressHandler: @Sendable (FileTransferProgress) -> Void = { [weak self] prog in
                    Task { @MainActor in
                        guard let self, let curIdx = self.tasks.firstIndex(where: { $0.id == taskID }) else { return }
                        if self.tasks[curIdx].status == .transferring {
                            self.tasks[curIdx].bytesTransferred = prog.bytesTransferred
                            if prog.totalBytes > 0 {
                                self.tasks[curIdx].size = max(self.tasks[curIdx].size, prog.totalBytes)
                            }
                            self.tasks[curIdx].speedBytesPerSec = prog.speedBytesPerSec
                        }
                    }
                }

                do {
                    switch item.direction {
                    case .upload:
                        let remoteDir = FileTransferService.parentPath(of: item.remotePath)
                        let outcome = try await FileTransferService.uploadItemWithProgress(
                            host: targetHost,
                            localPath: item.localPath,
                            remoteDir: remoteDir,
                            conflict: item.conflictPolicy,
                            peerAddress: peerIP,
                            peerAuthToken: authTok,
                            peerClientToken: clientTok,
                            cancelToken: cancelToken,
                            onProgress: progressHandler
                        )
                        if let curIdx = self.tasks.firstIndex(where: { $0.id == taskID }) {
                            self.tasks[curIdx].remotePath = outcome.finalPath
                            self.tasks[curIdx].speedBytesPerSec = 0
                            if outcome.skipped {
                                self.tasks[curIdx].status = .skipped
                            } else {
                                self.tasks[curIdx].bytesTransferred = max(self.tasks[curIdx].bytesTransferred, outcome.bytesTransferred)
                                self.tasks[curIdx].status = .completed
                            }
                        }
                        if !outcome.skipped {
                            self.loadRemote(path: self.remotePath, pushHistory: false)
                        }
                    case .download:
                        let localDir = FileTransferService.parentPath(of: item.localPath)
                        let outcome = try await FileTransferService.downloadItemWithProgress(
                            host: targetHost,
                            remotePath: item.remotePath,
                            localDir: localDir,
                            isDirectoryHint: item.isDirectory,
                            sizeHint: item.size,
                            conflict: item.conflictPolicy,
                            peerAddress: peerIP,
                            peerAuthToken: authTok,
                            peerClientToken: clientTok,
                            cancelToken: cancelToken,
                            onProgress: progressHandler
                        )
                        if let curIdx = self.tasks.firstIndex(where: { $0.id == taskID }) {
                            self.tasks[curIdx].localPath = outcome.finalPath
                            self.tasks[curIdx].speedBytesPerSec = 0
                            if outcome.skipped {
                                self.tasks[curIdx].status = .skipped
                            } else {
                                self.tasks[curIdx].bytesTransferred = max(self.tasks[curIdx].bytesTransferred, outcome.bytesTransferred)
                                self.tasks[curIdx].status = .completed
                            }
                        }
                        if !outcome.skipped {
                            self.loadLocal(path: self.localPath, pushHistory: false)
                        }
                    }
                } catch FileTransferError.cancelled {
                    if let curIdx = self.tasks.firstIndex(where: { $0.id == taskID }) {
                        self.tasks[curIdx].status = .cancelled
                        self.tasks[curIdx].speedBytesPerSec = 0
                    }
                } catch {
                    if let curIdx = self.tasks.firstIndex(where: { $0.id == taskID }) {
                        if cancelToken.isCancelled {
                            self.tasks[curIdx].status = .cancelled
                        } else {
                            let msg = error.localizedDescription
                            self.tasks[curIdx].status = .failed(msg)
                            if let ftErr = error as? FileTransferError, ftErr.isPermissionDenied {
                                self.transferPermissionAlert = (isRemote: ftErr.isRemotePermissionDenied, message: msg)
                            } else if MacOSProtectedFolderAccess.isPermissionError(error) {
                                let isRemote = (item.direction == .download && !msg.contains("本地"))
                                self.transferPermissionAlert = (isRemote: isRemote, message: msg)
                            }
                        }
                        self.tasks[curIdx].speedBytesPerSec = 0
                    }
                }
                self.activeCancelTokens.removeValue(forKey: taskID)
            }
            self.isProcessingQueue = false
        }
    }
}

struct FileTransferWindowView: View {
    @ObservedObject var vm: FileTransferViewModel
    @ObservedObject private var l10n = AppLocalization.shared
    @State private var isDropTargeted = false

    private static let dateFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "yyyy/MM/dd HH:mm:ss"
        return df
    }()

    var body: some View {
        VStack(spacing: 0) {
            topDeviceHeaderBar
            if vm.showRememberPasswordPrompt {
                HStack(spacing: 10) {
                    Image(systemName: "key.fill")
                        .foregroundStyle(AppTheme.accent)
                    Text(l10n.t("已连通 \(vm.host.alias)，是否记住访问密码？记住后下次无感直连。", "Connected to \(vm.host.alias). Remember access password for seamless future access?"))
                        .font(.caption)
                    Spacer()
                    Button(l10n.t("仅本次", "One-Time")) {
                        vm.dismissRememberPasswordPrompt()
                    }
                    .controlSize(.small)
                    Button(l10n.t("记住密码", "Remember")) {
                        vm.rememberHostPassword()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(AppTheme.accent.opacity(0.12))
            }
            Divider()
            dualToolbarRow
            Divider()
            dualPaneBrowser
            if let permAlert = vm.transferPermissionAlert {
                Divider()
                HStack(spacing: 10) {
                    Image(systemName: "lock.shield.fill")
                        .font(.system(size: 15))
                        .foregroundStyle(AppTheme.warning)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(permAlert.isRemote
                             ? l10n.t("目标 Mac 受保护文件夹权限不足", "Remote Mac Protected Folder Blocked")
                             : l10n.t("本机 macOS 隐私保护阻止了文件访问", "macOS Privacy Blocked Folder Access"))
                            .font(.system(size: 11.5, weight: .semibold))
                        Text(permAlert.message)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                    Spacer()
                    if !permAlert.isRemote {
                        Button(l10n.t("定位 NodeDeck", "Reveal App")) {
                            vm.revealNodeDeckInFinder()
                        }
                        .controlSize(.small)
                        Button(l10n.t("打开完全磁盘访问权限", "Open Full Disk Access")) {
                            vm.openMacFullDiskAccessSettings()
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(AppTheme.warning)
                        .controlSize(.small)
                    }
                    Button {
                        vm.dismissTransferPermissionAlert()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(AppTheme.warning.opacity(0.11))
            }
            Divider()
            transferQueueSection
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .preferredColorScheme(l10n.appearance.colorScheme)
        .onAppear {
            vm.initialLoad()
        }
        .sheet(isPresented: Binding(
            get: { vm.newFolderTargetIsRemote != nil },
            set: { if !$0 { vm.newFolderTargetIsRemote = nil } }
        )) {
            newFolderSheet
        }
    }

    // MARK: - 1. Top Device & Central Transfer Pill Bar

    private var topDeviceHeaderBar: some View {
        HStack(spacing: 12) {
            // Local device info (left)
            HStack(spacing: 7) {
                Text(l10n.t("本地设备", "Local Device"))
                    .font(.system(size: 13, weight: .semibold))
                Text(vm.localDeviceName)
                    .font(.system(size: 12.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                if !vm.localIP.isEmpty {
                    Text("(\(vm.localIP))")
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            // Center directional transfer pills (matching reference layout in NodeDeck style)
            HStack(spacing: 14) {
                let canSendRight = !vm.localSelection.isEmpty
                Button {
                    vm.transferSelectedLocalToRemote()
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "paperplane.fill")
                            .font(.system(size: 12, weight: .semibold))
                        if vm.localSelection.count > 1 {
                            Text("\(vm.localSelection.count)")
                                .font(.system(size: 11, weight: .bold).monospacedDigit())
                        }
                    }
                    .foregroundStyle(canSendRight ? Color.white : Color.secondary.opacity(0.7))
                    .frame(width: 68, height: 30)
                    .background(
                        Capsule(style: .continuous)
                            .fill(canSendRight ? AppTheme.accent : Color(nsColor: .controlBackgroundColor))
                    )
                    .overlay(
                        Capsule(style: .continuous)
                            .stroke(canSendRight ? AppTheme.accent : AppTheme.subtleBorder, lineWidth: 1)
                    )
                }
                .buttonStyle(.plain)
                .disabled(!canSendRight)
                .help(l10n.t("将选中的本地文件传输到远程设备", "Transfer selected local item(s) to remote device"))

                let canSendLeft = !vm.remoteSelection.isEmpty
                Button {
                    vm.transferSelectedRemoteToLocal()
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "paperplane.fill")
                            .font(.system(size: 12, weight: .semibold))
                            .scaleEffect(x: -1, y: 1)
                        if vm.remoteSelection.count > 1 {
                            Text("\(vm.remoteSelection.count)")
                                .font(.system(size: 11, weight: .bold).monospacedDigit())
                        }
                    }
                    .foregroundStyle(canSendLeft ? Color.white : Color.secondary.opacity(0.7))
                    .frame(width: 68, height: 30)
                    .background(
                        Capsule(style: .continuous)
                            .fill(canSendLeft ? AppTheme.accent : Color(nsColor: .controlBackgroundColor))
                    )
                    .overlay(
                        Capsule(style: .continuous)
                            .stroke(canSendLeft ? AppTheme.accent : AppTheme.subtleBorder, lineWidth: 1)
                    )
                }
                .buttonStyle(.plain)
                .disabled(!canSendLeft)
                .help(l10n.t("将选中的远程文件下载到本地设备", "Download selected remote item(s) to local device"))
            }

            // Remote device info (right)
            HStack(spacing: 7) {
                Text(vm.host.alias)
                    .font(.system(size: 12.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                if !vm.remoteIP.isEmpty {
                    Text("(\(vm.remoteIP))")
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Text(l10n.t("远程设备", "Remote Device"))
                    .font(.system(size: 13, weight: .semibold))
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.65))
    }

    // MARK: - 2. Dual Navigation Toolbars

    private var dualToolbarRow: some View {
        HStack(spacing: 0) {
            navToolbar(
                canGoBack: !vm.localHistory.isEmpty,
                pathInput: $vm.localPathInput,
                isLoading: vm.localLoading,
                onBack: { vm.localGoBack() },
                onUp: { vm.localGoUp() },
                onHome: { vm.localGoHome() },
                onRefresh: { vm.loadLocal(path: vm.localPath, pushHistory: false) },
                onSubmitPath: { vm.loadLocal(path: vm.localPathInput, pushHistory: true) },
                onNewFolder: { vm.promptNewFolder(isRemote: false) }
            )
            Divider()
            navToolbar(
                canGoBack: !vm.remoteHistory.isEmpty,
                pathInput: $vm.remotePathInput,
                isLoading: vm.remoteLoading,
                onBack: { vm.remoteGoBack() },
                onUp: { vm.remoteGoUp() },
                onHome: { vm.remoteGoHome() },
                onRefresh: { vm.loadRemote(path: vm.remotePath, pushHistory: false) },
                onSubmitPath: { vm.loadRemote(path: vm.remotePathInput, pushHistory: true) },
                onNewFolder: { vm.promptNewFolder(isRemote: true) }
            )
        }
        .frame(height: 40)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private func navToolbar(
        canGoBack: Bool,
        pathInput: Binding<String>,
        isLoading: Bool,
        onBack: @escaping () -> Void,
        onUp: @escaping () -> Void,
        onHome: @escaping () -> Void,
        onRefresh: @escaping () -> Void,
        onSubmitPath: @escaping () -> Void,
        onNewFolder: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 5) {
            navIconButton("arrow.left", disabled: !canGoBack, help: l10n.t("后退", "Back"), action: onBack)
            navIconButton("arrow.up", disabled: false, help: l10n.t("上级目录", "Parent Folder"), action: onUp)
            navIconButton("house", disabled: false, help: l10n.t("主目录", "Home"), action: onHome)
            navIconButton("arrow.clockwise", disabled: isLoading, help: l10n.t("刷新", "Refresh"), action: onRefresh)

            TextField("", text: pathInput)
                .textFieldStyle(.plain)
                .font(.system(size: 12, design: .monospaced))
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Color(nsColor: .textBackgroundColor))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .stroke(AppTheme.subtleBorder, lineWidth: 1)
                )
                .onSubmit(onSubmitPath)

            navIconButton("folder.badge.plus", disabled: false, help: l10n.t("新建文件夹", "New Folder"), action: onNewFolder)
        }
        .padding(.horizontal, 10)
        .frame(maxWidth: .infinity)
    }

    private func navIconButton(
        _ systemName: String,
        disabled: Bool,
        help: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(disabled ? Color.secondary.opacity(0.35) : Color.secondary)
                .frame(width: 24, height: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .help(help)
    }

    // MARK: - 3. Dual-Pane File Browser

    private var dualPaneBrowser: some View {
        HStack(spacing: 0) {
            filePane(
                entries: vm.localEntries,
                selection: vm.localSelection,
                isLoading: vm.localLoading,
                errorText: vm.localError,
                isPermissionError: vm.localErrorIsPermission,
                isRemote: false,
                onSelect: { entry, additive in vm.toggleLocalSelection(entry, additive: additive) },
                onDoubleClick: { entry in
                    if entry.isDirectory {
                        vm.loadLocal(path: entry.path, pushHistory: true)
                    } else {
                        vm.enqueueUploads([entry])
                    }
                },
                onTransfer: { entry in vm.enqueueUploads([entry]) },
                onDelete: { entry in vm.deleteLocal(entry) },
                onRetry: { vm.loadLocal(path: vm.localPath, pushHistory: false) }
            )

            Divider()

            filePane(
                entries: vm.remoteEntries,
                selection: vm.remoteSelection,
                isLoading: vm.remoteLoading,
                errorText: vm.remoteError,
                isPermissionError: vm.remoteErrorIsPermission,
                isRemote: true,
                onSelect: { entry, additive in vm.toggleRemoteSelection(entry, additive: additive) },
                onDoubleClick: { entry in
                    if entry.isDirectory {
                        vm.loadRemote(path: entry.path, pushHistory: true)
                    } else {
                        vm.enqueueDownloads([entry])
                    }
                },
                onTransfer: { entry in vm.enqueueDownloads([entry]) },
                onDelete: { entry in vm.deleteRemote(entry) },
                onRetry: { vm.loadRemote(path: vm.remotePath, pushHistory: false) }
            )
            .overlay(
                RoundedRectangle(cornerRadius: 0)
                    .stroke(isDropTargeted ? AppTheme.accent : Color.clear, lineWidth: 2)
            )
            .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
                for provider in providers {
                    provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                        guard let data = item as? Data,
                              let url = URL(dataRepresentation: data, relativeTo: nil)
                        else { return }
                        Task { @MainActor in
                            vm.enqueueDroppedLocalURLs([url])
                        }
                    }
                }
                return true
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func filePane(
        entries: [FileTransferEntry],
        selection: Set<String>,
        isLoading: Bool,
        errorText: String?,
        isPermissionError: Bool,
        isRemote: Bool,
        onSelect: @escaping (FileTransferEntry, Bool) -> Void,
        onDoubleClick: @escaping (FileTransferEntry) -> Void,
        onTransfer: @escaping (FileTransferEntry) -> Void,
        onDelete: @escaping (FileTransferEntry) -> Void,
        onRetry: @escaping () -> Void
    ) -> some View {
        VStack(spacing: 0) {
            // 3-column table header (名称 | 大小 | 修改日期)
            HStack(spacing: 8) {
                Text(l10n.t("名称", "Name"))
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text(l10n.t("大小", "Size"))
                    .frame(width: 82, alignment: .trailing)
                Text(l10n.t("修改日期", "Modified"))
                    .frame(width: 132, alignment: .trailing)
            }
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 12)
            .frame(height: 28)
            .background(Color(nsColor: .controlBackgroundColor).opacity(0.55))

            Divider()

            if isLoading && entries.isEmpty {
                VStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(l10n.t("正在加载目录…", "Loading directory…"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let err = errorText {
                VStack(spacing: 10) {
                    Image(systemName: isPermissionError ? "lock.shield.fill" : "exclamationmark.triangle")
                        .font(.title2)
                        .foregroundStyle(AppTheme.warning)
                    if isPermissionError {
                        Text(isRemote
                             ? l10n.t("目标 Mac 受保护文件夹无法访问", "Remote Mac Protected Folder")
                             : l10n.t("此文件夹受 macOS 隐私保护", "Protected by macOS Privacy"))
                            .font(.system(size: 12.5, weight: .semibold))
                    }
                    Text(err)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 24)
                    if isPermissionError && !isRemote {
                        HStack(spacing: 8) {
                            Button(l10n.t("打开完全磁盘访问权限", "Open Full Disk Access")) {
                                vm.openMacFullDiskAccessSettings()
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(AppTheme.warning)
                            .controlSize(.small)

                            Button(l10n.t("在访达中定位 NodeDeck", "Reveal NodeDeck")) {
                                vm.revealNodeDeckInFinder()
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }
                    Button(l10n.t("重试", "Retry"), action: onRetry)
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if entries.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: "folder")
                        .font(.title3)
                        .foregroundStyle(.tertiary)
                    Text(l10n.t("此文件夹为空", "Folder is empty"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(entries) { entry in
                            let isSelected = selection.contains(entry.path)
                            HStack(spacing: 8) {
                                Image(systemName: entry.isDirectory ? "folder.fill" : "doc.text")
                                    .font(.system(size: 13))
                                    .foregroundStyle(
                                        isSelected
                                            ? Color.white
                                            : (entry.isDirectory ? AppTheme.accent : Color.secondary)
                                    )
                                    .frame(width: 16)

                                Text(entry.name)
                                    .font(.system(size: 12))
                                    .foregroundStyle(isSelected ? Color.white : Color.primary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                    .frame(maxWidth: .infinity, alignment: .leading)

                                Text(entry.isDirectory ? "" : DisplayFormat.bytes(entry.size))
                                    .font(.system(size: 11.5, design: .monospaced))
                                    .foregroundStyle(isSelected ? Color.white.opacity(0.9) : Color.secondary)
                                    .frame(width: 82, alignment: .trailing)

                                Text(formatModified(entry.modified))
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(isSelected ? Color.white.opacity(0.85) : Color.secondary)
                                    .frame(width: 132, alignment: .trailing)
                            }
                            .padding(.horizontal, 12)
                            .frame(height: 27)
                            .background(isSelected ? AppTheme.accent : Color.clear)
                            .contentShape(Rectangle())
                            .onTapGesture(count: 2) {
                                onDoubleClick(entry)
                            }
                            .onTapGesture(count: 1) {
                                let additive = NSEvent.modifierFlags.contains(.command)
                                onSelect(entry, additive)
                            }
                            .contextMenu {
                                Button(isRemote
                                       ? l10n.t("下载到本地", "Download to Local")
                                       : l10n.t("传输到远程", "Upload to Remote")) {
                                    onTransfer(entry)
                                }
                                if !isRemote {
                                    Button(l10n.t("在访达中显示", "Reveal in Finder")) {
                                        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: entry.path)])
                                    }
                                }
                                Divider()
                                Button(l10n.t("删除", "Delete"), role: .destructive) {
                                    onDelete(entry)
                                }
                            }
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - 4. Bottom Transfer Queue Section

    private var transferQueueSection: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Text(l10n.t("文件传输列表", "Transfer List"))
                    .font(.system(size: 12, weight: .semibold))

                HStack(spacing: 4) {
                    Circle()
                        .fill(vm.activeTransport == .peerAgent ? AppTheme.statusColor(.online) : AppTheme.accent)
                        .frame(width: 6, height: 6)
                    Text(vm.activeTransport == .peerAgent
                         ? l10n.t("Mesh 直传 (免 SSH)", "Mesh Direct (Zero-SSH)")
                         : l10n.t("SSH 复用流", "SSH Multiplexed"))
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(Capsule(style: .continuous).fill(Color(nsColor: .controlBackgroundColor)))

                if !vm.tasks.isEmpty {
                    let active = vm.tasks.filter { $0.status == .queued || $0.status == .transferring }.count
                    let done = vm.tasks.filter { $0.status == .completed }.count
                    Text(l10n.t("进行中 \(active) · 已完成 \(done)", "Active \(active) · Done \(done)"))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Capsule(style: .continuous).fill(Color(nsColor: .controlBackgroundColor)))
                }
                Spacer()

                HStack(spacing: 5) {
                    Text(l10n.t("同名冲突", "Conflict"))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    Picker("", selection: $vm.conflictPolicy) {
                        Text(l10n.t("覆盖", "Overwrite")).tag(FileConflictPolicy.overwrite)
                        Text(l10n.t("跳过", "Skip")).tag(FileConflictPolicy.skip)
                        Text(l10n.t("重命名", "Rename")).tag(FileConflictPolicy.rename)
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .controlSize(.small)
                    .frame(width: 82)
                }

                if vm.tasks.contains(where: { item in
                    switch item.status {
                    case .completed, .failed, .skipped, .cancelled: return true
                    case .queued, .transferring: return false
                    }
                }) {
                    Button(l10n.t("清空记录", "Clear Finished")) {
                        vm.clearCompletedTasks()
                    }
                    .buttonStyle(.borderless)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 14)
            .frame(height: 32)
            .background(Color(nsColor: .controlBackgroundColor).opacity(0.45))

            Divider()

            // 5-column header (文件名称 | 大小 | 本地路径 | 远程路径 | 状态 / 进度)
            HStack(spacing: 8) {
                Text(l10n.t("文件名称", "File Name"))
                    .frame(width: 170, alignment: .leading)
                Text(l10n.t("大小", "Size"))
                    .frame(width: 78, alignment: .trailing)
                Text(l10n.t("本地路径", "Local Path"))
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text(l10n.t("远程路径", "Remote Path"))
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text(l10n.t("状态 / 进度", "Status / Progress"))
                    .frame(width: 225, alignment: .leading)
            }
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 14)
            .frame(height: 26)
            .background(Color(nsColor: .controlBackgroundColor).opacity(0.28))

            Divider()

            if vm.tasks.isEmpty {
                Text(l10n.t("选择文件后点击上方传输箭头，或将文件拖入右侧面板即可开始互传", "Select items and click a transfer arrow above, or drag files into the remote pane"))
                    .font(.system(size: 11.5))
                    .foregroundStyle(.tertiary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(vm.tasks) { item in
                            HStack(spacing: 8) {
                                HStack(spacing: 5) {
                                    Image(systemName: item.direction == .upload ? "arrow.right.circle.fill" : "arrow.left.circle.fill")
                                        .font(.system(size: 11))
                                        .foregroundStyle(AppTheme.accent)
                                    Text(item.fileName)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }
                                .frame(width: 170, alignment: .leading)

                                Text(item.isDirectory && item.size == 0 ? l10n.t("文件夹", "Folder") : DisplayFormat.bytes(item.size))
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                    .frame(width: 78, alignment: .trailing)

                                Text(item.localPath)
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.head)
                                    .help(item.localPath)
                                    .frame(maxWidth: .infinity, alignment: .leading)

                                Text(item.remotePath)
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.head)
                                    .help(item.remotePath)
                                    .frame(maxWidth: .infinity, alignment: .leading)

                                statusCell(item)
                                    .frame(width: 225, alignment: .leading)
                            }
                            .font(.system(size: 11.5))
                            .padding(.horizontal, 14)
                            .frame(height: 28)
                            Divider().opacity(0.4)
                        }
                    }
                }
            }
        }
        .frame(height: 192)
    }

    private func formatSpeed(_ bps: Double) -> String {
        guard bps > 1 else { return "" }
        if bps >= 1024 * 1024 {
            return String(format: "%.1f MB/s", bps / (1024 * 1024))
        }
        return String(format: "%.0f KB/s", bps / 1024)
    }

    @ViewBuilder
    private func statusCell(_ item: FileTransferTaskItem) -> some View {
        switch item.status {
        case .queued:
            HStack(spacing: 6) {
                Label(l10n.t("等待中", "Queued"), systemImage: "clock")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    vm.cancelTask(item.id)
                } label: {
                    Image(systemName: "xmark.circle")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
                .help(l10n.t("取消排队", "Cancel"))
            }
        case .transferring:
            HStack(spacing: 6) {
                VStack(alignment: .leading, spacing: 2) {
                    ProgressView(value: item.size > 0 ? item.progressFraction : nil)
                        .progressViewStyle(.linear)
                        .tint(AppTheme.accent)
                    HStack(spacing: 4) {
                        if item.size > 0 {
                            Text("\(Int(item.progressFraction * 100))%")
                                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                .foregroundStyle(AppTheme.accent)
                        }
                        let spd = formatSpeed(item.speedBytesPerSec)
                        if !spd.isEmpty {
                            Text(spd)
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                Button {
                    vm.cancelTask(item.id)
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
                .help(l10n.t("取消传输", "Cancel transfer"))
            }
        case .completed:
            Label(l10n.t("已完成", "Completed"), systemImage: "checkmark.circle.fill")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(AppTheme.statusColor(.online))
        case .skipped:
            Label(l10n.t("已跳过（同名）", "Skipped"), systemImage: "arrow.uturn.right.circle.fill")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.orange)
        case .cancelled:
            Label(l10n.t("已取消", "Cancelled"), systemImage: "slash.circle")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
        case .failed(let err):
            HStack(spacing: 4) {
                Label(err, systemImage: "xmark.circle.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(AppTheme.critical)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .help(err)
                if err.contains("完全磁盘访问权限") || err.contains("隐私保护") {
                    Button(l10n.t("解决", "Fix")) {
                        let isRem = err.contains("目标 Mac")
                        vm.transferPermissionAlert = (isRemote: isRem, message: err)
                        if !isRem {
                            vm.openMacFullDiskAccessSettings()
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }
            }
        }
    }

    private var newFolderSheet: some View {
        let isRemote = vm.newFolderTargetIsRemote ?? false
        return VStack(alignment: .leading, spacing: 14) {
            Text(isRemote
                 ? l10n.t("在远程设备新建文件夹", "New Remote Folder")
                 : l10n.t("在本地设备新建文件夹", "New Local Folder"))
                .font(.headline)

            TextField(l10n.t("文件夹名称", "Folder Name"), text: $vm.newFolderName)
                .textFieldStyle(.roundedBorder)
                .onSubmit { vm.confirmNewFolder() }

            HStack {
                Spacer()
                Button(l10n.t("取消", "Cancel")) {
                    vm.newFolderTargetIsRemote = nil
                }
                Button(l10n.t("创建", "Create")) {
                    vm.confirmNewFolder()
                }
                .buttonStyle(.borderedProminent)
                .tint(AppTheme.accent)
                .disabled(vm.newFolderName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 340)
    }

    private func formatModified(_ epoch: TimeInterval) -> String {
        guard epoch > 0 else { return "" }
        return Self.dateFormatter.string(from: Date(timeIntervalSince1970: epoch))
    }
}
