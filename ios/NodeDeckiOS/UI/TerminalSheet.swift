import SwiftUI
import UIKit

@MainActor
final class TerminalViewModel: ObservableObject {
    @Published var lines: [String] = []
    @Published var isConnected = false
    @Published var isConnecting = false
    @Published var errorMessage: String?

    private var shell: SSHShellSession?
    private var readTask: Task<Void, Never>?
    private var connectionGeneration: UInt64 = 0
    private var currentLine: String = ""
    private var inCSI = false
    private var inOSC = false
    private var escPending = false

    func connect(
        host: String,
        port: Int,
        username: String,
        password: String,
        privateKeyName: String?,
        keyPassphrase: String,
        cols: Int = 100,
        rows: Int = 32
    ) {
        disconnect()
        connectionGeneration &+= 1
        let myGen = connectionGeneration
        isConnecting = true
        errorMessage = nil
        lines = ["Connecting to \(username)@\(host):\(port)..."]
        currentLine = ""

        let resolved = SSHClient.shared.resolveKeyPaths(privateKeyName: privateKeyName)
        readTask = Task.detached(priority: .userInitiated) { [weak self] in
            do {
                let sh = try SSHShellSession(
                    host: host,
                    port: port,
                    username: username,
                    password: password,
                    privKeyPath: resolved.privPath,
                    pubKeyPath: resolved.pubPath,
                    keyPassphrase: keyPassphrase,
                    cols: cols,
                    rows: rows
                )
                let accepted = (await self?.acceptShell(sh, generation: myGen)) ?? false
                guard accepted else {
                    sh.close()
                    return
                }

                while !Task.isCancelled {
                    guard let data = sh.read(maxBytes: 4096, timeoutMs: 35) else {
                        break
                    }
                    if !data.isEmpty {
                        let stillCurrent = (await self?.receiveShellData(data, generation: myGen)) ?? false
                        if !stillCurrent {
                            break
                        }
                    }
                }

                sh.close()
                await self?.handleShellClosed(generation: myGen)
            } catch {
                let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                await self?.handleShellError(message, generation: myGen)
            }
        }
    }

    private func acceptShell(_ sh: SSHShellSession, generation: UInt64) -> Bool {
        guard connectionGeneration == generation, !Task.isCancelled else {
            return false
        }
        shell = sh
        isConnecting = false
        isConnected = true
        lines = []
        return true
    }

    private func receiveShellData(_ data: Data, generation: UInt64) -> Bool {
        guard connectionGeneration == generation else { return false }
        feedBytes(data)
        return true
    }

    private func handleShellClosed(generation: UInt64) {
        guard connectionGeneration == generation else { return }
        shell = nil
        isConnected = false
        isConnecting = false
        appendNotice("[Session closed]")
    }

    private func handleShellError(_ message: String, generation: UInt64) {
        guard connectionGeneration == generation else { return }
        isConnecting = false
        isConnected = false
        errorMessage = message
    }

    func send(_ text: String) {
        guard let sh = shell, let data = text.data(using: .utf8) else { return }
        Task.detached(priority: .userInitiated) {
            sh.write(data)
        }
    }

    func sendBytes(_ bytes: [UInt8]) {
        guard let sh = shell else { return }
        let data = Data(bytes)
        Task.detached(priority: .userInitiated) {
            sh.write(data)
        }
    }

    func clearScreen() {
        lines = []
        currentLine = ""
    }

    func disconnect() {
        connectionGeneration &+= 1
        readTask?.cancel()
        readTask = nil
        shell?.close()
        shell = nil
        isConnected = false
        isConnecting = false
    }

    private func appendNotice(_ msg: String) {
        if !currentLine.isEmpty {
            lines.append(currentLine)
            currentLine = ""
        }
        lines.append(msg)
    }

    private func feedBytes(_ data: Data) {
        let str = String(decoding: data, as: UTF8.self)
        var dirty = false
        for scalar in str.unicodeScalars {
            let v = scalar.value
            if inOSC {
                if v == 0x07 || v == 0x9C { inOSC = false }
                else if escPending && v == 0x5C { inOSC = false; escPending = false }
                else { escPending = (v == 0x1B) }
                continue
            }
            if inCSI {
                if v >= 0x40 && v <= 0x7E {
                    if v == 0x4A { // Clear screen ESC[2J
                        lines.removeAll()
                        currentLine = ""
                        dirty = true
                    } else if v == 0x4B { // Clear to EOL
                        dirty = true
                    }
                    inCSI = false
                }
                continue
            }
            if escPending {
                escPending = false
                if v == 0x5B { inCSI = true; continue }       // '['
                if v == 0x5D { inOSC = true; continue }       // ']'
                if v == 0x28 || v == 0x29 { continue }        // charset
                continue
            }
            switch v {
            case 0x1B:
                escPending = true
            case 0x0D: // CR
                currentLine = ""
                dirty = true
            case 0x0A: // LF
                lines.append(currentLine)
                currentLine = ""
                if lines.count > 1200 {
                    lines.removeFirst(lines.count - 1000)
                }
                dirty = true
            case 0x08, 0x7F: // Backspace
                if !currentLine.isEmpty {
                    currentLine.removeLast()
                    dirty = true
                }
            case 0x09: // Tab
                currentLine.append("    ")
                dirty = true
            case 0x07: // Bell
                break
            default:
                if v >= 0x20 {
                    currentLine.append(Character(scalar))
                    dirty = true
                }
            }
        }
        if dirty {
            // Mirror currentLine into the trailing display line cleanly
            if lines.isEmpty {
                lines = [currentLine]
            } else if str.hasSuffix("\n") {
                lines.append("")
            } else {
                if lines.last != currentLine {
                    // Keep committed lines separate from live prompt line
                    objectWillChange.send()
                }
            }
        }
    }

