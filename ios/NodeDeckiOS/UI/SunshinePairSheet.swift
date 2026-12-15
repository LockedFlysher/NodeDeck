import SwiftUI
import UIKit

struct SunshinePairSheet: View {
    @EnvironmentObject var store: AppStore
    @Environment(\.dismiss) private var dismiss

    let host: HostRecord
    let displayAddress: String
    let sshConnectAddress: String
    let sshConnectPort: Int
    let pinConnectAddress: String
    let pinHttpPort: Int
    let pinHttpsPortOverride: Int?

    @State private var accessPassword: String = ""
    @State private var rememberDevice: Bool = true
    @State private var isPairingByCode: Bool = false

    @State private var showFallbackMethods = false
    @State private var pin: String = SunshineClient.generateRandomPin()
    @State private var isPairingPin = false

    @State private var sshUser: String = ""
    @State private var sshPassword: String = ""
    @State private var saveSshPassword: Bool = true
    @State private var isPairingSSH = false

    @State private var statusMessage: String?
    @State private var errorMessage: String?
    @State private var didSucceed = false

    private var isWindowsHost: Bool {
        host.platform.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().contains("win")
    }

    private var pinWebURL: URL? {
        URL(string: "https://\(displayAddress):\(host.httpPort + 1)/pin")
    }

