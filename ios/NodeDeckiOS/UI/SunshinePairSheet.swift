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

    @State private var sshUser: String = ""
    @State private var sshPassword: String = ""
    @State private var saveSshPassword: Bool = true
    @State private var isActivatingByAccount = false
    @State private var isPairingSSH = false

    @State private var showPinFallback = false
    @State private var pin: String = SunshineClient.generateRandomPin()
    @State private var isPairingPin = false

    @State private var statusMessage: String?
    @State private var errorMessage: String?
    @State private var didSucceed = false

    private var pinWebURL: URL? {
        URL(string: "https://\(displayAddress):\(host.httpPort + 1)/pin")
    }

    var body: some View {
        NavigationStack {
            Form {
                if store.account.isLoggedIn && host.source == .synced {
                    Section {
                        VStack(alignment: .leading, spacing: 10) {
                            HStack(spacing: 10) {
                                Image(systemName: "person.badge.key.fill")
                                    .font(.title3)
                                    .foregroundStyle(AppTheme.online)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(L("Account Activation", "账号一键配对"))
                                        .font(.subheadline.weight(.semibold))
                                    Text(L("Syncs certificate via \(store.account.username) and activates the remote desktop host.", "通过账号 \(store.account.username) 同步证书并唤醒远端桌面服务。"))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }

                            Button {
                                Task { await runAccountActivation() }
                            } label: {
                                HStack {
                                    Spacer()
                                    if isActivatingByAccount {
                                        ProgressView().tint(.white)
                                    } else {
                                        Image(systemName: "bolt.shield.fill")
                                    }
                                    Text(
                                        isActivatingByAccount
                                            ? L("Activating…", "正在激活…")
                                            : L("Activate & Pair \(host.alias)", "激活并配对 \(host.alias)")
                                    )
                                    .fontWeight(.semibold)
                                    Spacer()
                                }
                                .padding(.vertical, 4)
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(AppTheme.online)
                            .disabled(isBusy)
                        }
                        .padding(.vertical, 4)
                    }
                }

                Section {
                    LabeledContent(L("Address", "地址")) {
                        Text("\(displayAddress):\(host.sshPort > 0 ? host.sshPort : 22)")
                            .font(.subheadline.monospaced())
                            .foregroundStyle(.secondary)
                    }

                    LabeledContent(L("Username", "用户名")) {
                        TextField("ubuntu", text: $sshUser)
                            .multilineTextAlignment(.trailing)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }

                    LabeledContent(L("Password", "密码")) {
                        SecureField(L("Optional", "留空使用密钥"), text: $sshPassword)
                            .multilineTextAlignment(.trailing)
                    }

                    Toggle(L("Remember Password", "记住密码"), isOn: $saveSshPassword)

                    Button {
                        Task { await runSSHPairing() }
                    } label: {
                        HStack {
                            Spacer()
                            if isPairingSSH {
                                ProgressView().tint(.white)
                            } else {
                                Image(systemName: "lock.shield.fill")
                            }
                            Text(
                                isPairingSSH
                                    ? L("Pairing via SSH…", "正在配对…")
                                    : L("Pair via SSH", "SSH 一键配对")
                            )
                            .fontWeight(.semibold)
                            Spacer()
                        }
                        .padding(.vertical, 4)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(AppTheme.accent)
                    .disabled(isBusy || sshUser.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                } header: {
                    Text(L("SSH Pairing", "SSH 配对"))
                } footer: {
                    Text(L("Injects this device's client certificate over SSH and reloads the remote desktop service.", "通过 SSH 注入本机证书并自动重载远端桌面服务，无需输入 PIN 码。"))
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

                Section {
                    DisclosureGroup(L("PIN Pairing", "PIN 码配对"), isExpanded: $showPinFallback) {
                        VStack(spacing: 12) {
                            HStack(spacing: 10) {
                                ForEach(Array(pin.enumerated()), id: \.offset) { _, ch in
                                    Text(String(ch))
                                        .font(.system(size: 26, weight: .bold, design: .monospaced))
                                        .frame(width: 44, height: 52)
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
        isActivatingByAccount || isPairingSSH || isPairingPin
    }

    private func runAccountActivation() async {
        isActivatingByAccount = true
        errorMessage = nil
        statusMessage = L("Activating remote host…", "正在激活远端主机…")
        defer { isActivatingByAccount = false }
        do {
            let msg = try await store.pairViaAccountActivation(for: host)
            didSucceed = true
            statusMessage = msg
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