    var renderedText: String {
        if lines.isEmpty { return currentLine }
        if currentLine.isEmpty { return lines.joined(separator: "\n") }
        return lines.joined(separator: "\n") + "\n" + currentLine
    }
}

struct TerminalSheet: View {
    @EnvironmentObject var store: AppStore
    @Environment(\.dismiss) private var dismiss

    let host: HostRecord

    @StateObject private var vm = TerminalViewModel()
    @State private var commandInput: String = ""
    @FocusState private var inputFocused: Bool

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                ScrollViewReader { proxy in
                    ScrollView {
                        Text(vm.renderedText.isEmpty ? " " : vm.renderedText)
                            .font(.system(size: 13, design: .monospaced))
                            .foregroundStyle(Color(red: 0.88, green: 0.94, blue: 0.91))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                            .padding(12)
                        Color.clear.frame(height: 1).id("terminal-bottom")
                    }
                    .background(Color(red: 0.06, green: 0.08, blue: 0.10))
                    .onChange(of: vm.lines.count) { _, _ in
                        proxy.scrollTo("terminal-bottom", anchor: .bottom)
                    }
                }

                if let err = vm.errorMessage {
                    HStack {
                        Label(err, systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(AppTheme.offline)
                        Spacer()
                        Button(L("Retry", "重试")) { startSession() }
                            .font(.caption.weight(.semibold))
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(Color.red.opacity(0.12))
                }

                // Quick Terminal Control Keys
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        keyChip("Esc") { vm.sendBytes([0x1B]) }
                        keyChip("Tab") { vm.send("\t") }
                        keyChip("Ctrl+C") { vm.sendBytes([0x03]) }
                        keyChip("Ctrl+D") { vm.sendBytes([0x04]) }
                        keyChip("Ctrl+Z") { vm.sendBytes([0x1A]) }
                        keyChip("Ctrl+L") { vm.sendBytes([0x0C]) }
                        keyChip("↑") { vm.send("\u{1B}[A") }
                        keyChip("↓") { vm.send("\u{1B}[B") }
                        keyChip("←") { vm.send("\u{1B}[D") }
                        keyChip("→") { vm.send("\u{1B}[C") }
                        keyChip(L("Paste", "粘贴")) {
                            if let txt = UIPasteboard.general.string { vm.send(txt) }
                        }
                        keyChip(L("Clear", "清屏")) { vm.clearScreen() }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                }
                .background(Color(red: 0.11, green: 0.13, blue: 0.16))

                // Command Input Bar
                HStack(spacing: 8) {
                    TextField(L("Type command…", "输入命令…"), text: $commandInput)
                        .font(.system(size: 14, design: .monospaced))
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.send)
                        .focused($inputFocused)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)
                        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 8))
                        .onSubmit {
                            sendInputLine()
                        }

                    Button {
                        sendInputLine()
                    } label: {
                        Image(systemName: "return")
                            .font(.headline)
                            .padding(8)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(AppTheme.accent)
                    .disabled(!vm.isConnected)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(Color(.systemBackground))
            }
            .navigationTitle("\(host.alias) · SSH")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L("Close", "关闭")) {
                        vm.disconnect()
                        dismiss()
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        startSession()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                }
            }
            .onAppear {
                startSession()
            }
            .onDisappear {
                vm.disconnect()
            }
        }
    }

    private func sendInputLine() {
        let cmd = commandInput
        commandInput = ""
        vm.send(cmd + "\n")
    }

    private func keyChip(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                .foregroundStyle(.white)
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background(Color.white.opacity(0.14), in: RoundedRectangle(cornerRadius: 6))
        }
    }

    private func startSession() {
        let conn = store.resolvedSSHConnection(for: host)
        guard !conn.user.isEmpty else {
            vm.errorMessage = L("Please set an SSH username in Host Settings first.", "请先在主机编辑中填写 SSH 用户名。")
            return
        }
        vm.connect(
            host: conn.host,
            port: conn.port,
            username: conn.user,
            password: conn.password,
            privateKeyName: conn.keyName,
            keyPassphrase: conn.keyPassphrase
        )
    }
}
