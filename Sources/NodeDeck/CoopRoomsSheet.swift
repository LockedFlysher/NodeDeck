import AppKit
import CoreAudio
import NodeDeckCore
import SwiftUI
import UniformTypeIdentifiers

/// Smooth 4-bar live audio equalizer animation shown next to anyone currently speaking.
private struct SpeakingWaveBars: View {
    let level: Double
    var barColor: Color = .green
    var height: CGFloat = 12

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 24.0)) { timeline in
            let t = timeline.date.timeIntervalSinceReferenceDate
            let amp = max(0.32, min(1.0, level))
            HStack(alignment: .center, spacing: 2) {
                ForEach(0..<4, id: \.self) { idx in
                    let phase = Double(idx) * 1.15
                    let wave = 0.5 + 0.5 * sin(t * (7.2 + Double(idx) * 1.1) + phase)
                    let barH = max(3, height * CGFloat(0.25 + 0.75 * amp * wave))
                    Capsule(style: .continuous)
                        .fill(barColor)
                        .frame(width: 2.2, height: barH)
                }
            }
            .frame(height: height)
        }
    }
}

/// Concentric animated pulse ring radiating around a speaking member's avatar.
private struct SpeakingAvatarPulse: View {
    let size: CGFloat
    let level: Double
    @State private var pulse = false

    var body: some View {
        ZStack {
            Circle()
                .stroke(Color.green.opacity(pulse ? 0.0 : 0.65), lineWidth: 2)
                .frame(width: size, height: size)
                .scaleEffect(pulse ? CGFloat(1.34 + min(0.2, level * 0.2)) : 1.0)
                .animation(.easeOut(duration: 0.95).repeatForever(autoreverses: false), value: pulse)

            Circle()
                .stroke(Color.green.opacity(pulse ? 0.15 : 0.45), lineWidth: 1.5)
                .frame(width: size, height: size)
                .scaleEffect(pulse ? 1.18 : 1.0)
                .animation(.easeInOut(duration: 0.55).repeatForever(autoreverses: true), value: pulse)
        }
        .onAppear { pulse = true }
    }
}

struct CoopRoomsSheet: View {
    @EnvironmentObject private var store: HostMonitor
    @ObservedObject private var l10n = AppLocalization.shared
    @ObservedObject private var voice = RoomVoiceManager.shared
    @Environment(\.dismiss) private var dismiss

    // Clean minimalist color-icon presets (encoded as "sf:<symbol>:<hex>" — zero emojis!)
    private static let avatarPresets: [(code: String, symbol: String, color: Color)] = [
        ("sf:gamecontroller.fill:#1f6f78", "gamecontroller.fill", Color(red: 0.122, green: 0.435, blue: 0.471)),
        ("sf:bolt.fill:#0ea5e9", "bolt.fill", Color(red: 0.055, green: 0.647, blue: 0.914)),
        ("sf:flame.fill:#f59e0b", "flame.fill", Color(red: 0.961, green: 0.620, blue: 0.043)),
        ("sf:sparkles:#8b5cf6", "sparkles", Color(red: 0.545, green: 0.361, blue: 0.965)),
        ("sf:headphones:#10b981", "headphones", Color(red: 0.063, green: 0.725, blue: 0.506)),
        ("sf:cpu.fill:#ec4899", "cpu.fill", Color(red: 0.925, green: 0.282, blue: 0.600)),
        ("sf:paperplane.fill:#3b82f6", "paperplane.fill", Color(red: 0.231, green: 0.510, blue: 0.965)),
        ("sf:shield.fill:#14b8a6", "shield.fill", Color(red: 0.078, green: 0.722, blue: 0.651)),
    ]

    enum Tab: String, CaseIterable, Identifiable {
        case rooms, create, join
        var id: String { rawValue }
    }

    @State private var tab: Tab = .rooms
    @State private var rooms: [CoopRoom] = []
    @State private var guestRoom: CoopRoom?
    @State private var roomPeers: [MeshPeerTransport] = []
    @State private var isLoading = false
    @State private var errorMsg: String?
    @State private var infoMsg: String?
    @State private var pendingDeleteRoom: CoopRoom?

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

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()

