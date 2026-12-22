import SwiftUI

struct ContentView: View {
    @EnvironmentObject var store: AppStore
    @ObservedObject private var i18n = LocalizationStore.shared

    @State private var columnVisibility: NavigationSplitViewVisibility = .all
    @State private var showingAddHost = false
    @State private var showingAccountSheet = false
    @State private var showingSettingsSheet = false
    @State private var showingUpdateSheet = false

    private enum ActiveSheet: String, Identifiable {
        case userAgreement
        case hostAccess
        case account
        case addHost
        case settings
        case update
        case coopRooms
        case remoteAssist
        var id: String { rawValue }
    }

    private var activeSheetBinding: Binding<ActiveSheet?> {
        Binding<ActiveSheet?>(
            get: {
                if store.isShowingUserAgreement { return .userAgreement }
                if store.pendingHostAccessRequest != nil { return .hostAccess }
                if showingAccountSheet { return .account }
                if showingAddHost { return .addHost }
                if showingSettingsSheet { return .settings }
                if showingUpdateSheet { return .update }
                if store.isShowingCoopRooms { return .coopRooms }
                if store.isShowingRemoteAssist { return .remoteAssist }
                return nil
            },
            set: { newVal in
                guard newVal == nil else { return }
                if store.isShowingUserAgreement && store.hasAcceptedUserAgreement {
                    store.isShowingUserAgreement = false
                }
                if store.pendingHostAccessRequest != nil {
                    store.pendingHostAccessRequest = nil
                }
                showingAccountSheet = false
                showingAddHost = false
                showingSettingsSheet = false
                showingUpdateSheet = false
                store.isShowingCoopRooms = false
                store.isShowingRemoteAssist = false
            }
        )
    }

