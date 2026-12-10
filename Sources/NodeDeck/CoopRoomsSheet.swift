import AppKit
import CoreAudio
import NodeDeckCore
import SwiftUI
import UniformTypeIdentifiers

struct CoopRoomsSheet: View {
    @EnvironmentObject private var store: HostMonitor
    @ObservedObject private var l10n = AppLocalization.shared
    @ObservedObject private var voice = RoomVoiceManager.shared
    @Environment(\.dismiss) private var dismiss

    private static let emojiPresets = ["🎮", "🕹️", "🐱", "🦊", "🐼", "🚀", "⚡", "🔥", "🌟", "👾", "🤖", "🎧"]

    enum Tab: String, CaseIterable {
        case rooms, collab, create, join
    }

    @State private var tab: Tab = .rooms
    @State private var rooms: [CoopRoom] = []
    @State private var guestRoom: CoopRoom?
    @State private var roomPeers: [MeshPeerTransport] = []
    @State private var isLoading = false
    @State private var errorMsg: String?
    @State private var infoMsg: String?

    // Profile editor (nickname & avatar)
    @State private var isEditingProfile = false
    @State private var editDisplayName = ""
    @State private var editAvatar = ""
    @State private var isSavingProfile = false

    // Create form
    @State private var createName = ""
    @State private var createGame = "Minecraft"
    @State private var createPortsText = "25565/tcp/Minecraft"
    @State private var createPassword = ""

    // Join form (account or guest)
    @State private var joinCode = ""
    @State private var joinPassword = ""
    @State private var joinGuestName = "访客"

    // Collab form
    @State private var collabNote = ""
    @State private var collabShareText = ""
    @State private var collabInviteInput = ""
    @State private var collabGuestName = "协作者"
    @State private var collabInspectInfo: CollabInspectResponse?
    @State private var collabInspectServerUrl = CoopRoomClient.defaultControlPlaneURL

    // Add port inline per room
    @State private var addPortNumber = ""
    @State private var addPortProto = "tcp"
    @State private var addPortLabel = ""

    @State private var pollTask: Task<Void, Never>?

    private var visibleGameRooms: [CoopRoom] {
        var list = rooms.filter { !$0.isCollab }
        if let g = guestRoom, !g.isCollab, !list.contains(where: { $0.id == g.id }) {
            list.append(g)
        }
        return list
    }

