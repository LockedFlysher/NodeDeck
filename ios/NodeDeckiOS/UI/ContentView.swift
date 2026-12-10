import SwiftUI

struct ContentView: View {
    @EnvironmentObject var store: AppStore
    @ObservedObject private var i18n = LocalizationStore.shared

    @State private var showingAddHost = false
    @State private var showingAccountSheet = false

    var body: some View {
        NavigationSplitView {
            HostListView(
                showingAddHost: $showingAddHost,
                showingAccountSheet: $showingAccountSheet
            )
        } detail: {
            if let host = store.selectedHost {
                HostDetailView(host: host)
            } else {
                emptyDetailView
            }
        }
        .tint(AppTheme.accent)
        .sheet(isPresented: $showingAddHost) {
            HostEditorSheet(existingHost: nil)
        }
        .sheet(isPresented: $showingAccountSheet) {
            AccountSheet()
        }
        .sheet(isPresented: $store.isShowingUserAgreement) {
            IOSUserAgreementSheet(requireAcceptance: !store.hasAcceptedUserAgreement)
                .environmentObject(store)
        }
        .sheet(isPresented: $store.isShowingCoopRooms) {
            IOSCoopRoomsSheet()
                .environmentObject(store)
        }
        .sheet(item: $store.pendingHostAccessRequest) { req in
            IOSHostAccessPromptSheet(request: req)
                .environmentObject(store)
        }
        .fullScreenCover(item: $store.activeStream) { target in
            StreamView(target: target) {
                store.activeStream = nil
                store.revokeEphemeralHostAuth(for: target.host)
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
    }
}

struct IOSHostAccessPromptSheet: View {
    @EnvironmentObject var store: AppStore
    let request: HostAccessPromptRequest

    @State private var password: String = ""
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
            let err = await store.verifyHostAccessPassword(pwd, for: request)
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

                Section {
                    Button {
                        if requireAcceptance {
                            store.acceptUserAgreement()
                        } else {
                            store.isShowingUserAgreement = false
                        }
                    } label: {
                        HStack {
                            Spacer()
                            Text(requireAcceptance ? L("I Agree & Continue", "我已阅读并同意") : L("Close", "关闭"))
                                .fontWeight(.semibold)
                            Spacer()
                        }
                    }
                    .tint(AppTheme.accent)
                }
            }
            .navigationTitle(L("Terms & Open-Source", "用户须知与开源致谢"))
            .navigationBarTitleDisplayMode(.inline)
        }
        .interactiveDismissDisabled(requireAcceptance)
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

// MARK: - Cross-User Secure Co-op Rooms (iOS / iPadOS)

struct IOSCoopPortRule: Codable, Equatable, Identifiable {
    var id: String { "\(protocolName):\(port)" }
    let port: Int
    let protocolName: String
    let label: String
    let connectAddress: String

    enum CodingKeys: String, CodingKey {
        case port
        case protocolName = "protocol"
        case label
        case connectAddress = "connect_address"
    }

    init(port: Int, protocolName: String, label: String, connectAddress: String = "") {
        self.port = port
        self.protocolName = protocolName
        self.label = label
        self.connectAddress = connectAddress
    }
}

struct IOSCoopHostInfo: Codable, Equatable {
    let userId: Int
    let username: String
    let deviceId: String
    let deviceName: String
    let platform: String
    let virtualIp: String
    let online: Bool
    let active: Bool

    enum CodingKeys: String, CodingKey {
        case userId = "user_id"
        case username
        case deviceId = "device_id"
        case deviceName = "device_name"
        case platform
        case virtualIp = "virtual_ip"
        case online
        case active
    }
}

struct IOSCoopMemberInfo: Codable, Equatable, Identifiable {
    var id: String { "\(userId):\(deviceId)" }
    let userId: Int
    let username: String
    let deviceId: String
    let deviceName: String
    let platform: String
    let virtualIp: String
    let role: String
    let isOwner: Bool
    let isSelf: Bool
    let active: Bool
    let online: Bool