    var body: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            HostListView(
                showingAddHost: $showingAddHost,
                showingAccountSheet: $showingAccountSheet,
                showingSettingsSheet: $showingSettingsSheet,
                showingUpdateSheet: $showingUpdateSheet
            )
        } detail: {
            if let host = store.selectedHost {
                HostDetailView(host: host)
            } else {
                emptyDetailView
            }
        }
        .navigationSplitViewStyle(.balanced)
        .tint(AppTheme.accent)
        .sheet(item: activeSheetBinding) { sheet in
            switch sheet {
            case .userAgreement:
                IOSUserAgreementSheet(requireAcceptance: !store.hasAcceptedUserAgreement)
                    .environmentObject(store)
            case .hostAccess:
                if let req = store.pendingHostAccessRequest {
                    IOSHostAccessPromptSheet(request: req)
                        .environmentObject(store)
                }
            case .account:
                AccountSheet()
                    .environmentObject(store)
            case .addHost:
                HostEditorSheet(existingHost: nil)
                    .environmentObject(store)
            case .settings:
                SettingsAndUpdatesSheet()
                    .environmentObject(store)
            case .update:
                UpdateSheet()
                    .environmentObject(store)
            case .coopRooms:
                IOSCoopRoomsSheet(isAssistOnly: false)
                    .environmentObject(store)
            case .remoteAssist:
                IOSCoopRoomsSheet(isAssistOnly: true)
                    .environmentObject(store)
            }
        }
        .alert(
            L("\"\(store.pendingStreamBusyPrompt?.host.alias ?? "")\" Is Already in Use", "「\(store.pendingStreamBusyPrompt?.host.alias ?? "")」正在被远控中"),
            isPresented: Binding(
                get: { store.pendingStreamBusyPrompt != nil },
                set: { if !$0 { store.pendingStreamBusyPrompt = nil } }
            ),
            presenting: store.pendingStreamBusyPrompt
        ) { prompt in
            Button(L("Take Over & Connect", "接管并连接"), role: .destructive) {
                store.pendingStreamBusyPrompt = nil
                store.startStream(
                    for: prompt.host,
                    appTitle: prompt.appTitle,
                    enablePrivacyScreen: prompt.enablePrivacyScreen,
                    enableVirtualDisplay: prompt.enableVirtualDisplay,
                    virtualDisplayMode: prompt.virtualDisplayMode,
                    virtualDisplayPlacement: prompt.virtualDisplayPlacement,
                    forceTakeover: true
                )
            }
            Button(L("Cancel", "取消"), role: .cancel) {
                store.pendingStreamBusyPrompt = nil
            }
        } message: { prompt in
            Text(L(
                "\"\(prompt.host.alias)\" is currently controlled by another device. A single host cannot be controlled by two clients simultaneously (independent pairs like 1→2 and 3→4 run in parallel).\n\nContinuing will take over the session and disconnect the previous controller.",
                "「\(prompt.host.alias)」当前已有其他设备正在远程控制。为保证键鼠焦点与桌面安全，同一主机不支持多人同时控制（不同设备间如 1→2、3→4 可并行互不干扰）。\n\n继续连接将接管当前会话并断开原控制端。"
            ))
        }
        .fullScreenCover(item: $store.activeStream) { target in
            StreamView(target: target) {
                store.endActiveStream(for: target.host.id)
            }
            .environmentObject(store)
        }
    }

    private var emptyDetailView: some View {
        VStack(spacing: 16) {
            Image(systemName: "ipad.and.iphone")
                .font(.system(size: 48))
                .foregroundStyle(AppTheme.accent)
            Text("NodeDeck for iPadOS")
                .font(.title2.weight(.bold))
            Text(L("Select a host from the sidebar, sign in to sync your NodeDeck devices, or add a Sunshine host directly by IP.", "从左侧边栏选择一台主机，登录控制面账号自动同步设备，或手动添加局域网内的 Sunshine 主机。"))
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 380)

            HStack(spacing: 12) {
                Button {
                    showingAddHost = true
                } label: {
                    Label(L("Add Host", "添加主机"), systemImage: "plus")
                        .fontWeight(.semibold)
                }
                .buttonStyle(.borderedProminent)
                .tint(AppTheme.accent)

                Button {
                    showingAccountSheet = true
                } label: {
                    Label(L("Sign In", "登录账号"), systemImage: "person.crop.circle")
                }
                .buttonStyle(.bordered)
            }
            .padding(.top, 4)
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(AppTheme.groupedBackground)
        .navigationTitle("NodeDeck")
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct IOSHostAccessPromptSheet: View {
    @EnvironmentObject var store: AppStore
    let request: HostAccessPromptRequest

    @State private var password: String = ""
    @State private var rememberDevice: Bool = true
    @State private var isVerifying: Bool = false
    @State private var errorMessage: String? = nil

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    HStack(spacing: 12) {
                        Image(systemName: "lock.shield.fill")
                            .font(.title2)
                            .foregroundStyle(AppTheme.accent)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(L("Host Access Password Required", "需要输入被控端访问密码"))
                                .font(.headline)
                            Text(L("Enter the local access password of \(request.host.alias) (visible in the host's Local Host Settings).", "请输入 \(request.host.alias) 的本机访问密码（可在对方「本机被控端设置」查看）。"))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 4)

                    SecureField(L("e.g. 7K4M-9P2X", "例如：7K4M-9P2X"), text: $password)
                        .font(.system(.body, design: .monospaced))
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.go)
                        .onSubmit { submit() }

                    Toggle(L("Remember this device", "记住此设备（更新或重启后依然无感直连）"), isOn: $rememberDevice)
                        .tint(AppTheme.accent)
                }

                if let err = errorMessage, !err.isEmpty {
                    Section {
                        Label(err, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red)
                            .font(.footnote)
                    }
                }

                Section {
                    Button {
                        submit()
                    } label: {
                        HStack {
                            Spacer()
                            if isVerifying {
                                ProgressView()
                            } else {
                                Text(L("Verify & Connect", "验证并连接"))
                                    .fontWeight(.semibold)
                            }
                            Spacer()
                        }
                    }
                    .disabled(isVerifying || password.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                } footer: {
                    Text(L("After connecting, you can choose to remember this password for seamless future connections.", "连接成功后会提示是否记住密码；记住后下次将无感直连。"))
                }
            }
            .navigationTitle(L("Verify Host", "主机密码验证"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L("Cancel", "取消")) {
                        store.pendingHostAccessRequest = nil
                    }
                }
            }
        }
        .presentationDetents([.medium])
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

struct IOSUserAgreementSheet: View {
    @EnvironmentObject var store: AppStore
    let requireAcceptance: Bool

    var body: some View {
        NavigationStack {
            IOSUserAgreementContentView(requireAcceptance: requireAcceptance)
                .environmentObject(store)
                .toolbar {
                    if !requireAcceptance {
                        ToolbarItem(placement: .confirmationAction) {
                            Button(L("Close", "关闭")) {
                                store.isShowingUserAgreement = false
                            }
                        }
                    }
                }
        }
        .interactiveDismissDisabled(requireAcceptance)
    }
}

struct IOSUserAgreementContentView: View {
    @EnvironmentObject var store: AppStore
    let requireAcceptance: Bool

