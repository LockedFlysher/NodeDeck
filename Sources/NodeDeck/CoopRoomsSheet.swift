import AppKit
import NodeDeckCore
import SwiftUI

struct CoopRoomsSheet: View {
    @EnvironmentObject private var store: HostMonitor
    @ObservedObject private var l10n = AppLocalization.shared
    @Environment(\.dismiss) private var dismiss

    enum Tab: String, CaseIterable {
        case rooms, create, join
    }

    @State private var tab: Tab = .rooms
    @State private var rooms: [CoopRoom] = []
    @State private var roomPeers: [MeshPeerTransport] = []
    @State private var isLoading = false
    @State private var errorMsg: String?
    @State private var infoMsg: String?

    // Create form
    @State private var createName = ""
    @State private var createGame = "Minecraft"
    @State private var createPortsText = "25565/tcp/Minecraft"
    @State private var createPassword = ""

    // Join form
    @State private var joinCode = ""
    @State private var joinPassword = ""

    // Add port inline per room
    @State private var addPortNumber = ""
    @State private var addPortProto = "tcp"
    @State private var addPortLabel = ""

    @State private var pollTask: Task<Void, Never>?

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()

            if !store.accountSession.isLoggedIn {
                notSignedInView
            } else {
                VStack(spacing: 10) {
                    toolbarRow
                    securityBanner
                    if let errorMsg {
                        Text(errorMsg)
                            .font(.caption)
                            .foregroundStyle(.red)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    if let infoMsg {
                        Text(infoMsg)
                            .font(.caption)
                            .foregroundStyle(.green)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    ScrollView {
                        VStack(spacing: 12) {
                            switch tab {
                            case .rooms: roomsListView
                            case .create: createFormView
                            case .join: joinFormView
                            }
                        }
                        .padding(.bottom, 8)
                    }
                }
                .padding(16)
            }
        }
        .frame(width: 720, height: 600)
        .onAppear {
            Task { await refreshRooms() }
            pollTask = Task {
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(4))
                    if tab == .rooms {
                        await refreshRooms(silent: true)
                    }
                }
            }
        }
        .onDisappear {
            pollTask?.cancel()
            pollTask = nil
        }
    }

    private var header: some View {
        HStack {
            HStack(spacing: 8) {
                Image(systemName: "gamecontroller.fill")
                    .foregroundStyle(AppTheme.accent)
                Text(l10n.t("跨用户安全联机房间（P2P 虚拟局域网）", "Cross-User Secure Co-op Rooms"))
                    .font(.headline)
            }
            Spacer()
            if isLoading {
                ProgressView().controlSize(.small)
            }
            Button(l10n.t("关闭", "Close")) { dismiss() }
                .buttonStyle(.bordered)
                .controlSize(.small)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private var notSignedInView: some View {
        VStack(spacing: 14) {
            Spacer()
            Image(systemName: "person.2.badge.key.fill")
                .font(.system(size: 36))
                .foregroundStyle(AppTheme.accent)
            Text(l10n.t("请先登录你的 NodeDeck 账号", "Sign in to your NodeDeck account"))
                .font(.title3.weight(.semibold))
            Text(l10n.t(
                "每位好友登录各自的独立账号后，通过 6 位房间码加入同一联机房间；无需共享个人账号，且房间强制启用 EasyTier ACL 仅放行声明的游戏端口。",
                "Each friend signs into their own account and joins via a 6-character Room Code — zero account sharing and strict EasyTier ACL port isolation."
            ))
            .font(.callout)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .frame(maxWidth: 460)
            Button(l10n.t("打开账号登录 / 注册", "Open Sign In / Register")) {
                dismiss()
                store.isShowingAccountSheet = true
            }
            .buttonStyle(.borderedProminent)
            .tint(AppTheme.accent)
            Spacer()
        }
        .padding(24)
    }

    private var toolbarRow: some View {
        HStack(spacing: 8) {
            Button(l10n.t("我的房间 (\(rooms.count))", "My Rooms (\(rooms.count))")) {
                tab = .rooms
                errorMsg = nil
            }
            .buttonStyle(.borderedProminent)
            .tint(tab == .rooms ? AppTheme.accent : .secondary.opacity(0.35))

            Button(l10n.t("+ 创建房间 (当房主)", "+ Create Room (Host)")) {
                tab = .create
                errorMsg = nil
            }
            .buttonStyle(.borderedProminent)
            .tint(tab == .create ? AppTheme.accent : .secondary.opacity(0.35))

            Button(l10n.t("房间码加入", "Join by Code")) {
                tab = .join
                errorMsg = nil
            }
            .buttonStyle(.borderedProminent)
            .tint(tab == .join ? AppTheme.accent : .secondary.opacity(0.35))

            Spacer()

            Button {
                Task { await refreshRooms() }
            } label: {
                Label(l10n.t("刷新", "Refresh"), systemImage: "arrow.clockwise")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
    }

    private var securityBanner: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "lock.shield.fill")
                .foregroundStyle(.green)
                .padding(.top, 2)
            Text(l10n.t(
                "安全隔离已启用：房间运行在独立 10.100.x.0/24 子网（与你 10.99.0.x 个人设备并行互不干扰）；EasyTier ACL 默认拒绝全部入站流量，房主仅放行下方声明的游戏端口，成员端零入站端口，SSH / SMB / RDP / 远程桌面 / 文件传输全部硬隔离；踢人自动轮换房间密钥。",
                "Zero-Trust Isolation Active: Rooms run on an isolated 10.100.x.0/24 mesh parallel to your 10.99.0.x personal devices. EasyTier ACL denies all inbound traffic by default except declared game ports on the Host; SSH/SMB/RDP/Remote Desktop/File Transfer are strictly blocked."
            ))
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.green.opacity(0.08)))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.green.opacity(0.3), lineWidth: 1))
    }

    @ViewBuilder
    private var roomsListView: some View {
        if rooms.isEmpty {
            VStack(spacing: 12) {
                Image(systemName: "gamecontroller")
                    .font(.system(size: 32))
                    .foregroundStyle(.secondary)
                Text(l10n.t("还没有加入任何联机房间", "No co-op rooms yet"))
                    .font(.headline)
                Text(l10n.t("创建一个房间邀请好友联机 MC / 僵尸毁灭工程，或输入好友的 6 位房间码直接开黑。", "Create a room to host Minecraft / Project Zomboid, or join with a friend's 6-char room code."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                HStack(spacing: 10) {
                    Button(l10n.t("+ 创建房间", "+ Create Room")) { tab = .create }
                        .buttonStyle(.borderedProminent)
                        .tint(AppTheme.accent)
                    Button(l10n.t("输入房间码加入", "Join by Code")) { tab = .join }
                        .buttonStyle(.bordered)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(32)
            .background(RoundedRectangle(cornerRadius: 12).fill(Color(nsColor: .controlBackgroundColor)))
        } else {
            ForEach(rooms) { rm in
                roomCard(rm)
            }
        }
    }

    private func roomCard(_ rm: CoopRoom) -> some View {
        let canManage = rm.isHost || rm.isOwner
        return VStack(alignment: .leading, spacing: 10) {
            // Top bar
            HStack(alignment: .center, spacing: 8) {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(rm.name).font(.headline)
                        Text(rm.gameName)
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(Capsule().fill(Color.secondary.opacity(0.15)))
                        if rm.hasPassword {
                            Image(systemName: "lock.fill").font(.caption2).foregroundStyle(.secondary)
                        }
                        Button {
                            copyText(rm.roomCode)
                        } label: {
                            HStack(spacing: 4) {
                                Text(l10n.t("房间码: \(rm.roomCode)", "Code: \(rm.roomCode)"))
                                    .font(.caption.monospaced().weight(.bold))
                                Image(systemName: "doc.on.doc").font(.caption2)
                            }
                            .padding(.horizontal, 7).padding(.vertical, 2)
                            .background(Capsule().fill(AppTheme.accent.opacity(0.14)))
                        }
                        .buttonStyle(.plain)
                    }
                    Text(l10n.t(
                        "我的房间 IP: \(rm.myVirtualIp) · 角色: \(rm.isHost ? "👑 房主 Host" : "成员 Member") · ACL v\(rm.aclRevision)",
                        "My Room IP: \(rm.myVirtualIp) · Role: \(rm.isHost ? "👑 Host" : "Member") · ACL v\(rm.aclRevision)"
                    ))
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                }
                Spacer()
                if rm.isActiveOnThisDevice {
                    Button(l10n.t("断开房间网络", "Disconnect")) {
                        Task { await performDeactivate(rm.id) }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                } else {
                    Button(l10n.t("接入房间联机", "Connect")) {
                        Task { await performActivate(rm.id) }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.green)
                    .controlSize(.small)
                }
                Button(l10n.t("退出", "Leave")) {
                    Task { await performLeave(rm.id) }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                if rm.isOwner {
                    Button(l10n.t("解散", "Delete"), role: .destructive) {
                        Task { await performDelete(rm.id) }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }

            // Host + Open Ports Box
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Text(l10n.t("👑 当前房主 (Host)：", "👑 Current Host:"))
                        .font(.callout.weight(.semibold))
                    if let h = rm.host {
                        Text("\(h.username) · \(h.deviceName)")
                            .font(.callout)
                        Text(h.virtualIp)
                            .font(.callout.monospaced().weight(.bold))
                            .foregroundStyle(AppTheme.accent)
                        Text(h.online ? l10n.t("在线", "Online") : l10n.t("离线", "Offline"))
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(h.online ? .green : .secondary)
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(Capsule().fill((h.online ? Color.green : Color.secondary).opacity(0.15)))
                    }
                }

                Text(l10n.t("🔌 开放的联机端口（已写入 EasyTier ACL 白名单）", "🔌 Open Game Ports (EasyTier ACL Whitelisted)"))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)

                if rm.exposedPorts.isEmpty {
                    Text(l10n.t("尚未开放任何游戏端口（入站全部拦截）", "No open ports declared (all inbound denied)"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(Array(rm.exposedPorts.enumerated()), id: \.offset) { idx, p in
                        portRow(rm, idx: idx, p: p, canManage: canManage)
                    }
                }

                if canManage {
                    HStack(spacing: 6) {
                        TextField(l10n.t("端口 (如 25565)", "Port"), text: $addPortNumber)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 110)
                        Picker("", selection: $addPortProto) {
                            Text("TCP").tag("tcp")
                            Text("UDP").tag("udp")
                            Text("TCP+UDP").tag("both")
                        }
                        .labelsHidden()
                        .frame(width: 96)
                        TextField(l10n.t("备注 (如 MC/语音)", "Label"), text: $addPortLabel)
                            .textFieldStyle(.roundedBorder)
                        Button(l10n.t("+ 开放端口", "+ Add Port")) {
                            Task { await performAddPort(rm) }
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(AppTheme.accent)
                        .controlSize(.small)
                    }
                    .padding(.top, 4)
                }
            }
            .padding(10)
            .background(RoundedRectangle(cornerRadius: 10).fill(AppTheme.accent.opacity(0.06)))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(AppTheme.accent.opacity(0.22), lineWidth: 1))

            // Members Roster
            roomMembersSection(rm, canManage: canManage)
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color(nsColor: .controlBackgroundColor)))
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke(rm.isActiveOnThisDevice ? Color.green.opacity(0.55) : AppTheme.subtleBorder, lineWidth: 1)
        )
    }

    private func roomMembersSection(_ rm: CoopRoom, canManage: Bool) -> some View {
        let countTitle = l10n.t(
            "👥 房间成员 (\(rm.members.count)/\(rm.maxMembers))",
            "👥 Room Members (\(rm.members.count)/\(rm.maxMembers))"
        )
        return VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(countTitle)
                    .font(.caption.weight(.semibold))
                Spacer()
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(Color.secondary.opacity(0.08))

            ForEach(rm.members) { m in
                Divider()
                roomMemberRow(rm, member: m, canManage: canManage)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(AppTheme.subtleBorder, lineWidth: 1))
    }

    private func roomMemberRow(_ rm: CoopRoom, member m: CoopRoomMemberInfo, canManage: Bool) -> some View {
        let tp = roomPeers.first(where: {
            (!$0.ipv4.isEmpty && $0.ipv4 == m.virtualIp)
            || $0.hostname.caseInsensitiveCompare(m.deviceName) == .orderedSame
        })
        return HStack(spacing: 8) {
            Circle()
                .fill(m.online ? Color.green : Color.secondary.opacity(0.4))
                .frame(width: 7, height: 7)
            Text(m.username).font(.callout.weight(.semibold))
            Text("· \(m.deviceName) (\(m.platform))")
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(m.virtualIp)
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
            if m.role == "host" {
                Text(l10n.t("👑 房主", "👑 Host"))
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.orange)
                    .padding(.horizontal, 6).padding(.vertical, 1)
                    .background(Capsule().fill(Color.orange.opacity(0.16)))
            }
            if m.isSelf {
                Text(l10n.t("本机", "You"))
                    .font(.caption2)
                    .padding(.horizontal, 5).padding(.vertical, 1)
                    .background(Capsule().fill(Color.secondary.opacity(0.15)))
            } else if let tp {
                Text(tp.detailedBadge)
                    .font(.caption2.monospaced())
                    .foregroundStyle(tp.isP2P ? .green : .secondary)
                    .padding(.horizontal, 6).padding(.vertical, 1)
                    .background(Capsule().fill((tp.isP2P ? Color.green : Color.secondary).opacity(0.14)))
            }
            Spacer()
            if canManage && m.role != "host" {
                Button(l10n.t("设为房主", "Make Host")) {
                    Task { await performTransferHost(rm.id, member: m) }
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
            }
            if canManage && !m.isSelf {
                Button(l10n.t("踢出", "Kick"), role: .destructive) {
                    Task { await performKick(rm.id, member: m) }
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 7)
    }

    private var createFormView: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(l10n.t("创建新的跨用户联机房间", "Create a New Co-op Room"))
                .font(.headline)
            VStack(alignment: .leading, spacing: 4) {
                Text(l10n.t("房间名称", "Room Name")).font(.caption).foregroundStyle(.secondary)
                TextField(l10n.t("例如：周末 MC 整合包 / 僵尸毁灭工程开黑", "e.g. Weekend Minecraft Co-op"), text: $createName)
                    .textFieldStyle(.roundedBorder)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(l10n.t("游戏预设（自动填充常用联机端口）", "Game Preset")).font(.caption).foregroundStyle(.secondary)
                Picker("", selection: $createGame) {
                    ForEach(CoopRoomClient.gamePresets, id: \.name) { preset in
                        Text(preset.name).tag(preset.name)
                    }
                }
                .labelsHidden()
                .onChange(of: createGame) { _, newVal in
                    if let preset = CoopRoomClient.gamePresets.first(where: { $0.name == newVal }) {
                        createPortsText = preset.ports.map { "\($0.port)/\($0.protocolName)/\($0.label)" }.joined(separator: ", ")
                    }
                }
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(l10n.t("开放给房间的端口（格式：端口/协议/备注，多个用逗号分隔；禁止 22/445/3389/47989/48025）", "Open Ports (port/proto/label, comma-separated)"))
                    .font(.caption).foregroundStyle(.secondary)
                TextField("25565/tcp/Minecraft", text: $createPortsText)
                    .textFieldStyle(.roundedBorder)
                    .font(.body.monospaced())
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(l10n.t("入房密码（可选，留空凭房间码直接加入）", "Room Password (optional)")).font(.caption).foregroundStyle(.secondary)
                SecureField(l10n.t("可选密码", "Optional password"), text: $createPassword)
                    .textFieldStyle(.roundedBorder)
            }
            HStack {
                Spacer()
                Button(l10n.t("取消", "Cancel")) { tab = .rooms }.buttonStyle(.bordered)
                Button(l10n.t("创建并成为房主", "Create & Become Host")) {
                    Task { await performCreate() }
                }
                .buttonStyle(.borderedProminent)
                .tint(AppTheme.accent)
                .disabled(createName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .padding(.top, 6)
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color(nsColor: .controlBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(AppTheme.subtleBorder, lineWidth: 1))
    }

    private var joinFormView: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(l10n.t("输入好友分享的房间码加入", "Join Friend's Co-op Room"))
                .font(.headline)
            VStack(alignment: .leading, spacing: 4) {
                Text(l10n.t("6 位房间码", "6-Character Room Code")).font(.caption).foregroundStyle(.secondary)
                TextField("K7M9P2", text: $joinCode)
                    .textFieldStyle(.roundedBorder)
                    .font(.title3.monospaced())
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(l10n.t("入房密码（如有）", "Room Password (if required)")).font(.caption).foregroundStyle(.secondary)
                SecureField(l10n.t("无密码请留空", "Leave blank if none"), text: $joinPassword)
                    .textFieldStyle(.roundedBorder)
            }
            HStack {
                Spacer()
                Button(l10n.t("取消", "Cancel")) { tab = .rooms }.buttonStyle(.bordered)
                Button(l10n.t("加入并接入联机网络", "Join & Connect")) {
                    Task { await performJoin() }
                }
                .buttonStyle(.borderedProminent)
                .tint(AppTheme.accent)
                .disabled(joinCode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .padding(.top, 6)
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color(nsColor: .controlBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(AppTheme.subtleBorder, lineWidth: 1))
    }

    // MARK: - Actions

    private func portRow(_ rm: CoopRoom, idx: Int, p: CoopRoomPortRule, canManage: Bool) -> some View {
        let protoTag = "\(p.protocolName.uppercased()) :\(p.port)"
        let titleText = p.label.isEmpty ? rm.gameName : p.label
        return HStack(spacing: 8) {
            Text(protoTag)
                .font(.caption.monospaced().weight(.semibold))
                .foregroundStyle(.green)
                .padding(.horizontal, 7).padding(.vertical, 2)
                .background(Capsule().fill(Color.green.opacity(0.14)))
            Text(titleText)
                .font(.callout.weight(.medium))
            if !p.connectAddress.isEmpty {
                Text(p.connectAddress)
                    .font(.callout.monospaced().weight(.semibold))
                    .foregroundStyle(AppTheme.accent)
            }
            Spacer()
            if !p.connectAddress.isEmpty {
                Button(l10n.t("复制地址", "Copy")) {
                    copyText(p.connectAddress)
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
            }
            if canManage {
                Button {
                    Task { await performRemovePort(rm, index: idx) }
                } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.red.opacity(0.8))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 8).padding(.vertical, 5)
        .background(RoundedRectangle(cornerRadius: 7).fill(Color(nsColor: .windowBackgroundColor).opacity(0.6)))
    }

    private func creds() -> (String, String)? {
        let s = store.accountSession
        guard !s.token.isEmpty else { return nil }
        return (s.serverUrl, s.token)
    }

    private func parsePorts(_ raw: String) -> [CoopRoomPortRule] {
        raw.split(separator: ",").compactMap { seg in
            let parts = seg.split(separator: "/", omittingEmptySubsequences: false).map {
                String($0).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            guard let p = Int(parts.first ?? ""), (1...65535).contains(p) else { return nil }
            let proto = parts.count > 1 && !parts[1].isEmpty ? parts[1].lowercased() : "tcp"
            let lbl = parts.count > 2 ? parts[2] : ""
            return CoopRoomPortRule(port: p, protocolName: proto, label: lbl)
        }
    }

    private func copyText(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        infoMsg = l10n.t("已复制：\(text)", "Copied: \(text)")
    }

    private func refreshRooms(silent: Bool = false) async {
        guard let (url, tok) = creds() else { return }
        if !silent { isLoading = true }
        defer { if !silent { isLoading = false } }
        do {
            let list = try await CoopRoomClient.listRooms(serverURL: url, token: tok)
            let peers = await Task.detached { CoopRoomClient.fetchLiveRoomPeerTransports() }.value
            rooms = list
            roomPeers = peers
            store.activeCoopRoomName = list.first(where: { $0.isActiveOnThisDevice })?.name
            if !silent { errorMsg = nil }
        } catch {
            if !silent { errorMsg = error.localizedDescription }
        }
    }

    private func performCreate() async {
        guard let (url, tok) = creds() else { return }
        isLoading = true; errorMsg = nil
        defer { isLoading = false }
        do {
            _ = try await CoopRoomClient.createRoom(
                serverURL: url, token: tok,
                name: createName.trimmingCharacters(in: .whitespacesAndNewlines),
                gameName: createGame,
                password: createPassword,
                exposedPorts: parsePorts(createPortsText)
            )
            createName = ""; createPassword = ""
            tab = .rooms
            infoMsg = l10n.t("联机房间已创建，安全隧道将在数秒内自动接入！", "Room created! Secure tunnel activating.")
            await refreshRooms()
        } catch {
            errorMsg = error.localizedDescription
        }
    }

    private func performJoin() async {
        guard let (url, tok) = creds() else { return }
        isLoading = true; errorMsg = nil
        defer { isLoading = false }
        do {
            _ = try await CoopRoomClient.joinRoom(serverURL: url, token: tok, roomCode: joinCode, password: joinPassword)
            joinCode = ""; joinPassword = ""
            tab = .rooms
            infoMsg = l10n.t("已加入房间，安全联机隧道正在接入！", "Joined room! Connecting secure tunnel.")
            await refreshRooms()
        } catch {
            errorMsg = error.localizedDescription
        }
    }

    private func performActivate(_ id: String) async {
        guard let (url, tok) = creds() else { return }
        do { _ = try await CoopRoomClient.activateRoom(serverURL: url, token: tok, roomId: id); await refreshRooms() }
        catch { errorMsg = error.localizedDescription }
    }

    private func performDeactivate(_ id: String) async {
        guard let (url, tok) = creds() else { return }
        do { _ = try await CoopRoomClient.deactivateRoom(serverURL: url, token: tok, roomId: id); await refreshRooms() }
        catch { errorMsg = error.localizedDescription }
    }

    private func performAddPort(_ rm: CoopRoom) async {
        guard let (url, tok) = creds(),
              let p = Int(addPortNumber.trimmingCharacters(in: .whitespacesAndNewlines)),
              (1...65535).contains(p) else { return }
        let next = rm.exposedPorts + [CoopRoomPortRule(port: p, protocolName: addPortProto, label: addPortLabel.trimmingCharacters(in: .whitespacesAndNewlines))]
        do {
            _ = try await CoopRoomClient.updatePorts(serverURL: url, token: tok, roomId: rm.id, exposedPorts: next)
            addPortNumber = ""; addPortLabel = ""
            infoMsg = l10n.t("已更新开放端口，EasyTier ACL 将自动同步", "Open ports updated; EasyTier ACL syncing.")
            await refreshRooms()
        } catch {
            errorMsg = error.localizedDescription
        }
    }

    private func performRemovePort(_ rm: CoopRoom, index: Int) async {
        guard let (url, tok) = creds() else { return }
        var next = rm.exposedPorts
        guard next.indices.contains(index) else { return }
        next.remove(at: index)
        do {
            _ = try await CoopRoomClient.updatePorts(serverURL: url, token: tok, roomId: rm.id, exposedPorts: next)
            await refreshRooms()
        } catch {
            errorMsg = error.localizedDescription
        }
    }

    private func performTransferHost(_ roomId: String, member: CoopRoomMemberInfo) async {
        guard let (url, tok) = creds() else { return }
        do {
            _ = try await CoopRoomClient.transferHost(serverURL: url, token: tok, roomId: roomId, userId: member.userId, deviceId: member.deviceId)
            infoMsg = l10n.t("已将房主移交给 \(member.username)", "Transferred Host to \(member.username)")
            await refreshRooms()
        } catch {
            errorMsg = error.localizedDescription
        }
    }

    private func performKick(_ roomId: String, member: CoopRoomMemberInfo) async {
        guard let (url, tok) = creds() else { return }
        do {
            _ = try await CoopRoomClient.kickMember(serverURL: url, token: tok, roomId: roomId, userId: member.userId, deviceId: member.deviceId)
            infoMsg = l10n.t("已移出 \(member.username) 并轮换房间加密密钥", "Removed \(member.username) and rotated room key")
            await refreshRooms()
        } catch {
            errorMsg = error.localizedDescription
        }
    }

    private func performLeave(_ id: String) async {
        guard let (url, tok) = creds() else { return }
        do { try await CoopRoomClient.leaveRoom(serverURL: url, token: tok, roomId: id); await refreshRooms() }
        catch { errorMsg = error.localizedDescription }
    }

    private func performDelete(_ id: String) async {
        guard let (url, tok) = creds() else { return }
        do { try await CoopRoomClient.deleteRoom(serverURL: url, token: tok, roomId: id); await refreshRooms() }
        catch { errorMsg = error.localizedDescription }
    }
}
