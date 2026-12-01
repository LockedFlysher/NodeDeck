import SwiftUI

struct AccountSheet: View {
    @EnvironmentObject var store: AppStore
    @Environment(\.dismiss) private var dismiss

    @State private var isRegisterMode = false
    @State private var serverUrl: String = ControlPlaneClient.defaultServerURL
    @State private var username: String = ""
    @State private var password: String = ""
    @State private var inviteCode: String = ""
    @State private var localError: String?

    var body: some View {
        NavigationStack {
            Form {
                if store.account.isLoggedIn {
                    loggedInSections
                } else {
                    authFormSections
                }
            }
            .navigationTitle(L("NodeDeck Account", "NodeDeck 账号"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(L("Done", "完成")) { dismiss() }
                }
            }
            .onAppear {
                if !store.account.serverUrl.isEmpty {
                    serverUrl = store.account.serverUrl
                }
            }
        }
    }

    @ViewBuilder
    private var loggedInSections: some View {
        Section(L("Signed In", "当前账号")) {
            LabeledContent(L("Username", "用户名"), value: store.account.username)
            LabeledContent(L("Device", "本机名称"), value: store.account.deviceName)
            LabeledContent(L("Role", "角色"), value: L("Controller (iPadOS)", "主控端 (iPadOS)"))
            if !store.account.virtualCidr.isEmpty {
                LabeledContent(L("Assigned Mesh IP", "分配虚拟 IP"), value: store.account.virtualCidr)
            }
            LabeledContent(L("Server", "控制面地址"), value: store.account.serverUrl)
        }

        if let mesh = store.account.mesh {
            Section(L("Mesh Network", "组网")) {
                HStack {
                    Text(L("Status", "状态"))
                    Spacer()
                    meshStatusLabel
                }
                LabeledContent(L("Network", "网络"), value: mesh.networkName)
                LabeledContent(L("Subnet", "网段"), value: mesh.subnet)
                LabeledContent(L("Seed", "节点"), value: mesh.seedUri)
                if !store.mesh.peers.isEmpty {
                    ForEach(store.mesh.peers) { peer in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(peer.hostname.isEmpty ? peer.virtualIP : peer.hostname)
                                    .font(.subheadline.weight(.medium))
                                Text(peer.virtualIP)
                                    .font(.caption.monospaced())
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Text(peer.shortBadge)
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 7)
                                .padding(.vertical, 3)
                                .background(peer.isDirect ? AppTheme.online.opacity(0.16) : AppTheme.mesh.opacity(0.16), in: Capsule())
                                .foregroundStyle(peer.isDirect ? AppTheme.online : AppTheme.mesh)
                            if peer.latencyMs > 0 {
                                Text(String(format: "%.0fms", peer.latencyMs))
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                Button {
                    Task { await store.reconnectMesh() }
                } label: {
                    Label(L("Reconnect Mesh", "重新连接组网"), systemImage: "arrow.triangle.2.circlepath")
                }

                if let err = store.mesh.lastError, !err.isEmpty {
                    Text(err)
                        .font(.caption.monospaced())
                        .foregroundStyle(AppTheme.offline)
                }
                if !store.mesh.recentEvents.isEmpty {
                    DisclosureGroup(L("Diagnostics", "诊断日志")) {
                        ForEach(Array(store.mesh.recentEvents.enumerated()), id: \.offset) { _, ev in
                            Text(ev)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }

        Section(L("SSH Public Key", "SSH 公钥")) {
            let pub = store.localSshPublicKey()
            Text(pub.isEmpty ? "--" : pub)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.secondary)
                .lineLimit(3)
                .textSelection(.enabled)
            if !pub.isEmpty {
                Button {
                    UIPasteboard.general.string = pub
                } label: {
                    Label(L("Copy Public Key", "复制公钥"), systemImage: "doc.on.doc")
                }
            }
        }

        Section(L("Account Devices (\(store.accountDevices.count))", "账号设备 (\(store.accountDevices.count))")) {
            ForEach(store.accountDevices) { dev in
                HStack {
                    Image(systemName: AppTheme.platformSymbol(dev.platform))
                        .foregroundStyle(AppTheme.accent)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(dev.deviceName)
                            .font(.subheadline.weight(.medium))
                        Text([dev.virtualIp, dev.lanIps.first].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · "))
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Circle()
                        .fill(dev.online ? AppTheme.online : .secondary.opacity(0.4))
                        .frame(width: 8, height: 8)
                }
            }
        }

        if let status = store.accountStatusMessage {
            Section {
                Text(status)
                    .font(.caption)
                    .foregroundStyle(AppTheme.online)
            }
        }

        if let err = store.accountErrorMessage {
            Section {
                Text(err)
                    .font(.caption)
                    .foregroundStyle(AppTheme.offline)
            }
        }

        Section {
            Button {
                Task {
                    await store.syncAccountNow(silent: false)
                    await store.probeAllHosts()
                }
            } label: {
                HStack {
                    if store.isSyncingAccount {
                        ProgressView()
                    }
                    Text(L("Sync Now & Probe Hosts", "立即同步并探测主机"))
                }
            }
            .disabled(store.isSyncingAccount)

            Button(role: .destructive) {
                Task { await store.logout() }
            } label: {
                Text(L("Sign Out", "退出登录"))
            }
        }
    }

    @ViewBuilder
    private var meshStatusLabel: some View {
        switch store.mesh.state {
        case .connected(let count):
            Label(L("Connected (\(count) peers)", "已连通（\(count) 节点）"), systemImage: "checkmark.circle.fill")
                .font(.caption.weight(.semibold))
                .foregroundStyle(AppTheme.online)
        case .connecting:
            HStack(spacing: 6) {
                ProgressView().scaleEffect(0.75)
                Text(L("Connecting…", "连接中…"))
                    .font(.caption)
                    .foregroundStyle(AppTheme.warning)
            }
        case .error(let msg):
            Text(msg)
                .font(.caption)
                .foregroundStyle(AppTheme.offline)
                .lineLimit(2)
        case .stopped:
            Text(L("Stopped", "未启动"))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private var authFormSections: some View {
        Section {
            Picker("", selection: $isRegisterMode) {
                Text(L("Sign In", "登录")).tag(false)
                Text(L("Register", "注册")).tag(true)
            }
            .pickerStyle(.segmented)
        }

        Section(L("Control Plane", "控制面服务器")) {
            TextField("https://...", text: $serverUrl)
                .keyboardType(.URL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
        }

        Section(L("Credentials", "账号凭据")) {
            TextField(L("Username", "用户名"), text: $username)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            SecureField(L("Password", "密码"), text: $password)
            if isRegisterMode {
                TextField(L("Invite Code", "邀请码"), text: $inviteCode)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            }
        }

        if let localError {
            Section {
                Text(localError)
                    .font(.caption)
                    .foregroundStyle(AppTheme.offline)
            }
        }

        Section {
            Button {
                Task { await submitAuth() }
            } label: {
                HStack {
                    Spacer()
                    if store.isSyncingAccount {
                        ProgressView()
                    } else {
                        Text(isRegisterMode ? L("Create Account & Sync", "注册并同步") : L("Sign In & Sync", "登录并同步"))
                            .fontWeight(.semibold)
                    }
                    Spacer()
                }
            }
            .disabled(store.isSyncingAccount || username.isEmpty || password.isEmpty)
        }
    }

    private func submitAuth() async {
        localError = nil
        do {
            if isRegisterMode {
                try await store.register(
                    serverUrl: serverUrl.trimmingCharacters(in: .whitespacesAndNewlines),
                    username: username.trimmingCharacters(in: .whitespacesAndNewlines),
                    password: password,
                    inviteCode: inviteCode.trimmingCharacters(in: .whitespacesAndNewlines)
                )
            } else {
                try await store.login(
                    serverUrl: serverUrl.trimmingCharacters(in: .whitespacesAndNewlines),
                    username: username.trimmingCharacters(in: .whitespacesAndNewlines),
                    password: password
                )
            }
        } catch {
            localError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
    }
}