    enum CodingKeys: String, CodingKey {
        case userId = "user_id"
        case username
        case deviceId = "device_id"
        case deviceName = "device_name"
        case platform
        case virtualIp = "virtual_ip"
        case role
        case isOwner = "is_owner"
        case isSelf = "is_self"
        case active
        case online
    }
}

struct IOSCoopRoom: Codable, Equatable, Identifiable {
    let id: String
    let roomCode: String
    let name: String
    let gameName: String
    let hasPassword: Bool
    let isOwner: Bool
    let isHost: Bool
    let myRole: String
    let myVirtualIp: String
    let isActiveOnThisDevice: Bool
    let aclRevision: Int
    let maxMembers: Int
    let host: IOSCoopHostInfo?
    let exposedPorts: [IOSCoopPortRule]
    let members: [IOSCoopMemberInfo]

    enum CodingKeys: String, CodingKey {
        case id
        case roomCode = "room_code"
        case name
        case gameName = "game_name"
        case hasPassword = "has_password"
        case isOwner = "is_owner"
        case isHost = "is_host"
        case myRole = "my_role"
        case myVirtualIp = "my_virtual_ip"
        case isActiveOnThisDevice = "is_active_on_this_device"
        case aclRevision = "acl_revision"
        case maxMembers = "max_members"
        case host
        case exposedPorts = "exposed_ports"
        case members
    }
}

private struct IOSCoopRoomsListResp: Decodable {
    let rooms: [IOSCoopRoom]?
}
private struct IOSCoopRoomSingleResp: Decodable {
    let room: IOSCoopRoom?
    let error: String?
}

struct IOSCoopRoomsSheet: View {
    @EnvironmentObject var store: AppStore
    @Environment(\.dismiss) private var dismiss

    @State private var mode = 0
    @State private var rooms: [IOSCoopRoom] = []
    @State private var isLoading = false
    @State private var errorMsg: String?
    @State private var infoMsg: String?

    @State private var createName = ""
    @State private var createGame = "Minecraft"
    @State private var createPorts = "25565/tcp/Minecraft"
    @State private var createPassword = ""

    @State private var joinCode = ""
    @State private var joinPassword = ""

    @State private var newPortText = ""
    @State private var newPortProto = "tcp"
    @State private var newPortLabel = ""

    private let presets: [(String, String)] = [
        ("Minecraft", "25565/tcp/Minecraft"),
        ("Project Zomboid", "16261/udp/Zomboid Main, 16262/udp/Zomboid Direct"),
        ("Terraria", "7777/tcp/Terraria"),
        ("Palworld", "8211/udp/Palworld"),
        ("Stardew Valley", "24642/udp/Stardew"),
        ("Custom", "25565/tcp/Game"),
    ]

