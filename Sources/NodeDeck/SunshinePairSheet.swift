import AppKit
import NodeDeckCore
import SwiftUI

struct SunshinePairSheet: View {
    @EnvironmentObject private var store: HostMonitor
    @ObservedObject private var l10n = AppLocalization.shared
    @Environment(\.dismiss) private var dismiss

    let host: SSHHost

    @State private var address: String
    @State private var httpPortText: String
    @State private var accessPassword: String = ""
    @State private var rememberDevice: Bool = true
    @State private var isPairingByCode: Bool = false

    @State private var showFallbackMethods: Bool = false
    @State private var sudoPassword: String = ""
    @State private var isPairingSSH: Bool = false

    @State private var statusMessage: String?
    @State private var errorMessage: String?
    @State private var didSucceed: Bool = false

    init(host: SSHHost, initialAddress: String? = nil, initialPort: Int? = nil) {
        self.host = host
        _address = State(initialValue: initialAddress ?? host.hostName)
        let defaultPort = initialPort ?? 47989
        _httpPortText = State(initialValue: String(defaultPort))
    }

    private var webUIURL: String {
        let port = (Int(httpPortText) ?? 47989) + 1
        return "https://\(address):\(port)/pin"
    }

    private var isWindowsHost: Bool {
        store.resolvedPlatform(for: host) == .windows
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(AppTheme.accent.opacity(0.16))
                    Image(systemName: "key.fill")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(AppTheme.accent)
                }
                .frame(width: 34, height: 34)

                VStack(alignment: .leading, spacing: 2) {
                    Text(l10n.t("配对 \(host.alias)", "Pair \(host.alias)"))
                        .font(.headline)
                    Text(l10n.t(
                        "输入对方「本机被控设置」中的配对码（本机访问密码），验证后自动下发证书完成配对。",
                        "Enter \(host.alias)'s Pairing Code (Local Access Password) to automatically authorize and pair."
                    ))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            }