    var body: some View {
        NavigationStack {
            Form {
                // Primary Unified Zero-Trust Pairing Flow: Host Pairing Code (Local Access Password)
                Section {
                    HStack(spacing: 12) {
                        Image(systemName: "key.fill")
                            .font(.title3)
                            .foregroundStyle(AppTheme.accent)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(L("Host Pairing Code", "配对码（本机访问密码）"))
                                .font(.subheadline.weight(.semibold))
                            Text(L(
                                "Enter the local access password shown in \(host.alias)'s Local Host Settings. Automatically authorizes & pairs this device.",
                                "输入 \(host.alias)「本机被控设置」中的访问密码（配对码），验证后自动注入本机证书完成配对。"
                            ))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 2)

                    SecureField(L("e.g. 7K4M-9P2X", "例如：7K4M-9P2X"), text: $accessPassword)
                        .font(.system(.body, design: .monospaced))
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.go)
                        .onSubmit {
                            Task { await runAccessCodePairing() }
                        }

                    Toggle(L("Remember this device (seamless reconnect)", "记住此设备（下次无感直连）"), isOn: $rememberDevice)

                    Button {
                        Task { await runAccessCodePairing() }
                    } label: {
                        HStack {
                            Spacer()
                            if isPairingByCode {
                                ProgressView().tint(.white)
                            } else {
                                Image(systemName: "checkmark.shield.fill")
                            }
                            Text(
                                isPairingByCode
                                    ? L("Verifying & Pairing…", "正在验证配对码…")
                                    : L("Verify & Pair \(host.alias)", "验证配对码并配对")
                            )
                            .fontWeight(.semibold)
                            Spacer()
                        }
                        .padding(.vertical, 4)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(AppTheme.accent)
                    .disabled(isBusy || accessPassword.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }

                if let statusMessage {
                    Section {
                        Label(statusMessage, systemImage: didSucceed ? "checkmark.circle.fill" : "info.circle")
                            .font(.footnote)
                            .foregroundStyle(didSucceed ? AppTheme.online : .secondary)
                    }
                }
                if let errorMessage {
                    Section {
                        Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                            .font(.footnote)
                            .foregroundStyle(AppTheme.offline)
                    }
                }

                // Collapsed Fallback Methods (only for standalone Sunshine / non-PeerFS hosts)
                Section {
                    DisclosureGroup(L("Fallback Methods (PIN / SSH)", "更多配对方式（PIN 码 / 备用）"), isExpanded: $showFallbackMethods) {
                        VStack(alignment: .leading, spacing: 14) {
                            VStack(spacing: 10) {
                                Text(L("4-Digit Sunshine PIN", "4 位 Sunshine PIN 码"))
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.secondary)
                                    .frame(maxWidth: .infinity, alignment: .leading)

                                HStack(spacing: 10) {
                                    ForEach(Array(pin.enumerated()), id: \.offset) { _, ch in
                                        Text(String(ch))
                                            .font(.system(size: 24, weight: .bold, design: .monospaced))
                                            .frame(width: 42, height: 48)
                                            .background(AppTheme.accentSoft, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                                            .foregroundStyle(AppTheme.accent)
                                    }
                                }
                                HStack(spacing: 16) {
                                    Button {
                                        UIPasteboard.general.string = pin
                                        statusMessage = L("PIN copied", "已复制 PIN 码")
                                    } label: {
                                        Label(L("Copy", "复制"), systemImage: "doc.on.doc")
                                            .font(.caption)
                                    }
                                    Button {
                                        pin = SunshineClient.generateRandomPin()
                                    } label: {
                                        Label(L("Refresh", "更换"), systemImage: "arrow.triangle.2.circlepath")
                                            .font(.caption)
                                    }
                                    .disabled(isBusy)
                                    if let pinWebURL {
                                        Link(destination: pinWebURL) {
                                            Label("WebUI", systemImage: "safari")
                                                .font(.caption)
                                        }
                                    }
                                }
                                Button {
                                    Task { await runPinPairing() }
                                } label: {
                                    HStack {
                                        Spacer()
                                        if isPairingPin { ProgressView() }
                                        Text(isPairingPin ? L("Waiting for Host…", "等待主机确认…") : L("Start PIN Pairing", "开始 PIN 配对"))
                                        Spacer()
                                    }
                                }
                                .buttonStyle(.bordered)
                                .disabled(isBusy)
                            }

                            if !isWindowsHost {
                                Divider()
                                VStack(alignment: .leading, spacing: 8) {
                                    Text(L("SSH Certificate Injection (Linux / macOS)", "SSH 证书注入（Linux / macOS 备用）"))
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(.secondary)

                                    HStack {
                                        Text(L("Address", "地址")).font(.caption).foregroundStyle(.secondary)
                                        Spacer()
                                        Text("\(displayAddress):\(host.sshPort > 0 ? host.sshPort : 22)")
                                            .font(.caption.monospaced())
                                            .foregroundStyle(.secondary)
                                    }

                                    TextField(L("SSH Username", "SSH 用户名"), text: $sshUser)
                                        .textFieldStyle(.roundedBorder)
                                        .textInputAutocapitalization(.never)
                                        .autocorrectionDisabled()

                                    SecureField(L("SSH Password (leave empty for key)", "SSH 密码（留空使用密钥）"), text: $sshPassword)
                                        .textFieldStyle(.roundedBorder)

                                    Toggle(L("Remember SSH Password", "记住 SSH 密码"), isOn: $saveSshPassword)
                                        .font(.caption)

                                    Button {
                                        Task { await runSSHPairing() }
                                    } label: {
                                        HStack {
                                            Spacer()
                                            if isPairingSSH { ProgressView() }
                                            Text(isPairingSSH ? L("Pairing via SSH…", "正在通过 SSH 配对…") : L("Pair via SSH", "SSH 注入配对"))
                                            Spacer()
                                        }
                                    }
                                    .buttonStyle(.bordered)
                                    .disabled(isBusy || sshUser.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                                }
                            }
                        }
                        .padding(.vertical, 6)
                    }
                }
            }
            .navigationTitle(L("Pair \(host.alias)", "配对 \(host.alias)"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L("Close", "关闭")) { dismiss() }
                }
            }
            .onAppear {
                sshUser = host.sshUser
                sshPassword = host.sshPassword ?? ""
            }
        }
    }

    private var isBusy: Bool {
        isPairingByCode || isPairingSSH || isPairingPin
    }

    private func runAccessCodePairing() async {
        let code = accessPassword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !code.isEmpty else { return }
        isPairingByCode = true
        errorMessage = nil
        statusMessage = L("Verifying pairing code with \(host.alias)…", "正在向 \(host.alias) 验证配对码并下发证书…")
        defer { isPairingByCode = false }

        do {
            let msg = try await store.pairWithAccessPassword(code, for: host, remember: rememberDevice)
            didSucceed = true
            statusMessage = msg
            try? await Task.sleep(nanoseconds: 650_000_000)
            dismiss()
        } catch {
            errorMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            statusMessage = nil
        }
    }

    private func runSSHPairing() async {
        let user = sshUser.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !user.isEmpty else { return }

        isPairingSSH = true
        errorMessage = nil
        statusMessage = L("Connecting to \(displayAddress)…", "正在连接 \(displayAddress)…")
        defer { isPairingSSH = false }

        do {
            let detectedPort = try await store.pairViaSSH(
                for: host,
                sshHost: sshConnectAddress,
                sshPort: sshConnectPort,
                sshUser: user,
                sshPassword: sshPassword,
                sudoPassword: "",
                saveSshCredentials: saveSshPassword
            )
            didSucceed = true
            statusMessage = L("Paired successfully (port \(detectedPort)).", "配对成功，端口 \(detectedPort) 已就绪。")
        } catch {
            errorMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            statusMessage = nil
        }
    }

    private func runPinPairing() async {
        isPairingPin = true
        errorMessage = nil
        statusMessage = L("Waiting for host confirmation…", "等待主机确认…")
        defer { isPairingPin = false }

        do {
            let result = try await SunshineClient.shared.pairWithPin(
                address: pinConnectAddress,
                httpPort: pinHttpPort,
                httpsPortOverride: pinHttpsPortOverride,
                pin: pin
            )
            store.updateHost(id: host.id) { record in
                record.isPaired = true
                if pinHttpsPortOverride == nil {
                    record.httpsPort = result.httpsPort
                }
                if !result.serverName.isEmpty {
                    record.serverName = result.serverName
                }
            }
            didSucceed = true
            statusMessage = L("Paired with \(result.serverName).", "已与 \(result.serverName) 配对。")
            await store.probeHost(host)
        } catch {
            errorMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            statusMessage = nil
        }
    }
}