            VStack(spacing: 10) {
                segmentedToolbarRow
                profileCompactBar
                if isEditingProfile {
                    profileEditorCard
                }
                if !store.accountSession.isLoggedIn {
                    guestModeBanner
                }
                securityBanner
                if let errorMsg {
                    HStack(spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(.red)
                        Text(errorMsg)
                            .font(.caption)
                            .foregroundStyle(.red)
                        Spacer()
                    }
                }
                if let infoMsg {
                    HStack(spacing: 6) {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(.green)
                        Text(infoMsg)
                            .font(.caption)
                            .foregroundStyle(.green)
                        Spacer()
                    }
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
        .frame(width: 740, height: 650)
        .onAppear {
            voice.refreshMicrophones()
            syncProfileFieldsFromCurrent()
            consumePendingDeepLinkIfNeeded()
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
        .onChange(of: store.pendingDeepLinkInvite) { _, _ in
            consumePendingDeepLinkIfNeeded()
        }
        .onDisappear {
            pollTask?.cancel()
            pollTask = nil
        }
        .alert(
            l10n.t("确认解散联机房间", "Disband Co-op Room"),
            isPresented: Binding(
                get: { pendingDeleteRoom != nil },
                set: { if !$0 { pendingDeleteRoom = nil } }
            ),
            presenting: pendingDeleteRoom
        ) { rm in
            Button(l10n.t("取消", "Cancel"), role: .cancel) {
                pendingDeleteRoom = nil
            }
            Button(l10n.t("确认解散", "Confirm Disband"), role: .destructive) {
                let id = rm.id
                pendingDeleteRoom = nil
                Task { await performDelete(id) }
            }
        } message: { rm in
            Text(
                l10n.t(
                    "确定要解散房间「\(rm.name)」吗？解散后所有成员将立即断开连接，房间与房间码将永久失效且不可恢复。",
                    "Are you sure you want to disband room \"\(rm.name)\"? All members will disconnect immediately and the room code cannot be recovered."
                )
            )
        }
    }

    private func consumePendingDeepLinkIfNeeded() {
        guard let inv = store.pendingDeepLinkInvite, inv.kind != "collab" else { return }
        store.pendingDeepLinkInvite = nil
        tab = .join
        joinCode = inv.code
    }

    private var header: some View {
        HStack(spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(AppTheme.accent.opacity(0.14))
                Image(systemName: "gamecontroller.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(AppTheme.accent)
            }
            .frame(width: 28, height: 28)

            VStack(alignment: .leading, spacing: 1) {
                Text(l10n.t("跨用户安全联机房间", "Cross-User Co-op Rooms"))
                    .font(.system(size: 14, weight: .semibold))
                Text(l10n.t("独立虚拟局域网开黑 · 房主端口白名单 · 加密 P2P 语音", "Isolated LAN Mesh · Host Port Whitelist · Encrypted P2P Voice"))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            if isLoading {
                ProgressView().controlSize(.small)
            }

            Button {
                Task { await refreshRooms() }
            } label: {
                Label(l10n.t("刷新", "Refresh"), systemImage: "arrow.clockwise")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)

            Button(l10n.t("关闭", "Close")) { dismiss() }
                .buttonStyle(.bordered)
                .controlSize(.small)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    // Refined segmented pill bar matching SidebarView's filterBar aesthetic (zero harsh black blocks!)
    private var segmentedToolbarRow: some View {
        HStack(spacing: 4) {
            tabPill(tab: .rooms, symbol: "rectangle.stack.fill", title: l10n.t("我的房间 (\(visibleGameRooms.count))", "Rooms (\(visibleGameRooms.count))"))
            tabPill(tab: .create, symbol: "plus.circle.fill", title: l10n.t("创建房间", "Create Room"))
            tabPill(tab: .join, symbol: "arrow.right.circle.fill", title: l10n.t("房间码加入", "Join by Code"))
        }
        .padding(3)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(Color(nsColor: .textBackgroundColor).opacity(0.65))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .stroke(AppTheme.subtleBorder, lineWidth: 1)
        )
    }

    private func tabPill(tab target: Tab, symbol: String, title: String) -> some View {
        let isSelected = tab == target
        return Button {
            tab = target
            errorMsg = nil
        } label: {
            HStack(spacing: 5) {
                Image(systemName: symbol)
                    .font(.system(size: 11, weight: .medium))
                Text(title)
                    .font(.system(size: 12, weight: isSelected ? .semibold : .medium))
            }
            .foregroundStyle(isSelected ? AppTheme.accent : .secondary)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 6.5, style: .continuous)
                    .fill(isSelected ? AppTheme.accent.opacity(0.14) : Color.clear)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6.5, style: .continuous)
                    .stroke(isSelected ? AppTheme.accent.opacity(0.28) : Color.clear, lineWidth: 1)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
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
                    : l10n.t("访客资料（加入房间后可自定义昵称与头像）", "Guest Profile (editable once in a room)"))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if canEditCurrentProfile {
                Button {
                    if !isEditingProfile {
                        syncProfileFieldsFromCurrent()
                    }
                    isEditingProfile.toggle()
                } label: {
                    Label(
                        isEditingProfile ? l10n.t("收起", "Done") : l10n.t("修改资料", "Edit Profile"),
                        systemImage: isEditingProfile ? "chevron.up" : "pencil"
                    )
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color(nsColor: .controlBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(AppTheme.subtleBorder, lineWidth: 1))
    }

    private var profileEditorCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                memberAvatarView(avatar: editAvatar, name: editDisplayName.isEmpty ? currentSelfDisplayName : editDisplayName, size: 42, speaking: false)
                VStack(alignment: .leading, spacing: 4) {
                    Text(l10n.t("房间昵称", "Display Nickname")).font(.caption2).foregroundStyle(.secondary)
                    TextField(l10n.t("输入你的联机昵称", "Enter nickname"), text: $editDisplayName)
                        .textFieldStyle(.roundedBorder)
                        .frame(maxWidth: 230)
                }
                Spacer()
                Button {
                    pickAvatarImageFile()
                } label: {
                    Label(l10n.t("上传图片", "Upload Photo"), systemImage: "photo")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                if !editAvatar.isEmpty {
                    Button(l10n.t("重置", "Reset")) {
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
            HStack(spacing: 7) {
                Text(l10n.t("矢量徽标：", "Badge:")).font(.caption2).foregroundStyle(.secondary)
                ForEach(Self.avatarPresets, id: \.code) { preset in
                    let selected = editAvatar == preset.code
                    Button {
                        editAvatar = preset.code
                    } label: {
                        ZStack {
                            Circle()
                                .fill(preset.color.opacity(selected ? 0.25 : 0.12))
                                .frame(width: 28, height: 28)
                            Image(systemName: preset.symbol)
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(preset.color)
                        }
                        .overlay(
                            Circle().stroke(selected ? preset.color : Color.clear, lineWidth: 1.5)
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(AppTheme.accent.opacity(0.05)))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(AppTheme.accent.opacity(0.25), lineWidth: 1))
    }

    @ViewBuilder
    private func memberAvatarView(avatar: String, name: String, size: CGFloat, speaking: Bool, level: Double = 0.6) -> some View {
        ZStack {
            if speaking {
                SpeakingAvatarPulse(size: size, level: level)
            }
            if avatar.hasPrefix("data:image/"), let img = decodeBase64Image(avatar) {
                Image(nsImage: img)
                    .resizable()
                    .scaledToFill()
                    .frame(width: size, height: size)
                    .clipShape(Circle())
            } else if avatar.hasPrefix("sf:"), let parsed = parseSFAvatar(avatar) {
                Circle()
                    .fill(parsed.color.opacity(0.16))
                    .frame(width: size, height: size)
                    .overlay(
                        Image(systemName: parsed.symbol)
                            .font(.system(size: size * 0.44, weight: .semibold))
                            .foregroundStyle(parsed.color)
                    )
            } else if !avatar.isEmpty {
                Circle()
                    .fill(AppTheme.accent.opacity(0.14))
                    .frame(width: size, height: size)
                    .overlay(Text(avatar).font(.system(size: size * 0.5)))
            } else {
                let initial = String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(1)).uppercased()
                Circle()
                    .fill(AppTheme.accent.opacity(0.16))
                    .frame(width: size, height: size)
                    .overlay(
                        Text(initial.isEmpty ? "?" : initial)
                            .font(.system(size: size * 0.42, weight: .semibold))
                            .foregroundStyle(AppTheme.accent)
                    )
            }
        }
        .overlay(
            Circle()
                .stroke(speaking ? Color.green : Color.clear, lineWidth: speaking ? 2.5 : 0)
        )
        .shadow(color: speaking ? Color.green.opacity(0.48) : .clear, radius: speaking ? 6 : 0)
        .animation(.easeInOut(duration: 0.16), value: speaking)
    }

    private func parseSFAvatar(_ raw: String) -> (symbol: String, color: Color)? {
        let parts = raw.split(separator: ":")
        guard parts.count >= 2 else { return nil }
        let sym = String(parts[1])
        if let match = Self.avatarPresets.first(where: { $0.symbol == sym }) {
            return (match.symbol, match.color)
        }
        return (sym, AppTheme.accent)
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
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(isThisRoomJoined ? (voice.isMuted ? .orange : .green) : AppTheme.accent)
                Text(l10n.t("房间加密语音", "Encrypted Room Voice"))
                    .font(.caption.weight(.semibold))
                if !speakingNames.isEmpty {
                    let peakLevel = max(
                        voice.localSpeaking ? voice.localLevel : 0,
                        voice.speakingMemberLevels.values.max() ?? 0.55
                    )
                    HStack(spacing: 5) {
                        SpeakingWaveBars(level: peakLevel, barColor: .green, height: 11)
                        Text(l10n.t("正在发言：\(speakingNames.joined(separator: "、"))", "Speaking: \(speakingNames.joined(separator: ", "))"))
                            .font(.caption2.weight(.semibold))
                    }
                    .foregroundStyle(.green)
                    .padding(.horizontal, 8).padding(.vertical, 2.5)
                    .background(Capsule().fill(Color.green.opacity(0.15)))
                    .overlay(Capsule().stroke(Color.green.opacity(0.35), lineWidth: 1))
                    .transition(.opacity.combined(with: .scale(scale: 0.94)))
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

                    Button(l10n.t("退出语音", "Leave"), role: .destructive) {
                        voice.leaveVoice()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                } else {
                    Button {
                        voice.joinVoice(roomId: rm.id, peerIPs: otherPeerIPs, selfName: currentSelfDisplayName)
                    } label: {
                        Label(l10n.t("加入语音", "Join Voice"), systemImage: "mic.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(AppTheme.accent)
                    .controlSize(.small)
                }
            }

            HStack(spacing: 8) {
                Text(l10n.t("麦克风", "Input")).font(.caption2).foregroundStyle(.secondary)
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
                .help(l10n.t("刷新系统麦克风列表", "Refresh microphones"))

                if isThisRoomJoined {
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
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(isThisRoomJoined ? Color.green.opacity(0.06) : Color.secondary.opacity(0.05)))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(isThisRoomJoined ? Color.green.opacity(0.35) : AppTheme.subtleBorder, lineWidth: 1))
    }

    private var guestModeBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "person.badge.plus").foregroundStyle(.orange)
            Text(l10n.t(
                "访客模式可用：无需账号即可凭房间码加入好友房间；创建新房间需登录账号。",
                "Guest Mode Ready: Join rooms by code without an account; sign in to create a room."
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
        .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Color.orange.opacity(0.08)))
        .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).stroke(Color.orange.opacity(0.3), lineWidth: 1))
    }

    private var securityBanner: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "lock.shield.fill")
                .font(.system(size: 13))
                .foregroundStyle(.green)
                .padding(.top, 1)
            Text(l10n.t(
                "安全隔离已启用：房间运行在独立 10.100.x.0/24 子网（与你 10.99.0.x 个人设备并行互不干扰）；EasyTier ACL 默认拒绝全部入站流量，房主仅放行下方声明的游戏端口，SSH / SMB / RDP / 远程桌面全部隔离。",
                "Zero-Trust Isolation Active: Rooms run on an isolated 10.100.x.0/24 mesh parallel to your personal devices. EasyTier ACL denies all inbound traffic except declared game ports."
            ))
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.green.opacity(0.07)))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(Color.green.opacity(0.25), lineWidth: 1))
    }