    var body: some View {
        NavigationStack {
            List {
                if !store.account.isLoggedIn {
                    Section {
                        Text(L("Please sign in to your NodeDeck account first to create or join cross-user Co-op Rooms.", "请先登录你的 NodeDeck 独立账号后再创建或加入跨用户联机房间。"))
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                } else {
                    Section {
                        Picker("", selection: $mode) {
                            Text(L("Rooms (\(rooms.count))", "我的房间 (\(rooms.count))")).tag(0)
                            Text(L("Create", "创建房间")).tag(1)
                            Text(L("Join", "房间码加入")).tag(2)
                        }
                        .pickerStyle(.segmented)

                        Text(L("🔒 Isolated 10.100.x.0/24 room mesh with EasyTier ACL default-deny: only Host's declared game ports are open; SSH/SMB/RDP/Remote Desktop are blocked.", "🔒 安全隔离：独立 10.100.x.0/24 房间网段 + EasyTier ACL 默认拒绝入站，仅放行房主声明的游戏端口，SSH/SMB/远控全部阻断；踢人自动轮换密钥。"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    if let err = errorMsg {
                        Section { Text(err).font(.caption).foregroundStyle(.red) }
                    }
                    if let info = infoMsg {
                        Section { Text(info).font(.caption).foregroundStyle(.green) }
                    }

                    if mode == 1 {
                        Section(L("Create Co-op Room (Host)", "创建联机房间（成为房主）")) {
                            TextField(L("Room Name (e.g. MC Co-op)", "房间名称（如：MC 开黑）"), text: $createName)
                            Picker(L("Game Preset", "游戏预设"), selection: $createGame) {
                                ForEach(presets, id: \.0) { p in Text(p.0).tag(p.0) }
                            }
                            .onChange(of: createGame) { _, v in
                                if let f = presets.first(where: { $0.0 == v }) { createPorts = f.1 }
                            }
                            TextField("25565/tcp/Minecraft", text: $createPorts)
                                .font(.system(.caption, design: .monospaced))
                                .textInputAutocapitalization(.never)
                            SecureField(L("Room Password (optional)", "入房密码（可选）"), text: $createPassword)
                            Button(L("Create & Become Host", "创建并成为房主")) {
                                Task { await doCreate() }
                            }
                            .disabled(createName.trimmingCharacters(in: .whitespaces).isEmpty || isLoading)
                        }
                    } else if mode == 2 {
                        Section(L("Join by Room Code", "输入 6 位房间码加入")) {
                            TextField(L("Room Code (e.g. K7M9P2)", "6 位房间码（如 K7M9P2）"), text: $joinCode)
                                .font(.system(.body, design: .monospaced))
                                .textInputAutocapitalization(.characters)
                                .autocorrectionDisabled()
                            SecureField(L("Password (if required)", "入房密码（如有）"), text: $joinPassword)
                            Button(L("Join Room", "加入房间")) {
                                Task { await doJoin() }
                            }
                            .disabled(joinCode.trimmingCharacters(in: .whitespaces).isEmpty || isLoading)
                        }
                    } else if rooms.isEmpty {
                        Section {
                            Text(L("No co-op rooms yet. Create one or join with a friend's room code.", "暂无联机房间，可点击上方「创建房间」或「房间码加入」。"))
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        ForEach(rooms) { rm in
                            roomSection(rm)
                        }
                    }
                }
            }
            .navigationTitle(L("Co-op Rooms", "跨用户联机房间"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(L("Refresh", "刷新")) { Task { await refresh() } }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button(L("Done", "完成")) { dismiss() }
                }
            }
            .task { await refresh() }
        }
    }

    @ViewBuilder
    private func roomSection(_ rm: IOSCoopRoom) -> some View {
        let canManage = rm.isHost || rm.isOwner
        Section {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(rm.name).font(.headline)
                        Text(rm.gameName).font(.caption2).padding(.horizontal, 6).padding(.vertical, 2)
                            .background(Color.secondary.opacity(0.15), in: Capsule())
                    }
                    Text(L("Code: \(rm.roomCode) · My IP: \(rm.myVirtualIp) · ACL v\(rm.aclRevision)", "房间码: \(rm.roomCode) · 我的IP: \(rm.myVirtualIp) · ACL v\(rm.aclRevision)"))
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    UIPasteboard.general.string = rm.roomCode
                    infoMsg = L("Copied room code \(rm.roomCode)", "已复制房间码 \(rm.roomCode)")
                } label: {
                    Image(systemName: "doc.on.doc")
                }
            }

            if let h = rm.host {
                VStack(alignment: .leading, spacing: 4) {
                    Text("👑 \(L("Host", "房主")): \(h.username) · \(h.deviceName) (\(h.virtualIp))")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(AppTheme.accent)
                    Text(h.online ? L("Host Online", "房主在线") : L("Host Offline", "房主离线"))
                        .font(.caption2)
                        .foregroundStyle(h.online ? .green : .secondary)
                }
            }

            ForEach(Array(rm.exposedPorts.enumerated()), id: \.offset) { idx, p in
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("🔌 \(p.protocolName.uppercased()) :\(p.port) · \(p.label.isEmpty ? rm.gameName : p.label)")
                            .font(.caption.weight(.semibold))
                        if !p.connectAddress.isEmpty {
                            Text(p.connectAddress)
                                .font(.caption.monospaced())
                                .foregroundStyle(AppTheme.accent)
                        }
                    }
                    Spacer()
                    if !p.connectAddress.isEmpty {
                        Button(L("Copy", "复制")) {
                            UIPasteboard.general.string = p.connectAddress
                            infoMsg = L("Copied \(p.connectAddress)", "已复制 \(p.connectAddress)")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                    }
                    if canManage {
                        Button(role: .destructive) {
                            Task { await removePort(rm, idx: idx) }
                        } label: { Image(systemName: "trash") }
                        .buttonStyle(.borderless)
                    }
                }
            }

            if canManage {
                HStack(spacing: 6) {
                    TextField(L("Port", "端口"), text: $newPortText).keyboardType(.numberPad).frame(width: 72)
                    Picker("", selection: $newPortProto) {
                        Text("TCP").tag("tcp"); Text("UDP").tag("udp"); Text("Both").tag("both")
                    }.labelsHidden().frame(width: 74)
                    TextField(L("Label", "备注"), text: $newPortLabel)
                    Button("+") { Task { await addPort(rm) } }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.mini)
                }
            }

            ForEach(rm.members) { m in
                HStack {
                    Circle().fill(m.online ? Color.green : Color.secondary.opacity(0.4)).frame(width: 7, height: 7)
                    VStack(alignment: .leading, spacing: 1) {
                        HStack(spacing: 4) {
                            Text(m.username).font(.subheadline.weight(.medium))
                            if m.role == "host" { Text("👑").font(.caption) }
                            if m.isSelf { Text(L("(You)", "(本机)")).font(.caption2).foregroundStyle(.secondary) }
                        }
                        Text("\(m.deviceName) (\(m.platform)) · \(m.virtualIp)")
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if canManage && m.role != "host" {
                        Button(L("Host", "设房主")) { Task { await transferHost(rm.id, m: m) } }
                            .buttonStyle(.bordered).controlSize(.mini)
                    }
                    if canManage && !m.isSelf {
                        Button(L("Kick", "踢出"), role: .destructive) { Task { await kick(rm.id, m: m) } }
                            .buttonStyle(.bordered).controlSize(.mini)
                    }
                }
            }

            HStack {
                Button(rm.isActiveOnThisDevice ? L("Disconnect Room", "断开房间") : L("Activate Room", "接入房间")) {
                    Task { await callSimple(path: "/api/v1/rooms/\(rm.id)/\(rm.isActiveOnThisDevice ? "deactivate" : "activate")", method: "POST") }
                }
                .buttonStyle(.borderedProminent)
                .tint(rm.isActiveOnThisDevice ? .secondary : .green)
                .controlSize(.small)

                Spacer()

                Button(L("Leave", "退出"), role: .destructive) {
                    Task { await callSimple(path: "/api/v1/rooms/\(rm.id)/leave", method: "POST") }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                if rm.isOwner {
                    Button(L("Delete", "解散"), role: .destructive) {
                        Task { await callSimple(path: "/api/v1/rooms/\(rm.id)", method: "DELETE") }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
        }
    }

    private func apiReq(_ method: String, _ path: String, body: [String: Any]? = nil) async throws -> Data {
        let base = store.account.serverUrl.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let url = URL(string: base + path) else { throw URLError(.badURL) }
        var r = URLRequest(url: url)
        r.httpMethod = method
        r.timeoutInterval = 15
        r.setValue("Bearer \(store.account.token)", forHTTPHeaderField: "Authorization")
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let body { r.httpBody = try JSONSerialization.data(withJSONObject: body) }
        let (data, resp) = try await URLSession.shared.data(for: r)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        if !(200..<300).contains(code) {
            let msg = (try? JSONDecoder().decode(IOSCoopRoomSingleResp.self, from: data).error) ?? "HTTP \(code)"
            throw NSError(domain: "CoopRoom", code: code, userInfo: [NSLocalizedDescriptionKey: msg])
        }
        return data
    }

    private func refresh() async {
        guard store.account.isLoggedIn else { return }
        isLoading = true; defer { isLoading = false }
        do {
            let data = try await apiReq("GET", "/api/v1/rooms")
            rooms = (try JSONDecoder().decode(IOSCoopRoomsListResp.self, from: data)).rooms ?? []
            errorMsg = nil
        } catch { errorMsg = error.localizedDescription }
    }

    private func parsePorts(_ raw: String) -> [[String: Any]] {
        raw.split(separator: ",").compactMap { s in
            let parts = s.split(separator: "/", omittingEmptySubsequences: false).map { String($0).trimmingCharacters(in: .whitespaces) }
            guard let p = Int(parts.first ?? ""), (1...65535).contains(p) else { return nil }
            return ["port": p, "protocol": parts.count > 1 && !parts[1].isEmpty ? parts[1].lowercased() : "tcp", "label": parts.count > 2 ? parts[2] : ""]
        }
    }

    private func doCreate() async {
        isLoading = true; defer { isLoading = false }
        do {
            _ = try await apiReq("POST", "/api/v1/rooms", body: [
                "name": createName.trimmingCharacters(in: .whitespaces),
                "game_name": createGame,
                "password": createPassword,
                "exposed_ports": parsePorts(createPorts),
                "activate": true,
            ])
            createName = ""; createPassword = ""; mode = 0
            infoMsg = L("Room created!", "联机房间已创建！")
            await refresh()
        } catch { errorMsg = error.localizedDescription }
    }

    private func doJoin() async {
        isLoading = true; defer { isLoading = false }
        do {
            _ = try await apiReq("POST", "/api/v1/rooms/join", body: [
                "room_code": joinCode.trimmingCharacters(in: .whitespaces).uppercased(),
                "password": joinPassword,
                "activate": true,
            ])
            joinCode = ""; joinPassword = ""; mode = 0
            infoMsg = L("Joined room!", "已加入联机房间！")
            await refresh()
        } catch { errorMsg = error.localizedDescription }
    }

    private func addPort(_ rm: IOSCoopRoom) async {
        guard let p = Int(newPortText.trimmingCharacters(in: .whitespaces)), (1...65535).contains(p) else { return }
        var list = rm.exposedPorts.map { ["port": $0.port, "protocol": $0.protocolName, "label": $0.label] as [String: Any] }
        list.append(["port": p, "protocol": newPortProto, "label": newPortLabel.trimmingCharacters(in: .whitespaces)])
        do {
            _ = try await apiReq("POST", "/api/v1/rooms/\(rm.id)/ports", body: ["exposed_ports": list])
            newPortText = ""; newPortLabel = ""
            await refresh()
        } catch { errorMsg = error.localizedDescription }
    }

    private func removePort(_ rm: IOSCoopRoom, idx: Int) async {
        var list = rm.exposedPorts
        guard list.indices.contains(idx) else { return }
        list.remove(at: idx)
        let payload = list.map { ["port": $0.port, "protocol": $0.protocolName, "label": $0.label] as [String: Any] }
        do {
            _ = try await apiReq("POST", "/api/v1/rooms/\(rm.id)/ports", body: ["exposed_ports": payload])
            await refresh()
        } catch { errorMsg = error.localizedDescription }
    }

    private func transferHost(_ roomId: String, m: IOSCoopMemberInfo) async {
        do {
            _ = try await apiReq("POST", "/api/v1/rooms/\(roomId)/transfer-host", body: ["user_id": m.userId, "device_id": m.deviceId])
            await refresh()
        } catch { errorMsg = error.localizedDescription }
    }

    private func kick(_ roomId: String, m: IOSCoopMemberInfo) async {
        do {
            _ = try await apiReq("POST", "/api/v1/rooms/\(roomId)/kick", body: ["user_id": m.userId, "device_id": m.deviceId])
            infoMsg = L("Removed \(m.username) & rotated key", "已踢出 \(m.username) 并轮换房间密钥")
            await refresh()
        } catch { errorMsg = error.localizedDescription }
    }

    private func callSimple(path: String, method: String) async {
        do {
            _ = try await apiReq(method, path, body: method == "POST" ? [:] : nil)
            await refresh()
        } catch { errorMsg = error.localizedDescription }
    }
}
