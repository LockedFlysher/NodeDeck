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
            IOSCoopRoomsSheet(isAssistOnly: false)
                .environmentObject(store)
        }
        .sheet(isPresented: $store.isShowingRemoteAssist) {
            IOSCoopRoomsSheet(isAssistOnly: true)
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
                let cb = store.activeCollabCloseHandler
                store.activeCollabCloseHandler = nil
                cb?()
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
    let displayName: String
    let avatar: String
    let deviceId: String
    let deviceName: String
    let platform: String
    let virtualIp: String
    let online: Bool
    let active: Bool

    var effectiveDisplayName: String { displayName.isEmpty ? username : displayName }

    enum CodingKeys: String, CodingKey {
        case userId = "user_id"
        case username
        case displayName = "display_name"
        case avatar
        case deviceId = "device_id"
        case deviceName = "device_name"
        case platform
        case virtualIp = "virtual_ip"
        case online
        case active
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        userId = (try? c.decode(Int.self, forKey: .userId)) ?? 0
        username = (try? c.decode(String.self, forKey: .username)) ?? ""
        displayName = (try? c.decode(String.self, forKey: .displayName)) ?? ""
        avatar = (try? c.decode(String.self, forKey: .avatar)) ?? ""
        deviceId = (try? c.decode(String.self, forKey: .deviceId)) ?? ""
        deviceName = (try? c.decode(String.self, forKey: .deviceName)) ?? ""
        platform = (try? c.decode(String.self, forKey: .platform)) ?? ""
        virtualIp = (try? c.decode(String.self, forKey: .virtualIp)) ?? ""
        online = (try? c.decode(Bool.self, forKey: .online)) ?? false
        active = (try? c.decode(Bool.self, forKey: .active)) ?? false
    }
}

struct IOSCoopMemberInfo: Codable, Equatable, Identifiable {
    var id: String { isGuest ? "guest:\(guestId)" : "\(userId):\(deviceId)" }
    let userId: Int
    let guestId: Int
    let isGuest: Bool
    let username: String
    let displayName: String
    let avatar: String
    let deviceId: String
    let deviceName: String
    let platform: String
    let virtualIp: String
    let role: String
    let isOwner: Bool
    let isSelf: Bool
    let active: Bool
    let online: Bool

    var effectiveDisplayName: String { displayName.isEmpty ? username : displayName }

    enum CodingKeys: String, CodingKey {
        case userId = "user_id"
        case guestId = "guest_id"
        case isGuest = "is_guest"
        case username
        case displayName = "display_name"
        case avatar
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

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        userId = (try? c.decode(Int.self, forKey: .userId)) ?? 0
        guestId = (try? c.decode(Int.self, forKey: .guestId)) ?? 0
        isGuest = (try? c.decode(Bool.self, forKey: .isGuest)) ?? false
        username = (try? c.decode(String.self, forKey: .username)) ?? ""
        displayName = (try? c.decode(String.self, forKey: .displayName)) ?? ""
        avatar = (try? c.decode(String.self, forKey: .avatar)) ?? ""
        deviceId = (try? c.decode(String.self, forKey: .deviceId)) ?? ""
        deviceName = (try? c.decode(String.self, forKey: .deviceName)) ?? ""
        platform = (try? c.decode(String.self, forKey: .platform)) ?? ""
        virtualIp = (try? c.decode(String.self, forKey: .virtualIp)) ?? ""
        role = (try? c.decode(String.self, forKey: .role)) ?? "member"
        isOwner = (try? c.decode(Bool.self, forKey: .isOwner)) ?? false
        isSelf = (try? c.decode(Bool.self, forKey: .isSelf)) ?? false
        active = (try? c.decode(Bool.self, forKey: .active)) ?? false
        online = (try? c.decode(Bool.self, forKey: .online)) ?? false
    }
}

struct IOSCoopRoom: Codable, Equatable, Identifiable {
    let id: String
    let roomType: String
    let status: String
    let roomCode: String
    let name: String
    let gameName: String
    let hasPassword: Bool
    let ownerUsername: String
    let isOwner: Bool
    let isHost: Bool
    let isGuestViewer: Bool
    let myRole: String
    let myVirtualIp: String
    let isActiveOnThisDevice: Bool
    let aclRevision: Int
    let maxMembers: Int
    let hostSunshineHttpPort: Int
    let host: IOSCoopHostInfo?
    let exposedPorts: [IOSCoopPortRule]
    let members: [IOSCoopMemberInfo]

    var isCollab: Bool { roomType.lowercased() == "collab" }

