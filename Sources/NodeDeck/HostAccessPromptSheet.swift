import NodeDeckCore
import SwiftUI

struct HostAccessAuthRequest: Identifiable {
    enum Action {
        case remoteDesktop(
            hostAlias: String?,
            address: String,
            httpPort: Int,
            appTitle: String,
            width: Int,
            height: Int,
            fps: Int,
            enablePrivacyScreen: Bool,
            enableVirtualDisplay: Bool,
            virtualDisplayMode: VirtualDisplayMode = .isolated,
            virtualDisplayPlacement: VirtualDisplayPlacement = .right,
            startFullscreen: Bool = false
        )
        case fileTransfer(host: SSHHost, remoteIP: String)
    }

    let id = UUID()
    let displayName: String
    let address: String
    let action: Action
}

struct HostAccessPromptSheet: View {
    @EnvironmentObject private var store: HostMonitor
    @ObservedObject private var l10n = AppLocalization.shared
    let request: HostAccessAuthRequest

    @State private var password: String = ""
    @State private var rememberDevice: Bool = true
    @State private var isVerifying: Bool = false
    @State private var errorMessage: String? = nil
    @FocusState private var isFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(AppTheme.accent.opacity(0.16))
                    Image(systemName: "lock.shield.fill")
                        .font(.system(size: 20, weight: .semibold))
                        .foregroundStyle(AppTheme.accent)
                }
                .frame(width: 40, height: 40)

                VStack(alignment: .leading, spacing: 2) {
                    Text(l10n.t("输入被控端访问密码", "Enter Host Access Password"))
                        .font(.headline)
                    Text(l10n.t(
                        "需要验证 \(request.displayName) (\(request.address)) 的本机访问密码后才能远控或访问文件。",
                        "Verify the local access password of \(request.displayName) (\(request.address)) before connecting."
                    ))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }

                Spacer()
            }

            VStack(alignment: .leading, spacing: 6) {
                Text(l10n.t("访问密码（在对方 NodeDeck「本机被控设置」中查看）", "Access Password (visible in the host's Local Host Settings)"))
                    .font(.caption)
                    .foregroundStyle(.secondary)

                SecureField(l10n.t("例如：7K4M-9P2X", "e.g. 7K4M-9P2X"), text: $password)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 14, design: .monospaced))
                    .focused($isFocused)
                    .onSubmit {
                        submit()
                    }
            }

            if let err = errorMessage, !err.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                    Text(err)
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }

            Toggle(l10n.t("记住此设备（更新或重启后依然无感直连）", "Remember this device (persists across host updates)"), isOn: $rememberDevice)
                .toggleStyle(.checkbox)
                .font(.caption)

            HStack {
                Spacer()
                Button(l10n.t("取消", "Cancel")) {
                    store.pendingHostAccessRequest = nil
                }
                .keyboardShortcut(.cancelAction)

                Button {
                    submit()
                } label: {
                    if isVerifying {
                        ProgressView().controlSize(.small)
                    } else {
                        Text(l10n.t("验证并连接", "Verify & Connect"))
                    }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(isVerifying || password.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 440)
        .onAppear {
            isFocused = true
        }
    }

    private func submit() {
        let pwd = password.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !pwd.isEmpty, !isVerifying else { return }
        isVerifying = true
        errorMessage = nil

        Task {
            let err = await store.verifyHostAccessPassword(pwd, for: request, remember: rememberDevice)
            isVerifying = false
            if let err {
                errorMessage = err
            }
        }
    }
}
