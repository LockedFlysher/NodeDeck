import NodeDeckCore
import SwiftUI

struct AccountSheet: View {
    @EnvironmentObject private var store: HostMonitor
    @ObservedObject private var l10n = AppLocalization.shared
    @Environment(\.dismiss) private var dismiss

    @State private var authMode = 0 // 0 = Sign In, 1 = Register
    @State private var username = ""
    @State private var password = ""
    @State private var inviteCode = ""
    @State private var serverUrl = ControlPlaneClient.defaultServerURL
    @State private var showServerConfig = false
    @State private var busy = false
    @State private var errorMessage: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                HStack(spacing: 10) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(AppTheme.accent.opacity(0.16))
                        Image(systemName: "person.crop.circle.fill")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(AppTheme.accent)
                    }
                    .frame(width: 34, height: 34)
                    Text(l10n.t("账号与组网", "Account & Mesh"))
                        .font(.title2.weight(.semibold))
                    Spacer()
                }

                Divider()

                if !store.accountSession.isLoggedIn {
                    VStack(alignment: .leading, spacing: 14) {
                        Picker("", selection: $authMode) {
                            Text(l10n.t("登录", "Sign In")).tag(0)
                            Text(l10n.t("注册", "Register")).tag(1)
                        }
                        .pickerStyle(.segmented)

                        VStack(alignment: .leading, spacing: 10) {
                            TextField(l10n.t("用户名", "Username"), text: $username)
                                .textFieldStyle(.roundedBorder)

                            SecureField(l10n.t("密码", "Password"), text: $password)
                                .textFieldStyle(.roundedBorder)

                            if authMode == 1 {
                                TextField(l10n.t("邀请码", "Invite Code"), text: $inviteCode)
                                    .textFieldStyle(.roundedBorder)
                            }

                            DisclosureGroup(l10n.t("服务器地址", "Server URL"), isExpanded: $showServerConfig) {
                                TextField("https://...", text: $serverUrl)
                                    .textFieldStyle(.roundedBorder)
                                    .padding(.top, 4)
                            }
                            .font(.caption)
                        }

                        if let errorMessage {
                            Text(errorMessage)
                                .font(.caption)
                                .foregroundStyle(.red)
                        }

                        HStack {
                            Spacer()
                            Button {
                                submitAuth()
                            } label: {
                                HStack(spacing: 6) {
                                    if busy { ProgressView().controlSize(.small) }
                                    Text(authMode == 0
                                        ? l10n.t("登录", "Sign In")
                                        : l10n.t("注册", "Register"))
                                }
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(AppTheme.accent)
                            .disabled(busy || username.trimmingCharacters(in: .whitespaces).isEmpty || password.isEmpty)
                        }
                    }
                    .frame(maxWidth: 460)
                } else {
                    VStack(alignment: .leading, spacing: 14) {
                        HStack {
                            VStack(alignment: .leading, spacing: 3) {
                                Text("\(store.accountSession.username) · \(store.accountSession.virtualCidr)")
                                    .font(.headline)
                                Text(store.accountSession.deviceName)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            AsyncActionButton(variant: .bordered, controlSize: .small) {
                                await store.syncAccountState()
                            } label: {
                                Label(l10n.t("同步设备", "Sync"), systemImage: "arrow.clockwise")
                            }
                            if EmbeddedEasyTierManager.isAutoMeshDaemonInstalled() {
                                if EmbeddedEasyTierManager.isAutoMeshDaemonDecoupled() {
                                    HStack(spacing: 5) {
                                        Circle().fill(Color.green).frame(width: 7, height: 7)
                                        Text(l10n.t("常驻组网已就绪", "Mesh Active"))
                                            .font(.caption.weight(.semibold))
                                            .foregroundStyle(.green)
                                    }
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 5)
                                    .background(Color.green.opacity(0.14), in: Capsule())
                                } else {
                                    AsyncActionButton(variant: .prominent, controlSize: .small) {
                                        errorMessage = nil
                                        do {
                                            try await store.startBuiltInMacMesh()
                                        } catch {
                                            errorMessage = error.localizedDescription
                                        }
                                    } label: {
                                        Text(l10n.t("升级常驻服务", "Upgrade Daemon"))
                                    }
                                    .help(l10n.t("将组网服务迁移至独立系统目录，此后更新应用不断网", "Move mesh daemon to system directory so app updates never drop mesh"))
                                }
                            } else {
                                AsyncActionButton(variant: .prominent, controlSize: .small) {
                                    errorMessage = nil
                                    do {
                                        try await store.startBuiltInMacMesh()
                                    } catch {
                                        errorMessage = error.localizedDescription
                                    }
                                } label: {
                                    Text(l10n.t("开启后台组网", "Enable Mesh"))
                                }
                            }
                        }

                        if let errorMessage {
                            Text(errorMessage)
                                .font(.caption)
                                .foregroundStyle(.red)
                        }

                        Divider()

                        Text(l10n.t("名下设备 (\(store.accountDevices.count))", "Devices (\(store.accountDevices.count))"))
                            .font(.subheadline.weight(.semibold))

                        VStack(spacing: 8) {
                            ForEach(store.accountDevices) { dev in
                                HStack {
                                    Circle()
                                        .fill(dev.online ? Color.green : Color.secondary.opacity(0.4))
                                        .frame(width: 8, height: 8)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text("\(dev.deviceName) (\(dev.platform))")
                                            .font(.subheadline.weight(.medium))
                                        Text(dev.virtualIp)
                                            .font(.caption.monospaced())
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                }
                                .padding(10)
                                .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
                            }
                        }

                        HStack {
                            AsyncActionButton(variant: .destructiveBordered, controlSize: .regular) {
                                await store.logoutAccount()
                            } label: {
                                Text(l10n.t("退出登录", "Sign Out"))
                            }
                            Spacer()
                        }
                        .padding(.top, 4)
                    }
                }
            }
            .padding(24)
            .frame(maxWidth: 820, alignment: .leading)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onAppear {
            if !store.accountSession.serverUrl.isEmpty {
                serverUrl = store.accountSession.serverUrl
            }
            if !store.accountSession.username.isEmpty {
                username = store.accountSession.username
            }
        }
    }

    private func submitAuth() {
        busy = true
        errorMessage = nil
        let cleanUrl = serverUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanUser = username.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanInvite = inviteCode.trimmingCharacters(in: .whitespacesAndNewlines)
        Task {
            do {
                if authMode == 0 {
                    try await store.loginAccount(serverUrl: cleanUrl, username: cleanUser, password: password)
                } else {
                    try await store.registerAccount(serverUrl: cleanUrl, username: cleanUser, password: password, inviteCode: cleanInvite)
                }
                password = ""
            } catch {
                errorMessage = error.localizedDescription
            }
            busy = false
        }
    }
}