    @ViewBuilder
    private var roomsListView: some View {
        if visibleGameRooms.isEmpty {
            VStack(spacing: 12) {
                Image(systemName: "gamecontroller")
                    .font(.system(size: 30, weight: .light))
                    .foregroundStyle(.secondary)
                Text(l10n.t("还没有加入任何联机房间", "No co-op rooms yet"))
                    .font(.headline)
                Text(l10n.t("创建一个房间邀请好友联机（好友可免账号加入），或直接输入房间码加入好友的房间。", "Create a room to host games or join by room code without an account."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                HStack(spacing: 10) {
                    if store.accountSession.isLoggedIn {
                        Button {
                            tab = .create
                        } label: {
                            Label(l10n.t("创建房间", "Create Room"), systemImage: "plus")
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(AppTheme.accent)
                    }
                    Button {
                        tab = .join
                    } label: {
                        Label(l10n.t("输入房间码加入", "Join by Code"), systemImage: "arrow.right.circle")
                    }
                    .buttonStyle(.bordered)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(32)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color(nsColor: .controlBackgroundColor)))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(AppTheme.subtleBorder, lineWidth: 1))
        } else {
            ForEach(visibleGameRooms) { rm in
                roomCard(rm)
            }
        }
    }

    private func roomCard(_ rm: CoopRoom) -> some View {
        let canManage = (rm.isHost || rm.isOwner) && !rm.isGuestViewer
        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 8) {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(rm.name).font(.system(size: 14, weight: .semibold))
                        Text(rm.gameName)
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(Capsule().fill(Color.secondary.opacity(0.14)))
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
                            let who = currentSelfDisplayName
                            let inviteMsg = "\(who) 邀请你一起玩「\(rm.gameName)」，房间「\(rm.name)」已就绪，无需账号也能直接加入！\n房间码：\(rm.roomCode)"
                            copyText(inviteMsg)
                        } label: {
                            HStack(spacing: 4) {
                                Text(l10n.t("房间码 \(rm.roomCode)", "Code \(rm.roomCode)"))
                                    .font(.caption.monospaced().weight(.semibold))
                                Image(systemName: "doc.on.doc").font(.caption2)
                            }
                            .foregroundStyle(AppTheme.accent)
                            .padding(.horizontal, 7).padding(.vertical, 2)
                            .background(Capsule().fill(AppTheme.accent.opacity(0.12)))
                        }
                        .buttonStyle(.plain)
                        .help(l10n.t("复制友好的房间邀请消息", "Copy friendly room invite"))
                    }
                    HStack(spacing: 6) {
                        Text(l10n.t("我的房间 IP: \(rm.myVirtualIp)", "My Room IP: \(rm.myVirtualIp)"))
                        Text("·")
                        if rm.isHost {
                            Label(l10n.t("房主", "Host"), systemImage: "crown.fill")
                                .foregroundStyle(.orange)
                        } else {
                            Text(rm.isGuestViewer ? l10n.t("访客", "Guest") : l10n.t("成员", "Member"))
                        }
                        Text("· ACL v\(rm.aclRevision)")
                    }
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
                        .tint(AppTheme.accent)
                        .controlSize(.small)
                    }
                    Button(l10n.t("退出", "Leave")) {
                        Task { await performLeave(rm.id) }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    if rm.isOwner {
                        Button(l10n.t("解散", "Disband"), role: .destructive) {
                            pendingDeleteRoom = rm
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
            }

            // Host + Open Ports Box
            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 6) {
                    Image(systemName: "crown.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                    Text(l10n.t("当前房主：", "Host:"))
                        .font(.callout.weight(.semibold))
                    if let h = rm.host {
                        let hostIsSelf = rm.members.first(where: { $0.isSelf })?.virtualIp == h.virtualIp
                        let hostSpeaking = hostIsSelf
                            ? (voice.isJoined && voice.localSpeaking)
                            : voice.speakingMemberIPs.contains(h.virtualIp)
                        let hostLevel = hostIsSelf ? voice.localLevel : (voice.speakingMemberLevels[h.virtualIp] ?? 0.55)
                        memberAvatarView(avatar: h.avatar, name: h.effectiveDisplayName, size: 20, speaking: hostSpeaking, level: hostLevel)
                        Text("\(h.effectiveDisplayName) · \(h.deviceName)")
                            .font(.callout)
                        Text(h.virtualIp)
                            .font(.callout.monospaced().weight(.semibold))
                            .foregroundStyle(AppTheme.accent)
                        Text(h.online ? l10n.t("在线", "Online") : l10n.t("离线", "Offline"))
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(h.online ? .green : .secondary)
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(Capsule().fill((h.online ? Color.green : Color.secondary).opacity(0.14)))
                    }
                }

                HStack(spacing: 5) {
                    Image(systemName: "network")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(l10n.t("开放的联机端口（已写入 EasyTier ACL 白名单）", "Open Game Ports (EasyTier ACL Whitelisted)"))
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                }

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
                        Button {
                            Task { await performAddPort(rm) }
                        } label: {
                            Label(l10n.t("开放端口", "Add Port"), systemImage: "plus")
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(AppTheme.accent)
                        .controlSize(.small)
                    }
                    .padding(.top, 2)
                }
            }
            .padding(11)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(AppTheme.accent.opacity(0.05)))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(AppTheme.accent.opacity(0.18), lineWidth: 1))

            // Room P2P Voice Chat Bar
            if rm.isActiveOnThisDevice || rm.isGuestViewer {
                roomVoiceBar(rm)
            }

            // Members Roster
            roomMembersSection(rm, canManage: canManage)
        }
        .padding(13)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color(nsColor: .controlBackgroundColor)))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(rm.isActiveOnThisDevice ? Color.green.opacity(0.45) : AppTheme.subtleBorder, lineWidth: 1)
        )
    }

    private func roomMembersSection(_ rm: CoopRoom, canManage: Bool) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "person.2.fill")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(l10n.t("房间成员 (\(rm.members.count)/\(rm.maxMembers))", "Room Members (\(rm.members.count)/\(rm.maxMembers))"))
                    .font(.caption.weight(.semibold))
                Spacer()
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(Color.secondary.opacity(0.07))

            ForEach(rm.members) { m in
                Divider()
                roomMemberRow(rm, member: m, canManage: canManage)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(AppTheme.subtleBorder, lineWidth: 1))
    }

    private func roomMemberRow(_ rm: CoopRoom, member m: CoopRoomMemberInfo, canManage: Bool) -> some View {
        let tp = roomPeers.first(where: {
            (!$0.ipv4.isEmpty && $0.ipv4 == m.virtualIp)
            || $0.hostname.caseInsensitiveCompare(m.deviceName) == .orderedSame
        })
        let isSpeaking = m.isSelf
            ? (voice.isJoined && voice.localSpeaking)
            : voice.speakingMemberIPs.contains(m.virtualIp)
        let speakingLevel = m.isSelf
            ? voice.localLevel
            : (voice.speakingMemberLevels[m.virtualIp] ?? 0.55)
        return HStack(spacing: 8) {
            memberAvatarView(avatar: m.avatar, name: m.effectiveDisplayName, size: 28, speaking: isSpeaking, level: speakingLevel)
            Circle()
                .fill(m.online ? Color.green : Color.secondary.opacity(0.4))
                .frame(width: 7, height: 7)
            Text(m.effectiveDisplayName).font(.callout.weight(.semibold))
            if isSpeaking {
                HStack(spacing: 5) {
                    SpeakingWaveBars(level: speakingLevel, barColor: .green, height: 11)
                    Text(l10n.t("发言中", "Speaking"))
                        .font(.caption2.weight(.semibold))
                }
                .foregroundStyle(.green)
                .padding(.horizontal, 7).padding(.vertical, 2)
                .background(Capsule().fill(Color.green.opacity(0.16)))
                .overlay(Capsule().stroke(Color.green.opacity(0.35), lineWidth: 1))
                .transition(.opacity.combined(with: .scale(scale: 0.92)))
            }
            if m.isGuest {
                Text(l10n.t("访客", "Guest"))
                    .font(.caption2)
                    .padding(.horizontal, 5).padding(.vertical, 1)
                    .background(Capsule().fill(Color.orange.opacity(0.16)))
            }
            Text("· \(m.deviceName) (\(m.platform))")
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(m.virtualIp)
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
            if m.role == "host" {
                HStack(spacing: 3) {
                    Image(systemName: "crown.fill").font(.system(size: 8.5))
                    Text(l10n.t("房主", "Host")).font(.caption2.weight(.semibold))
                }
                .foregroundStyle(.orange)
                .padding(.horizontal, 6).padding(.vertical, 1.5)
                .background(Capsule().fill(Color.orange.opacity(0.14)))
            }
            if m.isSelf {
                Text(l10n.t("本机", "You"))
                    .font(.caption2)
                    .padding(.horizontal, 5).padding(.vertical, 1)
                    .background(Capsule().fill(Color.secondary.opacity(0.14)))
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
        .background(isSpeaking ? Color.green.opacity(0.085) : Color.clear)
        .animation(.easeInOut(duration: 0.18), value: isSpeaking)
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
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color(nsColor: .controlBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(AppTheme.subtleBorder, lineWidth: 1))
    }

    private var joinFormView: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(l10n.t(
                store.accountSession.isLoggedIn ? "输入好友分享的房间码加入" : "访客免账号加入联机房间",
                store.accountSession.isLoggedIn ? "Join Friend's Co-op Room" : "Join Co-op Room as Guest"
            ))
            .font(.headline)
            VStack(alignment: .leading, spacing: 4) {
                Text(l10n.t("6 位房间码或好友分享的房间链接", "6-Character Room Code or Invite Link")).font(.caption).foregroundStyle(.secondary)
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
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color(nsColor: .controlBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(AppTheme.subtleBorder, lineWidth: 1))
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
        .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color(nsColor: .windowBackgroundColor).opacity(0.6)))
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
        infoMsg = l10n.t("已复制到剪贴板。", "Copied to clipboard.")
    }

    private func refreshRooms(silent: Bool = false) async {
        if !silent { isLoading = true }
        defer { if !silent { isLoading = false } }

        let peers = await Task.detached { CoopRoomClient.fetchLiveRoomPeerTransports() }.value
        roomPeers = peers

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
                rooms = try await CoopRoomClient.listRooms(serverURL: url, token: tok)
                if !silent { errorMsg = nil }
            } catch {
                if !silent { errorMsg = error.localizedDescription }
            }
        } else {
            rooms = []
        }

        let activeGame = visibleGameRooms.first(where: { $0.isActiveOnThisDevice || $0.isGuestViewer })
        store.activeCoopRoomName = activeGame?.name

        if let activeGame {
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
                errorMsg = l10n.t("请先登录账号或以访客身份加入房间后再修改资料", "Sign in or join a room as guest to update profile")
                return
            }
            isEditingProfile = false
            infoMsg = l10n.t("昵称与头像已同步，所有房间成员立即可见。", "Nickname & avatar synced to all room members.")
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
            infoMsg = l10n.t("联机房间已创建，安全隧道将在数秒内自动接入。", "Room created! Secure tunnel activating.")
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
            infoMsg = l10n.t("已加入房间，安全联机隧道正在接入。", "Joined room! Connecting secure tunnel.")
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
        infoMsg = l10n.t("已断开并退出联机房间。", "Left room.")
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
            infoMsg = l10n.t("已更新开放端口，EasyTier ACL 将自动同步。", "Open ports updated; EasyTier ACL syncing.")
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
            infoMsg = l10n.t("已将房主移交给 \(member.effectiveDisplayName)。", "Transferred Host to \(member.effectiveDisplayName).")
            await refreshRooms()
        } catch {
            errorMsg = error.localizedDescription
        }
    }

    private func performKick(_ roomId: String, member: CoopRoomMemberInfo) async {
        guard let (url, tok) = creds() else { return }
        do {
            _ = try await CoopRoomClient.kickMember(serverURL: url, token: tok, roomId: roomId, userId: member.userId, deviceId: member.deviceId, guestId: member.guestId)
            infoMsg = l10n.t("已移出 \(member.effectiveDisplayName) 并轮换房间加密密钥。", "Removed \(member.effectiveDisplayName) and rotated room key.")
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