            // Primary Unified Zero-Trust Pairing Flow
            VStack(alignment: .leading, spacing: 10) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(l10n.t("配对码（本机访问密码）", "Pairing Code (Local Access Password)"))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    SecureField(l10n.t("例如：7K4M-9P2X", "e.g. 7K4M-9P2X"), text: $accessPassword)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 13.5, design: .monospaced))
                        .onSubmit { startAccessCodePairing() }
                }

                Toggle(
                    l10n.t("记住此设备（下次无感直连）", "Remember this device (seamless reconnect)"),
                    isOn: $rememberDevice
                )
                .font(.caption)
                .toggleStyle(.checkbox)

                Button {
                    startAccessCodePairing()
                } label: {
                    HStack(spacing: 6) {
                        if isPairingByCode {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: "checkmark.shield.fill")
                        }
                        Text(
                            isPairingByCode
                                ? l10n.t("正在验证配对码并下发证书…", "Verifying & Pairing…")
                                : l10n.t("验证配对码并配对 \(host.alias)", "Verify & Pair \(host.alias)")
                        )
                        .fontWeight(.semibold)
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(AppTheme.accent)
                .keyboardShortcut(.defaultAction)
                .disabled(
                    isBusy
                        || accessPassword.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        || address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                )
            }
            .padding(12)
            .background(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(AppTheme.accent.opacity(0.07))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .strokeBorder(AppTheme.accent.opacity(0.22), lineWidth: 1)
            )

            if let statusMessage {
                HStack(spacing: 8) {
                    if isBusy {
                        ProgressView().controlSize(.small)
                    } else if didSucceed {
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                    }
                    Text(statusMessage)
                        .font(.caption)
                        .foregroundStyle(didSucceed ? .green : .secondary)
                }
            }

            if let errorMessage {
                Text(errorMessage)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            // Collapsed Fallback Methods
            DisclosureGroup(
                l10n.t("更多配对方式（第三方主机 / SSH 备用）", "Fallback Methods (WebUI PIN / SSH)"),
                isExpanded: $showFallbackMethods
            ) {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(l10n.t("宿主机地址", "Host Address"))
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                            TextField("10.99.0.1", text: $address)
                                .textFieldStyle(.roundedBorder)
                                .font(.system(size: 12, design: .monospaced))
                        }

                        VStack(alignment: .leading, spacing: 4) {
                            Text(l10n.t("HTTP 端口", "HTTP Port"))
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                            TextField("47989", text: $httpPortText)
                                .textFieldStyle(.roundedBorder)
                                .font(.system(size: 12, design: .monospaced))
                        }
                        .frame(width: 90)
                    }

                    if !isWindowsHost {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(l10n.t("SSH 注入配对（可选 sudo 密码，留空仅用 SSH）", "SSH Cert Injection (optional sudo password)"))
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                            HStack(spacing: 8) {
                                SecureField(l10n.t("留空跳过 sudo", "Optional sudo"), text: $sudoPassword)
                                    .textFieldStyle(.roundedBorder)
                                    .font(.system(size: 12, design: .monospaced))
                                Button(isPairingSSH ? l10n.t("配对中…", "Pairing…") : l10n.t("SSH 注入配对", "SSH Pair")) {
                                    startSSHPairing()
                                }
                                .buttonStyle(.bordered)
                                .disabled(isBusy || address.trimmingCharacters(in: .whitespaces).isEmpty)
                            }
                        }
                    }

                    Button(l10n.t("打开宿主机 Sunshine PIN 网页台", "Open Sunshine PIN Web UI")) {
                        if let url = URL(string: webUIURL) {
                            NSWorkspace.shared.open(url)
                        }
                    }
                    .buttonStyle(.link)
                    .font(.caption)
                }
                .padding(.top, 6)
            }
            .font(.caption.weight(.medium))

            Divider()

            HStack {
                Spacer()
                Button(l10n.t("关闭", "Close")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(20)
        .frame(width: 460)
    }

    private var isBusy: Bool {
        isPairingByCode || isPairingSSH
    }

    private func startAccessCodePairing() {
        let trimmedAddr = address.trimmingCharacters(in: .whitespacesAndNewlines)
        let port = Int(httpPortText.trimmingCharacters(in: .whitespaces)) ?? 47989
        let code = accessPassword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !code.isEmpty, !trimmedAddr.isEmpty else { return }

        isPairingByCode = true
        errorMessage = nil
        statusMessage = l10n.t("正在向 \(host.alias) 验证配对码并下发证书…", "Verifying pairing code with \(host.alias)…")

        Task {
            do {
                let msg = try await store.pairWithAccessPassword(
                    code,
                    for: host,
                    address: trimmedAddr,
                    httpPort: port,
                    remember: rememberDevice
                )
                didSucceed = true
                statusMessage = msg
                isPairingByCode = false
                try? await Task.sleep(nanoseconds: 650_000_000)
                dismiss()
            } catch {
                isPairingByCode = false
                statusMessage = nil
                errorMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            }
        }
    }

    private func startSSHPairing() {
        let trimmedAddr = address.trimmingCharacters(in: .whitespacesAndNewlines)
        let port = Int(httpPortText.trimmingCharacters(in: .whitespaces)) ?? 47989
        isPairingSSH = true
        errorMessage = nil
        statusMessage = l10n.t(
            "正在通过 SSH 将本机证书写入 \(host.alias)…",
            "Injecting local client cert into \(host.alias) via SSH…"
        )

        Task {
            do {
                let paired = try await SunshineClient.shared.pairViaSudoerSSH(
                    hostAlias: host.alias,
                    address: trimmedAddr,
                    httpPort: port,
                    password: sudoPassword
                )
                store.saveSunshineHostConfig(paired)
                didSucceed = true
                isPairingSSH = false
                dismiss()
            } catch {
                isPairingSSH = false
                statusMessage = nil
                errorMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            }
        }
    }
}