    var body: some View {
        List {
                Section {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(L("Open-Source Acknowledgments", "一、开源软件借用与合规致谢"))
                            .font(.headline)
                        Text(L(
                            "NodeDeck respectfully builds upon and integrates the following open-source projects (full licenses in LICENSE & THIRD_PARTY_LICENSES.md):",
                            "NodeDeck 怀着诚挚的敬意借用并集成了以下优秀开源项目（完整源码与许可声明见仓库 LICENSE 与 THIRD_PARTY_LICENSES.md）："
                        ))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 4)

                    creditItem(
                        title: "Sunshine（日 · 远程桌面被控端）",
                        badge: "GPL-3.0",
                        subtitle: L("Embedded headless remote host engine (LizardByte/Sunshine).", "内置无头被控端 nodedeck-host 基于 LizardByte/Sunshine 开源项目编译与适配。")
                    )
                    creditItem(
                        title: "Moonlight / moonlight-common-c（月 · 串流客户端）",
                        badge: "GPL-3.0",
                        subtitle: L("Low-latency streaming client protocol (moonlight-stream).", "五端低延迟硬件加速串流协议客户端借用并集成开源 moonlight-common-c。")
                    )
                    creditItem(
                        title: "EasyTier（P2P 虚拟局域网组网）",
                        badge: "LGPL-3.0",
                        subtitle: L("Pure-Rust decentralized P2P virtual LAN mesh networking.", "跨网 UDP 打洞与朋友联机虚拟局域网组网由纯 Rust 开源项目 EasyTier 驱动。")
                    )
                    creditItem(
                        title: "FFmpeg / SDL2 / libopus / OpenSSL",
                        badge: "OSS",
                        subtitle: L("Video decoding, Opus audio codec, and TLS cryptography.", "用于视频硬解、低延迟音频与 TLS 安全加密通信。")
                    )
                }

                Section(header: Text(L("Security & Privacy Notice", "二、安全与隐私须知（同账号联机零越权）"))) {
                    Text(L(
                        "• Authorized Devices Only: Use remote desktop, file transfer, clipboard sync, and SSH strictly on devices you own or are explicitly authorized to access.\n• Zero Auto-Trust LAN Isolation: Sharing an account with friends for LAN gaming (Minecraft, Project Zomboid, etc.) does NOT grant remote control. Each host enforces a strictly local Access Password (never uploaded).\n• Local-First Privacy: Passwords, remembered tokens, and SSH keys remain strictly on your device.",
                        "• 仅限合法授权设备：仅可在本人拥有或已获设备所有者明确许可的设备上使用远控、文件、剪贴板与 SSH 功能，严禁未授权访问。\n• 同账号联机安全隔离：与朋友共用账号联机 MC / 僵尸毁灭工程等游戏时仅共享局域网通道；每台主机均有仅存本地的独立访问密码（永不上传服务器），请妥善保管并可随时重置或撤销设备。\n• 本地数据归属：密码、已记住令牌与 SSH 密钥仅存于本机，不上传任何第三方服务器。"
                    ))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }

                Section(header: Text(L("Terms of Use & Disclaimer", "三、用户协议与免责条款"))) {
                    Text(L(
                        "This software is provided 'AS IS' without warranty of any kind. Continuing confirms that you agree to these terms and acknowledge the upstream open-source licenses.",
                        "本软件按「现状（AS IS）」免费提供，不对网络波动、系统/驱动差异或误操作导致的损失承担责任。继续使用即表示你已阅读并同意本用户须知、用户协议与上述开源许可证条款。"
                    ))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }

                if requireAcceptance {
                    Section {
                        Button {
                            store.acceptUserAgreement()
                        } label: {
                            HStack {
                                Spacer()
                                Text(L("I Agree & Continue", "我已阅读并同意"))
                                    .fontWeight(.semibold)
                                Spacer()
                            }
                        }
                        .tint(AppTheme.accent)
                    }
                }
            }
            .navigationTitle(L("Terms & Open-Source", "用户须知与开源致谢"))
            .navigationBarTitleDisplayMode(.inline)
    }

    private func creditItem(title: String, badge: String, subtitle: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text(title).font(.subheadline.weight(.semibold))
                Text(badge)
                    .font(.caption2.monospaced())
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(Capsule().fill(AppTheme.accent.opacity(0.15)))
                    .foregroundStyle(AppTheme.accent)
            }
            Text(subtitle).font(.caption).foregroundStyle(.secondary)
        }
        .padding(.vertical, 2)
    }
}