    enum CodingKeys: String, CodingKey {
        case id
        case roomType = "room_type"
        case status
        case roomCode = "room_code"
        case name
        case gameName = "game_name"
        case hasPassword = "has_password"
        case ownerUsername = "owner_username"
        case isOwner = "is_owner"
        case isHost = "is_host"
        case isGuestViewer = "is_guest_viewer"
        case myRole = "my_role"
        case myVirtualIp = "my_virtual_ip"
        case isActiveOnThisDevice = "is_active_on_this_device"
        case aclRevision = "acl_revision"
        case maxMembers = "max_members"
        case hostSunshineHttpPort = "host_sunshine_http_port"
        case host
        case exposedPorts = "exposed_ports"
        case members
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        roomType = (try? c.decode(String.self, forKey: .roomType)) ?? "game"
        status = (try? c.decode(String.self, forKey: .status)) ?? "active"
        roomCode = try c.decode(String.self, forKey: .roomCode)
        name = (try? c.decode(String.self, forKey: .name)) ?? ""
        gameName = (try? c.decode(String.self, forKey: .gameName)) ?? ""
        hasPassword = (try? c.decode(Bool.self, forKey: .hasPassword)) ?? false
        ownerUsername = (try? c.decode(String.self, forKey: .ownerUsername)) ?? ""
        isOwner = (try? c.decode(Bool.self, forKey: .isOwner)) ?? false
        isHost = (try? c.decode(Bool.self, forKey: .isHost)) ?? false
        isGuestViewer = (try? c.decode(Bool.self, forKey: .isGuestViewer)) ?? false
        myRole = (try? c.decode(String.self, forKey: .myRole)) ?? "member"
        myVirtualIp = (try? c.decode(String.self, forKey: .myVirtualIp)) ?? ""
        isActiveOnThisDevice = (try? c.decode(Bool.self, forKey: .isActiveOnThisDevice)) ?? false
        aclRevision = (try? c.decode(Int.self, forKey: .aclRevision)) ?? 1
        maxMembers = (try? c.decode(Int.self, forKey: .maxMembers)) ?? 16
        hostSunshineHttpPort = (try? c.decode(Int.self, forKey: .hostSunshineHttpPort)) ?? 47989
        host = try? c.decodeIfPresent(IOSCoopHostInfo.self, forKey: .host)
        exposedPorts = (try? c.decode([IOSCoopPortRule].self, forKey: .exposedPorts)) ?? []
        members = (try? c.decode([IOSCoopMemberInfo].self, forKey: .members)) ?? []
    }
}

private struct IOSCoopRoomsListResp: Decodable {
    let rooms: [IOSCoopRoom]?
}
private struct IOSCoopRoomSingleResp: Decodable {
    let room: IOSCoopRoom?
    let guestToken: String?
    let error: String?
    enum CodingKeys: String, CodingKey {
        case room
        case guestToken = "guest_token"
        case error
    }
}
private struct IOSCollabInspectResp: Decodable {
    let inviteCode: String
    let inviterUsername: String
    let hostDeviceName: String
    let hostPlatform: String
    let status: String
    enum CodingKeys: String, CodingKey {
        case inviteCode = "invite_code"
        case inviterUsername = "inviter_username"
        case hostDeviceName = "host_device_name"
        case hostPlatform = "host_platform"
        case status
    }
}