    private var activeCollabRoom: CoopRoom? {
        if let own = rooms.first(where: { $0.isCollab && $0.status != "ended" }) {
            return own
        }
        if let g = guestRoom, g.isCollab, g.status != "ended" {
            return g
        }
        return nil
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()

            VStack(spacing: 10) {
                toolbarRow
                profileCompactBar
                if isEditingProfile {
                    profileEditorCard
                }
                if !store.accountSession.isLoggedIn {
                    guestModeBanner
                }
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
                        case .collab: collabView
                        case .create: createFormView
                        case .join: joinFormView
                        }
                    }
                    .padding(.bottom, 8)
                }
            }
            .padding(16)
        }
        .frame(width: 740, height: 640)
        .onAppear {
            voice.refreshMicrophones()
            syncProfileFieldsFromCurrent()
            consumePendingDeepLinkIfNeeded()
            Task { await refreshRooms() }
            pollTask = Task {
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(4))
                    if tab == .rooms || tab == .collab {
                        await refreshRooms(silent: true)
                    }
                }
            }
        }
        .onChange(of: store.pendingDeepLinkInvite) { _, _ in
            consumePendingDeepLinkIfNeeded()
        }
        .onDisappear {
            pollTask?.cancel()
            pollTask = nil
        }
    }

    private func consumePendingDeepLinkIfNeeded() {
        guard let inv = store.pendingDeepLinkInvite else { return }
        store.pendingDeepLinkInvite = nil
        if inv.kind == "collab" {
            tab = .collab
            collabInviteInput = inv.code
            collabInspectServerUrl = inv.serverUrl
            Task { await performInspectCollab(rawOverride: inv.code, serverOverride: inv.serverUrl) }
        } else {
            tab = .join
            joinCode = inv.code
        }
    }

    private var header: some View {
        HStack {
            HStack(spacing: 8) {
                Image(systemName: "gamecontroller.fill")
                    .foregroundStyle(AppTheme.accent)
                Text(l10n.t("跨用户安全联机 & 临时远程协作", "Cross-User Co-op Rooms & Remote Collab"))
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

    private var currentSelfDisplayName: String {
        if store.accountSession.isLoggedIn {
            return store.accountSession.effectiveDisplayName
        }
        if let selfM = guestRoom?.members.first(where: { $0.isSelf }) {
            return selfM.effectiveDisplayName
        }
        return joinGuestName.isEmpty ? "访客" : joinGuestName
    }

    private var currentSelfAvatar: String {
        if store.accountSession.isLoggedIn {
            return store.accountSession.avatar
        }
        if let selfM = guestRoom?.members.first(where: { $0.isSelf }) {
            return selfM.avatar
        }
        return ""
    }

    private var canEditCurrentProfile: Bool {
        store.accountSession.isLoggedIn || CoopRoomClient.loadGuestRoomSession() != nil
    }

    private var profileCompactBar: some View {
        HStack(spacing: 10) {
            memberAvatarView(avatar: currentSelfAvatar, name: currentSelfDisplayName, size: 28, speaking: voice.isJoined && voice.localSpeaking)
            VStack(alignment: .leading, spacing: 1) {
                Text(currentSelfDisplayName)
                    .font(.callout.weight(.semibold))
                Text(store.accountSession.isLoggedIn
                    ? l10n.t("房间昵称与头像（全房间成员可见）", "Room Profile (visible to all room members)")
                    : l10n.t("访客资料（加入房间后可修改昵称与头像）", "Guest Profile (editable once in a room)"))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if canEditCurrentProfile {
                Button(isEditingProfile ? l10n.t("收起编辑", "Done") : l10n.t("✏️ 修改昵称 / 头像", "✏️ Edit Profile")) {
                    if !isEditingProfile {
                        syncProfileFieldsFromCurrent()
                    }
                    isEditingProfile.toggle()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 7)
        .background(RoundedRectangle(cornerRadius: 9).fill(Color(nsColor: .controlBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 9).stroke(AppTheme.subtleBorder, lineWidth: 1))
    }

    private var profileEditorCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                memberAvatarView(avatar: editAvatar, name: editDisplayName.isEmpty ? currentSelfDisplayName : editDisplayName, size: 42, speaking: false)
                VStack(alignment: .leading, spacing: 4) {
                    Text(l10n.t("昵称（房间内显示）", "Display Nickname")).font(.caption2).foregroundStyle(.secondary)
                    TextField(l10n.t("输入你的联机昵称", "Enter nickname"), text: $editDisplayName)
                        .textFieldStyle(.roundedBorder)
                        .frame(maxWidth: 240)
                }
                Spacer()
                Button(l10n.t("🖼️ 上传图片头像", "🖼️ Upload Photo")) {
                    pickAvatarImageFile()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                if !editAvatar.isEmpty {
                    Button(l10n.t("清除", "Clear")) {
                        editAvatar = ""
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                Button(isSavingProfile ? l10n.t("保存中…", "Saving…") : l10n.t("保存资料", "Save")) {
                    Task { await saveCurrentProfile() }
                }
                .buttonStyle(.borderedProminent)
                .tint(AppTheme.accent)
                .controlSize(.small)
                .disabled(isSavingProfile)
            }
            HStack(spacing: 6) {
                Text(l10n.t("快捷头像：", "Presets:")).font(.caption2).foregroundStyle(.secondary)
                ForEach(Self.emojiPresets, id: \.self) { emoji in
                    Button {
                        editAvatar = emoji
                    } label: {
                        Text(emoji)
                            .font(.system(size: 16))
                            .frame(width: 26, height: 26)
                            .background(
                                Circle().fill(editAvatar == emoji ? AppTheme.accent.opacity(0.22) : Color.secondary.opacity(0.1))
                            )
                            .overlay(
                                Circle().stroke(editAvatar == emoji ? AppTheme.accent : Color.clear, lineWidth: 1.5)
                            )
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10).fill(AppTheme.accent.opacity(0.06)))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(AppTheme.accent.opacity(0.3), lineWidth: 1))
    }

    @ViewBuilder
    private func memberAvatarView(avatar: String, name: String, size: CGFloat, speaking: Bool) -> some View {
        ZStack {
            if avatar.hasPrefix("data:image/"), let img = decodeBase64Image(avatar) {
                Image(nsImage: img)
                    .resizable()
                    .scaledToFill()
                    .frame(width: size, height: size)
                    .clipShape(Circle())
            } else if !avatar.isEmpty {
                Circle()
                    .fill(AppTheme.accent.opacity(0.14))
                    .frame(width: size, height: size)
                    .overlay(Text(avatar).font(.system(size: size * 0.54)))
            } else {
                let initial = String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(1)).uppercased()
                Circle()
                    .fill(AppTheme.accent.opacity(0.18))
                    .frame(width: size, height: size)
                    .overlay(
                        Text(initial.isEmpty ? "?" : initial)
                            .font(.system(size: size * 0.44, weight: .bold))
                            .foregroundStyle(AppTheme.accent)
                    )
            }
        }
        .overlay(
            Circle()
                .stroke(speaking ? Color.green : Color.clear, lineWidth: speaking ? 2.5 : 0)
        )
        .shadow(color: speaking ? Color.green.opacity(0.55) : .clear, radius: speaking ? 5 : 0)
    }

    private func decodeBase64Image(_ dataURL: String) -> NSImage? {
        guard let comma = dataURL.firstIndex(of: ",") else { return nil }
        let b64 = String(dataURL[dataURL.index(after: comma)...])
        guard let data = Data(base64Encoded: b64) else { return nil }
        return NSImage(data: data)
    }

    private func roomVoiceBar(_ rm: CoopRoom) -> some View {
        let isThisRoomJoined = voice.isJoined && (voice.activeRoomId.isEmpty || voice.activeRoomId == rm.id)
        let otherPeerIPs = rm.members
            .filter { !$0.isSelf && !$0.virtualIp.isEmpty }
            .map(\.virtualIp)
        let speakingNames: [String] = rm.members.compactMap { m in
            let sp = m.isSelf
                ? (isThisRoomJoined && voice.localSpeaking)
                : voice.speakingMemberIPs.contains(m.virtualIp)
            return sp ? m.effectiveDisplayName : nil
        }

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: isThisRoomJoined ? (voice.isMuted ? "mic.slash.fill" : "mic.fill") : "waveform")
                    .foregroundStyle(isThisRoomJoined ? (voice.isMuted ? .orange : .green) : AppTheme.accent)
                Text(l10n.t("🎙️ 房间加密 P2P 语音 (UDP 28445)", "🎙️ Encrypted Room P2P Voice (UDP 28445)"))
                    .font(.caption.weight(.semibold))
                if !speakingNames.isEmpty {
                    Text(l10n.t("正在发言：\(speakingNames.joined(separator: "、"))", "Speaking: \(speakingNames.joined(separator: ", "))"))
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.green)
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Capsule().fill(Color.green.opacity(0.15)))
                }
                Spacer()
                if isThisRoomJoined {
                    Button {
                        voice.isMuted.toggle()
                        voice.syncLiveSettings()
                    } label: {
                        Label(
                            voice.isMuted ? l10n.t("取消静音", "Unmute") : l10n.t("静音", "Mute"),
                            systemImage: voice.isMuted ? "mic.slash" : "mic"
                        )
                    }
                    .buttonStyle(.bordered)
                    .tint(voice.isMuted ? .orange : .green)
                    .controlSize(.small)

                    Button(l10n.t("退出语音", "Leave Voice"), role: .destructive) {
                        voice.leaveVoice()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                } else {
                    Button(l10n.t("🎙️ 加入房间语音", "🎙️ Join Voice")) {
                        voice.joinVoice(roomId: rm.id, peerIPs: otherPeerIPs, selfName: currentSelfDisplayName)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.green)
                    .controlSize(.small)
                }
            }

            HStack(spacing: 8) {
                Text(l10n.t("麦克风：", "Mic:")).font(.caption2).foregroundStyle(.secondary)
                Picker("", selection: $voice.selectedMicID) {
                    if voice.availableMics.isEmpty {
                        Text(l10n.t("未检测到麦克风", "No microphone found")).tag(AudioDeviceID(0))
                    } else {
                        ForEach(voice.availableMics) { mic in
                            Text(mic.name).tag(mic.id)
                        }
                    }
                }
                .labelsHidden()
                .frame(maxWidth: 230)

                Button {
                    voice.refreshMicrophones()
                } label: {
                    Image(systemName: "arrow.clockwise").font(.caption)
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .help(l10n.t("刷新系统麦克风列表", "Refresh microphone devices"))

                if isThisRoomJoined {
                    // Live mic volume meter
                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Capsule().fill(Color.secondary.opacity(0.18))
                            Capsule()
                                .fill(voice.localSpeaking ? Color.green : AppTheme.accent.opacity(0.75))
                                .frame(width: max(4, geo.size.width * CGFloat(voice.localLevel)))
                        }
                    }
                    .frame(width: 70, height: 6)

                    Text(l10n.t("灵敏度", "VAD")).font(.caption2).foregroundStyle(.secondary)
                    Slider(value: $voice.vadThreshold, in: 0.005...0.12)
                        .frame(width: 80)
                        .onChange(of: voice.vadThreshold) { _, _ in
                            voice.syncLiveSettings()
                        }
                }
            }

            if let err = voice.lastError {
                Text(err).font(.caption2).foregroundStyle(.red)
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10).fill(isThisRoomJoined ? Color.green.opacity(0.07) : Color.secondary.opacity(0.06)))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(isThisRoomJoined ? Color.green.opacity(0.4) : AppTheme.subtleBorder, lineWidth: 1))
    }

    private var guestModeBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "person.badge.plus").foregroundStyle(.orange)
            Text(l10n.t(
                "访客模式可用：无需账号即可凭房间码加入游戏房间，或打开协作邀请链接发起临时远控！创建房间 / 发起协作需登录账号。",
                "Guest Mode Ready: Join Co-op Rooms or accept Collab Invites without an account! Sign in to host."
            ))
            .font(.caption)
            Spacer()
            Button(l10n.t("登录账号", "Sign In")) {
                dismiss()
                store.isShowingAccountSheet = true
            }
            .buttonStyle(.bordered)
            .controlSize(.mini)
        }
        .padding(9)
        .background(RoundedRectangle(cornerRadius: 9).fill(Color.orange.opacity(0.08)))
        .overlay(RoundedRectangle(cornerRadius: 9).stroke(Color.orange.opacity(0.35), lineWidth: 1))
    }

    private var toolbarRow: some View {
        HStack(spacing: 8) {
            Button(l10n.t("游戏房间 (\(visibleGameRooms.count))", "Rooms (\(visibleGameRooms.count))")) {
                tab = .rooms
                errorMsg = nil
            }
            .buttonStyle(.borderedProminent)
            .tint(tab == .rooms ? AppTheme.accent : .secondary.opacity(0.35))

            Button(l10n.t(activeCollabRoom != nil ? "🤝 远程协作 (进行中)" : "🤝 远程协作", activeCollabRoom != nil ? "Collab (Active)" : "Remote Collab")) {
                tab = .collab
                errorMsg = nil
            }
            .buttonStyle(.borderedProminent)
            .tint(tab == .collab ? AppTheme.accent : .secondary.opacity(0.35))

            Button(l10n.t("+ 创建房间", "+ Create")) {
                tab = .create
                errorMsg = nil
            }
            .buttonStyle(.borderedProminent)
            .tint(tab == .create ? AppTheme.accent : .secondary.opacity(0.35))

            Button(l10n.t("房间码加入", "Join Room")) {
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
        if visibleGameRooms.isEmpty {
            VStack(spacing: 12) {
                Image(systemName: "gamecontroller")
                    .font(.system(size: 32))
                    .foregroundStyle(.secondary)
                Text(l10n.t("还没有加入任何联机房间", "No co-op rooms yet"))
                    .font(.headline)
                Text(l10n.t("创建一个房间邀请好友联机 MC / 僵尸毁灭工程（好友可免账号加入），或直接切到「远程协作」发起临时远控。", "Create a room to host games, join by code without an account, or use Remote Collab."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                HStack(spacing: 10) {
                    if store.accountSession.isLoggedIn {
                        Button(l10n.t("+ 创建房间", "+ Create Room")) { tab = .create }
                            .buttonStyle(.borderedProminent)
                            .tint(AppTheme.accent)
                    }
                    Button(l10n.t("输入房间码加入", "Join by Code")) { tab = .join }
                        .buttonStyle(.bordered)
                    Button(l10n.t("🤝 远程协作", "Remote Collab")) { tab = .collab }
                        .buttonStyle(.bordered)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(32)
            .background(RoundedRectangle(cornerRadius: 12).fill(Color(nsColor: .controlBackgroundColor)))
        } else {
            ForEach(visibleGameRooms) { rm in
                roomCard(rm)
            }
        }
    }

    private func roomCard(_ rm: CoopRoom) -> some View {
        let canManage = (rm.isHost || rm.isOwner) && !rm.isGuestViewer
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
                        if rm.isGuestViewer {
                            Text(l10n.t("访客已连入", "Guest"))
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.green)
                                .padding(.horizontal, 6).padding(.vertical, 2)
                                .background(Capsule().fill(Color.green.opacity(0.14)))
                        }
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
                        "我的房间 IP: \(rm.myVirtualIp) · 角色: \(rm.isHost ? "👑 房主 Host" : (rm.isGuestViewer ? "访客 Guest" : "成员 Member")) · ACL v\(rm.aclRevision)",
                        "My Room IP: \(rm.myVirtualIp) · Role: \(rm.isHost ? "👑 Host" : (rm.isGuestViewer ? "Guest" : "Member")) · ACL v\(rm.aclRevision)"
                    ))
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                }
                Spacer()
                if rm.isGuestViewer {
                    Button(l10n.t("断开并退出", "Leave Room"), role: .destructive) {
                        Task { await performGuestLeave() }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                } else {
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
            }

            // Host + Open Ports Box
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Text(l10n.t("👑 当前房主 (Host)：", "👑 Current Host:"))
                        .font(.callout.weight(.semibold))
                    if let h = rm.host {
                        memberAvatarView(avatar: h.avatar, name: h.effectiveDisplayName, size: 20, speaking: voice.speakingMemberIPs.contains(h.virtualIp))
                        Text("\(h.effectiveDisplayName) · \(h.deviceName)")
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

            // Room P2P Voice Chat Bar (UDP 28445 over isolated 10.100.x.0/24 room mesh)
            if rm.isActiveOnThisDevice || rm.isGuestViewer {
                roomVoiceBar(rm)
            }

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
        let isSpeaking = m.isSelf
            ? (voice.isJoined && voice.localSpeaking)
            : voice.speakingMemberIPs.contains(m.virtualIp)
        return HStack(spacing: 8) {
            memberAvatarView(avatar: m.avatar, name: m.effectiveDisplayName, size: 28, speaking: isSpeaking)
            Circle()
                .fill(m.online ? Color.green : Color.secondary.opacity(0.4))
                .frame(width: 7, height: 7)
            Text(m.effectiveDisplayName).font(.callout.weight(.semibold))
            if isSpeaking {
                Text(l10n.t("🎙️ 发言中", "🎙️ Speaking"))
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(.green)
                    .padding(.horizontal, 6).padding(.vertical, 1)
                    .background(Capsule().fill(Color.green.opacity(0.16)))
            }
            if m.isGuest {
                Text(l10n.t("访客", "Guest"))
                    .font(.caption2)
                    .padding(.horizontal, 5).padding(.vertical, 1)
                    .background(Capsule().fill(Color.orange.opacity(0.18)))
            }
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
            if canManage && m.role != "host" && !m.isGuest {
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
        .background(isSpeaking ? Color.green.opacity(0.06) : Color.clear)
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

    @ViewBuilder
    private var collabView: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let active = activeCollabRoom {
                activeCollabCard(active)
            }
            collabCreateCard
            collabAcceptCard
        }
    }

    private func activeCollabCard(_ rm: CoopRoom) -> some View {
        let isHost = rm.myRole == "host"
        let shareStr = collabShareText.isEmpty
            ? "[nodedeck][\(rm.ownerUsername)][邀请你来协作][\(rm.roomCode)]"
            : collabShareText
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("🤝 \(rm.name.isEmpty ? "临时远程协作" : rm.name)").font(.headline)
                Text(isHost ? l10n.t("我是发起人 (Host)", "Host") : l10n.t("我是协作者", "Collaborator"))
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.green)
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(Capsule().fill(Color.green.opacity(0.14)))
                Text(rm.roomCode).font(.caption.monospaced().weight(.bold))
                Spacer()
                Button(l10n.t("🛑 立即断开并收回控制权", "Disconnect & Revoke"), role: .destructive) {
                    Task { await performEndCollab(rm.id) }
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
                .controlSize(.small)
            }

            if isHost {
                Text(shareStr)
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 6).fill(Color(nsColor: .windowBackgroundColor)))
                HStack {
                    Button(l10n.t("📋 复制完整邀请口令与链接", "Copy Share Invite")) {
                        copyText(shareStr)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(AppTheme.accent)
                    .controlSize(.small)
                    Spacer()
                    if let peer = rm.collabPeer {
                        Text(l10n.t("🟢 协作者已接入：\(peer.displayName) (\(peer.deviceName))", "🟢 Connected: \(peer.displayName)"))
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.green)
                    } else {
                        Text(l10n.t("等待对方打开链接接入…", "Waiting for collaborator…"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            } else {
                Text(l10n.t(
                    "发起人：\(rm.ownerUsername) · \(rm.host?.deviceName ?? "") (\(rm.host?.virtualIp ?? "10.100.x.1")) — 关闭远程桌面窗口后将自动销毁临时隧道并失去控制权。",
                    "Inviter: \(rm.ownerUsername) — closing the stream window automatically ends the session and revokes control."
                ))
                .font(.caption)
                .foregroundStyle(.secondary)
                HStack {
                    Button(l10n.t("🖥️ 开启远程协作桌面", "Open Collab Desktop")) {
                        launchActiveCollabStream(rm)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(AppTheme.accent)
                    .controlSize(.small)
                }
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color.green.opacity(0.06)))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.green.opacity(0.45), lineWidth: 1))
    }

    private var collabCreateCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(l10n.t("📤 邀请好友远程协助本机（发起人需登录账号）", "📤 Invite Friend to Collaborate on This Mac"))
                .font(.headline)
            if store.accountSession.isLoggedIn {
                TextField(l10n.t("协作备注（可选，例如：帮我看看报错）", "Optional note"), text: $collabNote)
                    .textFieldStyle(.roundedBorder)
                Button(l10n.t("🔗 生成协作邀请链接并复制", "Generate & Copy Collab Invite")) {
                    Task { await performCreateCollab() }
                }
                .buttonStyle(.borderedProminent)
                .tint(AppTheme.accent)
            } else {
                Text(l10n.t("发起协作需要登录 NodeDeck 账号；受邀协助他人的朋友无需账号。", "Hosting collaboration requires an account; collaborators can join as guests."))
                    .font(.caption).foregroundStyle(.secondary)
                Button(l10n.t("登录账号", "Sign In")) {
                    dismiss()
                    store.isShowingAccountSheet = true
                }
                .buttonStyle(.bordered)
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color(nsColor: .controlBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(AppTheme.subtleBorder, lineWidth: 1))
    }

    private var collabAcceptCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(l10n.t("📥 接受他人的协作邀请（无需账号即可加入）", "📥 Accept Collaboration Invite (No Account Needed)"))
                .font(.headline)
            TextField("[nodedeck][用户名][邀请你来协作][C-XXXXXXXX] https://...", text: $collabInviteInput)
                .textFieldStyle(.roundedBorder)
                .font(.caption.monospaced())
            HStack {
                if !store.accountSession.isLoggedIn {
                    TextField(l10n.t("你的显示昵称", "Your Display Name"), text: $collabGuestName)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 160)
                }
                Button(l10n.t("🔍 解析邀请信息", "Inspect Invite")) {
                    Task { await performInspectCollab() }
                }
                .buttonStyle(.bordered)
                .disabled(collabInviteInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            if let info = collabInspectInfo {
                VStack(alignment: .leading, spacing: 6) {
                    Text(l10n.t("📨 发起人：\(info.inviterUsername) · 设备：\(info.hostDeviceName) (\(info.hostPlatform)) · 状态：\(info.status)",
                                "📨 Inviter: \(info.inviterUsername) · Host: \(info.hostDeviceName) (\(info.hostPlatform))"))
                        .font(.caption.weight(.semibold))
                    HStack {
                        Button(l10n.t("🚀 接受协作并开启远程桌面", "Accept & Open Remote Desktop")) {
                            Task { await performAcceptCollabAndStream(info) }
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(AppTheme.accent)
                        Button(l10n.t("取消", "Cancel")) {
                            collabInspectInfo = nil
                        }
                        .buttonStyle(.bordered)
                    }
                }
                .padding(10)
                .background(RoundedRectangle(cornerRadius: 8).fill(AppTheme.accent.opacity(0.08)))
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color(nsColor: .controlBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(AppTheme.subtleBorder, lineWidth: 1))
    }

    private var joinFormView: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(l10n.t(
                store.accountSession.isLoggedIn ? "输入好友分享的房间码加入" : "访客免账号加入联机房间",
                store.accountSession.isLoggedIn ? "Join Friend's Co-op Room" : "Join Co-op Room as Guest"
            ))
            .font(.headline)
            VStack(alignment: .leading, spacing: 4) {
                Text(l10n.t("6 位房间码或房间链接", "6-Character Room Code or Link")).font(.caption).foregroundStyle(.secondary)
                TextField("K7M9P2", text: $joinCode)
                    .textFieldStyle(.roundedBorder)
                    .font(.title3.monospaced())
            }
            if !store.accountSession.isLoggedIn {
                VStack(alignment: .leading, spacing: 4) {
                    Text(l10n.t("你的游戏昵称（房内成员可见）", "Your Display Name")).font(.caption).foregroundStyle(.secondary)
                    TextField(l10n.t("例如：小王", "e.g. Alex"), text: $joinGuestName)
                        .textFieldStyle(.roundedBorder)
                }
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(l10n.t("入房密码（如有）", "Room Password (if required)")).font(.caption).foregroundStyle(.secondary)
                SecureField(l10n.t("无密码请留空", "Leave blank if none"), text: $joinPassword)
                    .textFieldStyle(.roundedBorder)
            }
            HStack {
                Spacer()
                Button(l10n.t("取消", "Cancel")) { tab = .rooms }.buttonStyle(.bordered)
                Button(l10n.t(store.accountSession.isLoggedIn ? "加入并接入联机网络" : "以访客身份免账号加入", store.accountSession.isLoggedIn ? "Join & Connect" : "Join as Guest")) {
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
        if !silent { isLoading = true }
        defer { if !silent { isLoading = false } }

        let peers = await Task.detached { CoopRoomClient.fetchLiveRoomPeerTransports() }.value
        roomPeers = peers

        // Refresh accountless guest session if saved
        if var gs = CoopRoomClient.loadGuestRoomSession() {
            do {
                if let r = try await CoopRoomClient.guestGetRoom(serverURL: gs.serverUrl, guestToken: gs.guestToken), r.status != "ended" {
                    gs.room = r
                    CoopRoomClient.saveGuestRoomSession(gs)
                    guestRoom = r
                } else {
                    CoopRoomClient.clearGuestRoomSession()
                    guestRoom = nil
                }
            } catch {
                let msg = error.localizedDescription
                if msg.contains("401") || msg.contains("404") || msg.contains("410") {
                    CoopRoomClient.clearGuestRoomSession()
                    guestRoom = nil
                } else {
                    guestRoom = gs.room
                }
            }
        } else {
            guestRoom = nil
        }

        if let (url, tok) = creds() {
            do {
                let list = try await CoopRoomClient.listRooms(serverURL: url, token: tok)
                rooms = list
                if !silent { errorMsg = nil }
            } catch {
                if !silent { errorMsg = error.localizedDescription }
            }
        } else {
            rooms = []
        }

        let active = rooms.first(where: { $0.isActiveOnThisDevice }) ?? guestRoom
        store.activeCoopRoomName = active?.name
        store.reconcileEphemeralCollabCert(activeCollabRoom: activeCollabRoom)

        if let activeGame = visibleGameRooms.first(where: { $0.isActiveOnThisDevice || $0.isGuestViewer }) {
            let otherIPs = activeGame.members.filter { !$0.isSelf && !$0.virtualIp.isEmpty }.map(\.virtualIp)
            voice.updateRoomTargets(roomId: activeGame.id, peerIPs: otherIPs, selfName: currentSelfDisplayName)
        } else if voice.isJoined {
            voice.leaveVoice()
        }
    }

    private func syncProfileFieldsFromCurrent() {
        editDisplayName = currentSelfDisplayName
        editAvatar = currentSelfAvatar
    }

    private func pickAvatarImageFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.png, .jpeg, .webP, .heic, .tiff]
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url, let srcImg = NSImage(contentsOf: url) else { return }

        // Resize to 96x96 center-cropped JPEG (<= 64 KB)
        let side: CGFloat = 96
        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: Int(side),
            pixelsHigh: Int(side),
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        )
        guard let rep else { return }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        let srcSize = srcImg.size
        let minDim = max(1, min(srcSize.width, srcSize.height))
        let cropRect = NSRect(
            x: (srcSize.width - minDim) / 2,
            y: (srcSize.height - minDim) / 2,
            width: minDim,
            height: minDim
        )
        srcImg.draw(in: NSRect(x: 0, y: 0, width: side, height: side), from: cropRect, operation: .copy, fraction: 1.0)
        NSGraphicsContext.restoreGraphicsState()

        if let jpeg = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.78]) {
            editAvatar = "data:image/jpeg;base64," + jpeg.base64EncodedString()
        }
    }

    private func saveCurrentProfile() async {
        let name = editDisplayName.trimmingCharacters(in: .whitespacesAndNewlines)
        let avatar = editAvatar.trimmingCharacters(in: .whitespacesAndNewlines)
        isSavingProfile = true
        errorMsg = nil
        defer { isSavingProfile = false }
        do {
            if let (url, tok) = creds() {
                let res = try await CoopRoomClient.updateAccountProfile(
                    serverURL: url,
                    token: tok,
                    displayName: name,
                    avatar: avatar
                )
                store.accountSession.displayName = res.displayName ?? name
                store.accountSession.avatar = res.avatar ?? avatar
                EmbeddedEasyTierManager.saveSession(store.accountSession)
            } else if let gs = CoopRoomClient.loadGuestRoomSession() {
                _ = try await CoopRoomClient.updateGuestProfile(
                    serverURL: gs.serverUrl,
                    guestToken: gs.guestToken,
                    displayName: name,
                    avatar: avatar
                )
            } else {
                errorMsg = l10n.t("请先登录账号或以访客身份加入一个房间后再修改资料", "Sign in or join a room as guest to update profile")
                return
            }
            isEditingProfile = false
            infoMsg = l10n.t("昵称与头像已同步，所有房间成员立即可见！", "Nickname & avatar synced to all room members!")
            await refreshRooms(silent: true)
        } catch {
            errorMsg = error.localizedDescription
        }
    }

    private func performCreate() async {
        guard let (url, tok) = creds() else {
            errorMsg = l10n.t("创建跨用户联机房间需先登录 NodeDeck 账号", "Sign in required to create a room")
            return
        }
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
        isLoading = true; errorMsg = nil
        defer { isLoading = false }
        let parsed = CoopRoomClient.parseInviteLink(joinCode)
        let code = parsed?.code ?? joinCode.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        do {
            if let (url, tok) = creds() {
                _ = try await CoopRoomClient.joinRoom(serverURL: url, token: tok, roomCode: code, password: joinPassword)
            } else {
                let serverUrl = parsed?.serverUrl ?? CoopRoomClient.defaultControlPlaneURL
                let devName = Host.current().localizedName ?? "Mac-Guest"
                let devId = "guest-mac-\(UUID().uuidString.prefix(8))"
                let gName = joinGuestName.trimmingCharacters(in: .whitespacesAndNewlines)
                let res = try await CoopRoomClient.guestJoinRoom(
                    serverURL: serverUrl,
                    roomCode: code,
                    password: joinPassword,
                    guestName: gName.isEmpty ? "访客" : gName,
                    deviceId: devId,
                    deviceName: devName,
                    platform: "macos"
                )
                if let rm = res.room, let tok = res.guestToken, !tok.isEmpty {
                    CoopRoomClient.saveGuestRoomSession(GuestRoomSession(
                        serverUrl: serverUrl,
                        guestToken: tok,
                        deviceName: devName,
                        room: rm
                    ))
                }
            }
            joinCode = ""; joinPassword = ""
            tab = .rooms
            infoMsg = l10n.t("已加入房间，安全联机隧道正在接入！", "Joined room! Connecting secure tunnel.")
            await refreshRooms()
        } catch {
            errorMsg = error.localizedDescription
        }
    }

    private func performGuestLeave() async {
        if let gs = CoopRoomClient.loadGuestRoomSession() {
            try? await CoopRoomClient.guestLeaveRoom(serverURL: gs.serverUrl, guestToken: gs.guestToken)
        }
        CoopRoomClient.clearGuestRoomSession()
        guestRoom = nil
        infoMsg = l10n.t("已断开并退出联机房间", "Left room.")
        await refreshRooms()
    }

    private func performCreateCollab() async {
        guard let (url, tok) = creds() else {
            errorMsg = l10n.t("发起远程协作必须先登录 NodeDeck 账号", "Sign in required to host collaboration")
            return
        }
        isLoading = true; errorMsg = nil
        defer { isLoading = false }
        // Ensure macOS built-in Sunshine host is running so collaborator can connect once accepted
        if SunshineHostManager.shared.currentState() != .running {
            _ = try? SunshineHostManager.shared.startHost()
        }
        do {
            let res = try await CoopRoomClient.createCollab(
                serverURL: url,
                token: tok,
                note: collabNote.trimmingCharacters(in: .whitespacesAndNewlines),
                sunshineHttpPort: 47989
            )
            collabShareText = res.shareText
            copyText(res.shareText)
            infoMsg = l10n.t("协作邀请已生成并复制到剪贴板！好友打开链接即可临时协作。", "Collab invite created & copied!")
            await refreshRooms()
        } catch {
            errorMsg = error.localizedDescription
        }
    }

    private func performInspectCollab(rawOverride: String? = nil, serverOverride: String? = nil) async {
        let raw = (rawOverride ?? collabInviteInput).trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parsed = CoopRoomClient.parseInviteLink(raw) else {
            errorMsg = l10n.t("无法解析邀请链接或邀请码", "Invalid invite link or code")
            return
        }
        let srv = serverOverride ?? parsed.serverUrl
        isLoading = true; errorMsg = nil
        defer { isLoading = false }
        do {
            let info = try await CoopRoomClient.inspectCollab(serverURL: srv, inviteCode: parsed.code)
            collabInspectInfo = info
            collabInspectServerUrl = srv
        } catch {
            collabInspectInfo = nil
            errorMsg = error.localizedDescription
        }
    }

    private func performAcceptCollabAndStream(_ info: CollabInspectResponse) async {
        isLoading = true; errorMsg = nil
        defer { isLoading = false }
        guard let iden = SunshineClient.shared.ensurePublicIdentity() else {
            errorMsg = l10n.t("无法初始化本机客户端加密证书", "Failed to initialize client certificate")
            return
        }
        let devName = Host.current().localizedName ?? "Mac-Collab"
        let devId = "collab-mac-\(iden.uniqueId.prefix(8))"
        let gName = collabGuestName.trimmingCharacters(in: .whitespacesAndNewlines)
        let bearer = creds()?.1
        do {
            let res = try await CoopRoomClient.acceptCollab(
                serverURL: collabInspectServerUrl,
                bearerToken: bearer,
                inviteCode: info.inviteCode,
                guestName: gName.isEmpty ? "协作者" : gName,
                deviceId: devId,
                deviceName: devName,
                platform: "macos",
                uniqueId: iden.uniqueId,
                certPem: iden.certPem
            )
            guard let rm = res.room else {
                errorMsg = l10n.t("服务器未返回协作会话信息", "Missing collab room response")
                return
            }
            if let gTok = res.guestToken, !gTok.isEmpty {
                CoopRoomClient.saveGuestRoomSession(GuestRoomSession(
                    serverUrl: collabInspectServerUrl,
                    guestToken: gTok,
                    deviceName: devName,
                    room: rm
                ))
            }
            collabInspectInfo = nil
            collabInviteInput = ""
            await refreshRooms()
            infoMsg = l10n.t("临时加密协作组网已建立，正在打开对方远程桌面…", "Temp collab mesh ready, launching remote desktop…")
            launchActiveCollabStream(rm)
        } catch {
            errorMsg = error.localizedDescription
        }
    }

    private func launchActiveCollabStream(_ rm: CoopRoom) {
        let gs = CoopRoomClient.loadGuestRoomSession()
        let srv = gs?.serverUrl ?? creds()?.0 ?? CoopRoomClient.defaultControlPlaneURL
        let bearer = creds()?.1
        let gTok = gs?.guestToken
        store.launchCollabDesktop(room: rm, serverURL: srv, bearerToken: bearer, guestToken: gTok)
    }

    private func performEndCollab(_ roomId: String) async {
        MoonlightStreamWindowController.shared.closeCurrentWindow()
        if let gs = CoopRoomClient.loadGuestRoomSession() {
            try? await CoopRoomClient.endCollab(serverURL: gs.serverUrl, bearerToken: nil, guestToken: gs.guestToken, roomId: roomId)
            CoopRoomClient.clearGuestRoomSession()
        }
        if let (url, tok) = creds() {
            try? await CoopRoomClient.endCollab(serverURL: url, bearerToken: tok, guestToken: nil, roomId: roomId)
        }
        collabShareText = ""
        store.reconcileEphemeralCollabCert(activeCollabRoom: nil)
        infoMsg = l10n.t("已断开临时协作并永久收回控制权！", "Collaboration ended and control revoked!")
        await refreshRooms()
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
            _ = try await CoopRoomClient.kickMember(serverURL: url, token: tok, roomId: roomId, userId: member.userId, deviceId: member.deviceId, guestId: member.guestId)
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