private func parseIOSInvite(_ raw: String) -> (kind: String, code: String, server: String)? {
    let defaultSrv = "https://lockedflysher.duckdns.org:8443/nodedeck-api"
    let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !s.isEmpty else { return nil }
    if s.lowercased().hasPrefix("nodedeck://"), let comps = URLComponents(string: s) {
        let kind = (comps.host?.lowercased() == "collab") ? "collab" : "room"
        let code = (comps.queryItems?.first(where: { $0.name == "code" })?.value ?? "").uppercased()
        let srv = comps.queryItems?.first(where: { $0.name == "server" })?.value ?? defaultSrv
        if !code.isEmpty { return (kind, code, srv.trimmingCharacters(in: CharacterSet(charactersIn: "/"))) }
    }
    var code = ""
    var kind = "room"
    var srv = defaultSrv
    if let rx = try? NSRegularExpression(pattern: "\\[([^\\]]+)\\]") {
        let ns = s as NSString
        let parts = rx.matches(in: s, range: NSRange(location: 0, length: ns.length)).map { ns.substring(with: $0.range(at: 1)) }
        if parts.count >= 4, parts[0].caseInsensitiveCompare("nodedeck") == .orderedSame {
            code = parts[3].trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            if parts[2].contains("协作") || code.hasPrefix("C-") { kind = "collab" }
        }
    }
    for tok in s.components(separatedBy: .whitespacesAndNewlines) {
        let clean = tok.trimmingCharacters(in: CharacterSet(charactersIn: "()[]<>\"'"))
        if let r = clean.range(of: "/collab/") {
            srv = String(clean[..<r.lowerBound])
            if code.isEmpty { code = String(clean[r.upperBound...]).components(separatedBy: CharacterSet(charactersIn: "?#/")).first?.uppercased() ?? "" }
            kind = "collab"
            break
        } else if let r = clean.range(of: "/room/") {
            srv = String(clean[..<r.lowerBound])
            if code.isEmpty { code = String(clean[r.upperBound...]).components(separatedBy: CharacterSet(charactersIn: "?#/")).first?.uppercased() ?? "" }
            kind = "room"
            break
        }
    }
    if code.isEmpty {
        for marker in ["协作口令：", "协作口令:", "房间码：", "房间码:", "Code:", "code:"] {
            if let r = s.range(of: marker) {
                let after = s[r.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
                let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-"))
                var chars = ""
                for sc in after.unicodeScalars {
                    if allowed.contains(sc) { chars.unicodeScalars.append(sc) } else { break }
                }
                if chars.count >= 4 && chars.count <= 24 {
                    code = chars.uppercased()
                    if code.hasPrefix("C-") { kind = "collab" }
                    break
                }
            }
        }
    }
    if code.isEmpty {
        code = s.uppercased()
        if code.hasPrefix("C-") { kind = "collab" }
    }
    return code.count >= 4 ? (kind, code, srv) : nil
}

struct IOSCoopRoomsSheet: View {
    var isAssistOnly: Bool = false
    @EnvironmentObject var store: AppStore
    @Environment(\.dismiss) private var dismiss

    @State private var mode = 0 // 0=rooms, 2=create, 3=join (assist uses dedicated view)
    @State private var rooms: [IOSCoopRoom] = []
    @State private var guestRoom: IOSCoopRoom? = nil
    @State private var guestToken: String = UserDefaults.standard.string(forKey: "nodedeck.ios.guestToken") ?? ""
    @State private var guestServerUrl: String = UserDefaults.standard.string(forKey: "nodedeck.ios.guestServerUrl") ?? "https://lockedflysher.duckdns.org:8443/nodedeck-api"
    @State private var isLoading = false
    @State private var errorMsg: String?
    @State private var infoMsg: String?
    @State private var pendingDeleteRoom: IOSCoopRoom? = nil

    @State private var createName = ""
    @State private var createGame = "Minecraft"
    @State private var createPorts = "25565/tcp/Minecraft"
    @State private var createPassword = ""

    @State private var joinCode = ""
    @State private var joinPassword = ""
    @State private var joinGuestName = "访客"

    @State private var collabInput = ""
    @State private var collabGuestName = "协作者"
    @State private var collabInspect: IOSCollabInspectResp? = nil
    @State private var collabServerUrl = "https://lockedflysher.duckdns.org:8443/nodedeck-api"

    @State private var newPortText = ""
    @State private var newPortProto = "tcp"
    @State private var newPortLabel = ""

    @State private var editingProfile = false
    @State private var profileDisplayName = ""
    @State private var profileAvatar = ""
    private let badgePresets: [(code: String, symbol: String, color: Color)] = [
        ("sf:gamecontroller.fill:#1f6f78", "gamecontroller.fill", Color(red: 0.122, green: 0.435, blue: 0.471)),
        ("sf:bolt.fill:#0ea5e9", "bolt.fill", Color(red: 0.055, green: 0.647, blue: 0.914)),
        ("sf:flame.fill:#f59e0b", "flame.fill", Color(red: 0.961, green: 0.620, blue: 0.043)),
        ("sf:sparkles:#8b5cf6", "sparkles", Color(red: 0.545, green: 0.361, blue: 0.965)),
        ("sf:headphones:#10b981", "headphones", Color(red: 0.063, green: 0.725, blue: 0.506)),
        ("sf:cpu.fill:#ec4899", "cpu.fill", Color(red: 0.925, green: 0.282, blue: 0.600)),
        ("sf:paperplane.fill:#3b82f6", "paperplane.fill", Color(red: 0.231, green: 0.510, blue: 0.965)),
        ("sf:shield.fill:#14b8a6", "shield.fill", Color(red: 0.078, green: 0.722, blue: 0.651)),
    ]

    private let presets: [(String, String)] = [
        ("Minecraft", "25565/tcp/Minecraft"),
        ("Project Zomboid", "16261/udp/Zomboid Main, 16262/udp/Zomboid Direct"),
        ("Terraria", "7777/tcp/Terraria"),
        ("Palworld", "8211/udp/Palworld"),
        ("Stardew Valley", "24642/udp/Stardew"),
        ("Custom", "25565/tcp/Game"),
    ]

    private var visibleGameRooms: [IOSCoopRoom] {
        var list = rooms.filter { !$0.isCollab }
        if let g = guestRoom, !g.isCollab, !list.contains(where: { $0.id == g.id }) { list.append(g) }
        return list
    }

    private var activeCollabRoom: IOSCoopRoom? {
        if let r = rooms.first(where: { $0.isCollab && $0.status != "ended" }) { return r }
        if let g = guestRoom, g.isCollab, g.status != "ended" { return g }
        return nil
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    if !isAssistOnly {
                        Picker("", selection: $mode) {
                            Text(L("Rooms (\(visibleGameRooms.count))", "我的房间 (\(visibleGameRooms.count))")).tag(0)
                            Text(L("Create", "创建房间")).tag(2)
                            Text(L("Join", "加入房间")).tag(3)
                        }
                        .pickerStyle(.segmented)
                    }

                    if !store.account.isLoggedIn {
                        Label(
                            isAssistOnly
                                ? L("Guest mode ready: paste a friend's invite link or code to assist without an account.", "访客模式可用：无需账号即可通过邀请链接或协作口令协助他人。")
                                : L("Guest mode ready: join game rooms by code without an account; sign in to create rooms.", "访客模式可用：无需账号即可凭房间码加入好友房间；创建房间需先登录。"),
                            systemImage: "person.badge.plus"
                        )
                        .font(.caption)
                        .foregroundStyle(.orange)
                    }

                    Label(
                        isAssistOnly
                            ? L("Single-use isolated tunnel blocking SSH/SMB/File Shares. Control is revoked immediately on disconnect.", "安全隔离：临时协助屏蔽 SSH / SMB / 文件传输，断开后立即收回全部控制权。")
                            : L("Isolated 10.100.x.0/24 mesh with EasyTier ACL default-deny; only declared game ports open.", "安全隔离：独立 10.100.x.0/24 虚拟子网 + EasyTier ACL 默认拒绝入站，仅放行声明的游戏端口。"),
                        systemImage: "lock.shield.fill"
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }

                if !isAssistOnly && (store.account.isLoggedIn || !guestToken.isEmpty) {
                    Section {
                        HStack(spacing: 10) {
                            iosAvatarView(avatar: currentProfileAvatar, name: currentProfileName, size: 30)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(currentProfileName).font(.subheadline.weight(.semibold))
                                Text(L("Room Nickname & Avatar", "联机房间昵称与头像"))
                                    .font(.caption2).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button(editingProfile ? L("Done", "收起") : L("Edit", "修改")) {
                                if !editingProfile {
                                    profileDisplayName = currentProfileName
                                    profileAvatar = currentProfileAvatar
                                }
                                editingProfile.toggle()
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                        if editingProfile {
                            TextField(L("Nickname", "显示昵称"), text: $profileDisplayName)
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 8) {
                                    ForEach(badgePresets, id: \.code) { preset in
                                        Button {
                                            profileAvatar = preset.code
                                        } label: {
                                            Image(systemName: preset.symbol)
                                                .font(.system(size: 14, weight: .semibold))
                                                .foregroundStyle(preset.color)
                                                .frame(width: 30, height: 30)
                                                .background(preset.color.opacity(profileAvatar == preset.code ? 0.25 : 0.12), in: Circle())
                                                .overlay(Circle().stroke(profileAvatar == preset.code ? preset.color : .clear, lineWidth: 1.5))
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }
                            }
                            Button(L("Save Profile", "保存昵称与头像")) {
                                Task { await saveProfile() }
                            }
                            .disabled(isLoading)
                        }
                    }
                }

                if let err = errorMsg {
                    Section { Text(err).font(.caption).foregroundStyle(.red) }
                }
                if let info = infoMsg {
                    Section { Text(info).font(.caption).foregroundStyle(.green) }
                }

                if isAssistOnly {
                    collabSections
                } else if mode == 2 {
                    if !store.account.isLoggedIn {
                        Section {
                            Text(L("Creating a room requires signing in to a NodeDeck account.", "创建跨用户联机房间需先登录 NodeDeck 账号（好友可免账号加入）。"))
                                .font(.callout).foregroundStyle(.secondary)
                        }
                    } else {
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
                    }
                } else if mode == 3 {
                    Section(L(store.account.isLoggedIn ? "Join by Room Code" : "Join as Guest (No Account)", store.account.isLoggedIn ? "输入 6 位房间码加入" : "访客免账号加入联机房间")) {
                        TextField(L("Room Code or Link", "6 位房间码或房间链接"), text: $joinCode)
                            .font(.system(.body, design: .monospaced))
                            .textInputAutocapitalization(.characters)
                            .autocorrectionDisabled()
                        if !store.account.isLoggedIn {
                            TextField(L("Your Nickname", "你的显示昵称"), text: $joinGuestName)
                        }
                        SecureField(L("Password (if required)", "入房密码（如有）"), text: $joinPassword)
                        Button(L(store.account.isLoggedIn ? "Join Room" : "Join as Guest", store.account.isLoggedIn ? "加入房间" : "免账号加入房间")) {
                            Task { await doJoin() }
                        }
                        .disabled(joinCode.trimmingCharacters(in: .whitespaces).isEmpty || isLoading)
                    }
                } else if visibleGameRooms.isEmpty {
                    Section {
                        Text(L("No co-op rooms yet. Join with a friend's room code or switch to Collab.", "暂无联机房间，可点击上方「加入」免账号进入好友房间，或切到「协作」接受临时远程协助。"))
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                } else {
                    ForEach(visibleGameRooms) { rm in
                        roomSection(rm)
                    }
                }
            }
            .navigationTitle(isAssistOnly ? L("Remote Assistance", "临时远程协助") : L("Co-op Rooms", "跨用户联机房间"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(L("Refresh", "刷新")) { Task { await refresh() } }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button(L("Done", "完成")) { dismiss() }
                }
            }
            .task {
                consumeDeepLinkIfNeeded()
                await refresh()
            }
            .onChange(of: store.pendingDeepLinkURL) { _, _ in
                consumeDeepLinkIfNeeded()
            }
            .alert(
                L("Disband Co-op Room", "确认解散联机房间"),
                isPresented: Binding(
                    get: { pendingDeleteRoom != nil },
                    set: { if !$0 { pendingDeleteRoom = nil } }
                ),
                presenting: pendingDeleteRoom
            ) { rm in
                Button(L("Cancel", "取消"), role: .cancel) {
                    pendingDeleteRoom = nil
                }
                Button(L("Confirm Disband", "确认解散"), role: .destructive) {
                    let id = rm.id
                    pendingDeleteRoom = nil
                    Task { await callSimple(path: "/api/v1/rooms/\(id)", method: "DELETE") }
                }
            } message: { rm in
                Text(
                    L(
                        "Are you sure you want to disband room \"\(rm.name)\"? All members will disconnect immediately and the room code cannot be recovered.",
                        "确定要解散房间「\(rm.name)」吗？解散后所有成员将立即断开连接，房间与房间码将永久失效且不可恢复。"
                    )
                )
            }
        }
    }

    @ViewBuilder
    private var collabSections: some View {
        if let active = activeCollabRoom {
            Section(L("Active Assistance Session", "进行中的临时远程协助")) {
                Label("\(active.name.isEmpty ? active.roomCode : active.name) (\(active.roomCode))", systemImage: "link.circle.fill")
                    .font(.headline)
                Text(L("Host: \(active.ownerUsername) · Device: \(active.host?.deviceName ?? "-")", "发起人：\(active.ownerUsername) · 设备：\(active.host?.deviceName ?? "-")"))
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                Button(L("Disconnect & Revoke Control", "断开并收回控制权"), role: .destructive) {
                    Task { await doEndCollab(active.id) }
                }
            }
        }
        Section(L("Assist a Friend (No Account Needed)", "接受好友的远程协助邀请（免账号可用）")) {
            TextField(L("Paste friend's invite message, link, or C- code", "粘贴好友发来的邀请消息、链接或 C- 开头协作口令"), text: $collabInput)
                .font(.system(.caption, design: .monospaced))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            if !store.account.isLoggedIn {
                TextField(L("Your Name", "你的称呼"), text: $collabGuestName)
            }
            Button(L("Check Invite", "识别邀请")) {
                Task { await doInspectCollab() }
            }
            .disabled(collabInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isLoading)

            if let info = collabInspect {
                VStack(alignment: .leading, spacing: 4) {
                    Label("\(L("Host", "发起人")): \(info.inviterUsername) · \(info.hostDeviceName) (\(info.hostPlatform))", systemImage: "desktopcomputer")
                        .font(.subheadline.weight(.semibold))
                    Text("\(L("Code", "协作口令")): \(info.inviteCode) · \(info.status)")
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                }
                Button(L("Accept & Connect", "接受邀请并建立临时连接")) {
                    Task { await doAcceptCollab(info) }
                }
                .disabled(isLoading)
            }
        }
    }

    private func consumeDeepLinkIfNeeded() {
        guard let raw = store.pendingDeepLinkURL else { return }
        store.pendingDeepLinkURL = nil
        guard let parsed = parseIOSInvite(raw) else { return }
        if parsed.kind == "collab" {
            mode = 1
            collabInput = raw
            collabServerUrl = parsed.server
            Task { await doInspectCollab() }
        } else {
            mode = 3
            joinCode = parsed.code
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
                HStack(spacing: 8) {
                    iosAvatarView(avatar: h.avatar, name: h.effectiveDisplayName, size: 24)
                    VStack(alignment: .leading, spacing: 2) {
                        Label("\(L("Host", "房主")): \(h.effectiveDisplayName) · \(h.deviceName) (\(h.virtualIp))", systemImage: "crown.fill")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(AppTheme.accent)
                        Text(h.online ? L("Host Online", "房主在线") : L("Host Offline", "房主离线"))
                            .font(.caption2)
                            .foregroundStyle(h.online ? .green : .secondary)
                    }
                }
            }

            ForEach(Array(rm.exposedPorts.enumerated()), id: \.offset) { idx, p in
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Label("\(p.protocolName.uppercased()) :\(p.port) · \(p.label.isEmpty ? rm.gameName : p.label)", systemImage: "network")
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
                HStack(spacing: 8) {
                    iosAvatarView(avatar: m.avatar, name: m.effectiveDisplayName, size: 28)
                    Circle().fill(m.online ? Color.green : Color.secondary.opacity(0.4)).frame(width: 7, height: 7)
                    VStack(alignment: .leading, spacing: 1) {
                        HStack(spacing: 4) {
                            Text(m.effectiveDisplayName).font(.subheadline.weight(.medium))
                            if m.isGuest { Text(L("(Guest)", "(访客)")).font(.caption2).foregroundStyle(.orange) }
                            if m.role == "host" { Image(systemName: "crown.fill").font(.caption2).foregroundStyle(.orange) }
                            if m.isSelf { Text(L("(You)", "(本机)")).font(.caption2).foregroundStyle(.secondary) }
                        }
                        Text("\(m.deviceName) (\(m.platform)) · \(m.virtualIp)")
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if canManage && m.role != "host" && !m.isGuest {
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
                if rm.isGuestViewer {
                    Button(L("Leave Room", "断开并退出"), role: .destructive) {
                        Task { await doGuestLeave() }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                } else {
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
                        Button(L("Disband", "解散"), role: .destructive) {
                            pendingDeleteRoom = rm
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
            }
        }
    }

    private func apiReq(
        _ method: String,
        _ path: String,
        body: [String: Any]? = nil,
        serverOverride: String? = nil,
        useBearer: Bool = true,
        guestTok: String? = nil
    ) async throws -> Data {
        let baseRaw = serverOverride ?? (store.account.serverUrl.isEmpty ? "https://lockedflysher.duckdns.org:8443/nodedeck-api" : store.account.serverUrl)
        let base = baseRaw.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let url = URL(string: base + path) else { throw URLError(.badURL) }
        var r = URLRequest(url: url)
        r.httpMethod = method
        r.timeoutInterval = 15
        if useBearer && !store.account.token.isEmpty {
            r.setValue("Bearer \(store.account.token)", forHTTPHeaderField: "Authorization")
        }
        if let gt = guestTok, !gt.isEmpty {
            r.setValue(gt, forHTTPHeaderField: "X-NodeDeck-Guest-Token")
        }
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let body { r.httpBody = try JSONSerialization.data(withJSONObject: body) }
        let (data, resp) = try await URLSession.shared.data(for: r)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        if !(200..<300).contains(code) {
            let msg = (try? JSONDecoder().decode(IOSCoopRoomSingleResp.self, from: data).error) ?? "HTTP \(code)"
            throw NSError(domain: "CoopRoom", code: code, userInfo: [NSLocalizedDescriptionKey: "HTTP \(code): \(msg)"])
        }
        return data
    }

    private func saveGuestToken(_ tok: String, server: String) {
        guestToken = tok
        guestServerUrl = server
        UserDefaults.standard.set(tok, forKey: "nodedeck.ios.guestToken")
        UserDefaults.standard.set(server, forKey: "nodedeck.ios.guestServerUrl")
    }

    private func clearGuestToken() {
        guestToken = ""
        guestRoom = nil
        UserDefaults.standard.removeObject(forKey: "nodedeck.ios.guestToken")
    }

    private func refresh() async {
        isLoading = true; defer { isLoading = false }
        if !guestToken.isEmpty {
            do {
                let data = try await apiReq("GET", "/api/v1/guest/room", serverOverride: guestServerUrl, useBearer: false, guestTok: guestToken)
                let env = try JSONDecoder().decode(IOSCoopRoomSingleResp.self, from: data)
                if let rm = env.room, rm.status != "ended" {
                    guestRoom = rm
                } else {
                    clearGuestToken()
                }
            } catch {
                if error.localizedDescription.contains("401") || error.localizedDescription.contains("404") || error.localizedDescription.contains("410") {
                    clearGuestToken()
                }
            }
        }
        if store.account.isLoggedIn {
            do {
                let data = try await apiReq("GET", "/api/v1/rooms")
                rooms = (try JSONDecoder().decode(IOSCoopRoomsListResp.self, from: data)).rooms ?? []
                errorMsg = nil
            } catch { errorMsg = error.localizedDescription }
        } else {
            rooms = []
        }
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
        let parsed = parseIOSInvite(joinCode)
        let code = parsed?.code ?? joinCode.trimmingCharacters(in: .whitespaces).uppercased()
        do {
            if store.account.isLoggedIn {
                _ = try await apiReq("POST", "/api/v1/rooms/join", body: [
                    "room_code": code,
                    "password": joinPassword,
                    "activate": true,
                ])
            } else {
                let srv = parsed?.server ?? guestServerUrl
                let data = try await apiReq("POST", "/api/v1/rooms/guest-join", body: [
                    "room_code": code,
                    "password": joinPassword,
                    "guest_name": joinGuestName.trimmingCharacters(in: .whitespaces).isEmpty ? "访客" : joinGuestName,
                    "device_id": "guest-ios-\(UUID().uuidString.prefix(8))",
                    "device_name": UIDevice.current.name,
                    "platform": "ios",
                ], serverOverride: srv, useBearer: false)
                let env = try JSONDecoder().decode(IOSCoopRoomSingleResp.self, from: data)
                if let tok = env.guestToken, !tok.isEmpty {
                    saveGuestToken(tok, server: srv)
                }
            }
            joinCode = ""; joinPassword = ""; mode = 0
            infoMsg = L("Joined room!", "已加入联机房间！")
            await refresh()
        } catch { errorMsg = error.localizedDescription }
    }

    private func doGuestLeave() async {
        if !guestToken.isEmpty {
            _ = try? await apiReq("POST", "/api/v1/guest/room/leave", body: [:], serverOverride: guestServerUrl, useBearer: false, guestTok: guestToken)
        }
        clearGuestToken()
        infoMsg = L("Left room.", "已退出联机房间")
        await refresh()
    }

    private func doInspectCollab() async {
        guard let parsed = parseIOSInvite(collabInput) else {
            errorMsg = L("Invalid invite link or code", "无法解析邀请链接或邀请码")
            return
        }
        isLoading = true; defer { isLoading = false }
        do {
            let data = try await apiReq("GET", "/api/v1/collab/inspect/\(parsed.code)", serverOverride: parsed.server, useBearer: false)
            collabInspect = try JSONDecoder().decode(IOSCollabInspectResp.self, from: data)
            collabServerUrl = parsed.server
            errorMsg = nil
        } catch {
            collabInspect = nil
            errorMsg = error.localizedDescription
        }
    }

    private func doAcceptCollab(_ info: IOSCollabInspectResp) async {
        isLoading = true; defer { isLoading = false }
        do {
            let (certPEM, uniqueId) = try SunshineClient.shared.getClientIdentitySummary()
            let data = try await apiReq("POST", "/api/v1/collab/accept", body: [
                "invite_code": info.inviteCode,
                "guest_name": collabGuestName.trimmingCharacters(in: .whitespaces).isEmpty ? "协作者" : collabGuestName,
                "device_id": "collab-ios-\(uniqueId.prefix(8))",
                "device_name": UIDevice.current.name,
                "platform": "ios",
                "unique_id": uniqueId,
                "cert_pem": certPEM,
            ], serverOverride: collabServerUrl, useBearer: store.account.isLoggedIn)
            let env = try JSONDecoder().decode(IOSCoopRoomSingleResp.self, from: data)
            if let tok = env.guestToken, !tok.isEmpty {
                saveGuestToken(tok, server: collabServerUrl)
            }
            collabInspect = nil
            collabInput = ""
            infoMsg = L("Temporary collaboration accepted! Disconnect anytime to revoke control.", "临时远程协作已接入！断开后控制权将自动销毁。")
            await refresh()
        } catch { errorMsg = error.localizedDescription }
    }

    private func doEndCollab(_ roomId: String) async {
        if !guestToken.isEmpty {
            _ = try? await apiReq("POST", "/api/v1/collab/\(roomId)/end", body: [:], serverOverride: guestServerUrl, useBearer: false, guestTok: guestToken)
            clearGuestToken()
        }
        if store.account.isLoggedIn {
            _ = try? await apiReq("POST", "/api/v1/collab/\(roomId)/end", body: [:])
        }
        infoMsg = L("Collaboration ended & control revoked.", "已断开临时协作并销毁控制权限！")
        await refresh()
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
            var payload: [String: Any] = ["user_id": m.userId, "device_id": m.deviceId]
            if m.guestId > 0 { payload["guest_id"] = m.guestId }
            _ = try await apiReq("POST", "/api/v1/rooms/\(roomId)/kick", body: payload)
            infoMsg = L("Removed \(m.username) & rotated key", "已踢出 \(m.username) 并轮换房间密钥")
            await refresh()
        } catch { errorMsg = error.localizedDescription }
    }

    private var currentProfileName: String {
        if store.account.isLoggedIn {
            return store.account.effectiveDisplayName
        }
        return guestRoom?.members.first(where: { $0.isSelf })?.effectiveDisplayName ?? joinGuestName
    }

    private var currentProfileAvatar: String {
        if store.account.isLoggedIn {
            return store.account.avatar
        }
        return guestRoom?.members.first(where: { $0.isSelf })?.avatar ?? ""
    }

    @ViewBuilder
    private func iosAvatarView(avatar: String, name: String, size: CGFloat) -> some View {
        if avatar.hasPrefix("data:image/"),
           let comma = avatar.firstIndex(of: ","),
           let data = Data(base64Encoded: String(avatar[avatar.index(after: comma)...])),
           let uiImg = UIImage(data: data) {
            Image(uiImage: uiImg)
                .resizable()
                .scaledToFill()
                .frame(width: size, height: size)
                .clipShape(Circle())
        } else if avatar.hasPrefix("sf:") || avatar.hasPrefix("badge:") {
            let parts = avatar.split(separator: ":")
            let rawSym = parts.count > 1 ? String(parts[1]) : "person.fill"
            let match = badgePresets.first(where: { $0.symbol == rawSym || $0.code == avatar })
            let sym = match?.symbol ?? "gamecontroller.fill"
            let tint = match?.color ?? AppTheme.accent
            Circle()
                .fill(tint.opacity(0.16))
                .frame(width: size, height: size)
                .overlay(Image(systemName: sym).font(.system(size: size * 0.44, weight: .semibold)).foregroundStyle(tint))
        } else if !avatar.isEmpty {
            Circle()
                .fill(AppTheme.accent.opacity(0.16))
                .frame(width: size, height: size)
                .overlay(Text(avatar).font(.system(size: size * 0.54)))
        } else {
            let ch = String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(1)).uppercased()
            Circle()
                .fill(AppTheme.accent.opacity(0.18))
                .frame(width: size, height: size)
                .overlay(Text(ch.isEmpty ? "?" : ch).font(.system(size: size * 0.44, weight: .bold)).foregroundStyle(AppTheme.accent))
        }
    }

    private func saveProfile() async {
        let name = profileDisplayName.trimmingCharacters(in: .whitespacesAndNewlines)
        let avatar = profileAvatar.trimmingCharacters(in: .whitespacesAndNewlines)
        isLoading = true; errorMsg = nil
        defer { isLoading = false }
        do {
            if store.account.isLoggedIn {
                _ = try await apiReq("POST", "/api/v1/account/profile", body: ["display_name": name, "avatar": avatar])
                store.account.displayName = name
                store.account.avatar = avatar
            } else if !guestToken.isEmpty {
                _ = try await apiReq("POST", "/api/v1/guest/profile", body: ["display_name": name, "avatar": avatar], serverOverride: guestServerUrl, useBearer: false, guestTok: guestToken)
            }
            editingProfile = false
            infoMsg = L("Profile synced to all room members!", "昵称与头像已同步！")
            await refresh()
        } catch {
            errorMsg = error.localizedDescription
        }
    }

    private func callSimple(path: String, method: String) async {
        do {
            _ = try await apiReq(method, path, body: method == "POST" ? [:] : nil)
            await refresh()
        } catch { errorMsg = error.localizedDescription }
    }
}
