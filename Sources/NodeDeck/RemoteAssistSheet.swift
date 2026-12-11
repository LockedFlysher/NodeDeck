import AppKit
import NodeDeckCore
import SwiftUI

struct RemoteAssistSheet: View {
    @EnvironmentObject private var store: HostMonitor
    @ObservedObject private var l10n = AppLocalization.shared
    @Environment(\.dismiss) private var dismiss

    @State private var rooms: [CoopRoom] = []
    @State private var guestRoom: CoopRoom?
    @State private var isLoading = false
    @State private var errorMsg: String?
    @State private var infoMsg: String?

    @State private var collabNote = ""
    @State private var collabShareText = ""
    @State private var collabInviteInput = ""
    @State private var collabGuestName = "协作者"
    @State private var collabInspectInfo: CollabInspectResponse?
    @State private var collabInspectServerUrl = CoopRoomClient.defaultControlPlaneURL
    @State private var pollTask: Task<Void, Never>?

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

            VStack(spacing: 12) {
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
                    VStack(spacing: 14) {
                        if let active = activeCollabRoom {
                            activeCollabCard(active)
                        }
                        collabCreateCard
                        collabAcceptCard
                    }
                    .frame(maxWidth: 820, alignment: .leading)
                    .padding(.bottom, 12)
                }
            }
            .padding(20)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear {
            consumePendingDeepLinkIfNeeded()
            Task { await refreshCollab() }
            pollTask = Task {
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(4))
                    await refreshCollab(silent: true)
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
        guard let inv = store.pendingDeepLinkInvite, inv.kind == "collab" else { return }
        store.pendingDeepLinkInvite = nil
        collabInviteInput = inv.code
        collabInspectServerUrl = inv.serverUrl
        Task { await performInspectCollab(rawOverride: inv.code, serverOverride: inv.serverUrl) }
    }

    private var header: some View {
        HStack(spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(AppTheme.accent.opacity(0.14))
                Image(systemName: "person.2.wave.2.fill")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(AppTheme.accent)
            }
            .frame(width: 32, height: 32)

            Text(l10n.t("远程协助", "Remote Assistance"))
                .font(.title2.weight(.semibold))

            Spacer()

            AsyncActionButton(variant: .bordered, controlSize: .small, disabled: isLoading) {
                await refreshCollab()
            } label: {
                Label(l10n.t("刷新", "Refresh"), systemImage: "arrow.clockwise")
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }

    private func activeCollabCard(_ rm: CoopRoom) -> some View {
        let isHost = rm.myRole == "host"
        let who = store.accountSession.effectiveDisplayName.isEmpty ? rm.ownerUsername : store.accountSession.effectiveDisplayName
        let fallbackShare = "嘿，我是 \(who)，邀请你通过 NodeDeck 临时远程协助我的电脑。\n协作口令：\(rm.roomCode)"
        let shareStr = collabShareText.isEmpty ? fallbackShare : collabShareText

        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "link.circle.fill")
                    .foregroundStyle(.green)
                Text(rm.name.isEmpty ? l10n.t("进行中的远程协助", "Active Assistance") : rm.name)
                    .font(.system(size: 13.5, weight: .semibold))
                Text(isHost ? l10n.t("发起人", "Host") : l10n.t("协作者", "Assistant"))
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.green)
                    .padding(.horizontal, 7).padding(.vertical, 2)
                    .background(Capsule().fill(Color.green.opacity(0.14)))
                Text(rm.roomCode)
                    .font(.caption.monospaced().weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                AsyncActionButton(variant: .destructiveProminent, controlSize: .small, disabled: isLoading) {
                    await performEndCollab(rm.id)
                } label: {
                    Label(l10n.t("断开并结束", "End Session"), systemImage: "xmark.circle.fill")
                }
            }

            if isHost {
                Text(shareStr)
                    .font(.callout)
                    .textSelection(.enabled)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color(nsColor: .windowBackgroundColor)))
                    .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(AppTheme.subtleBorder, lineWidth: 1))

                HStack(spacing: 8) {
                    Button {
                        copyText(shareStr)
                    } label: {
                        Label(l10n.t("复制邀请", "Copy Invite"), systemImage: "doc.on.doc")
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(AppTheme.accent)
                    .controlSize(.small)

                    Spacer()

                    if let peer = rm.collabPeer {
                        HStack(spacing: 5) {
                            Circle().fill(Color.green).frame(width: 7, height: 7)
                            Text(l10n.t("已接入：\(peer.displayName) (\(peer.deviceName))", "Connected: \(peer.displayName)"))
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.green)
                        }
                    } else {
                        HStack(spacing: 5) {
                            ProgressView().controlSize(.mini)
                            Text(l10n.t("等待好友接入…", "Waiting for friend…"))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            } else {
                Text(l10n.t(
                    "发起人：\(rm.ownerUsername) · \(rm.host?.deviceName ?? "-")",
                    "Host: \(rm.ownerUsername) · \(rm.host?.deviceName ?? "-")"
                ))
                .font(.caption)
                .foregroundStyle(.secondary)

                BriefBusyButton(prominent: true, busyDurationMs: 1200) {
                    launchActiveCollabStream(rm)
                } label: {
                    Label(l10n.t("打开远程桌面", "Open Desktop"), systemImage: "play.display")
                }
                .controlSize(.small)
            }
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.green.opacity(0.05)))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(Color.green.opacity(0.38), lineWidth: 1))
    }

    private var collabCreateCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 7) {
                Image(systemName: "paperplane.fill")
                    .font(.system(size: 13))
                    .foregroundStyle(AppTheme.accent)
                Text(l10n.t("邀请好友协助我", "Request Assistance"))
                    .font(.system(size: 13.5, weight: .semibold))
                Spacer()
            }

            if store.accountSession.isLoggedIn {
                TextField(l10n.t("备注（可选）", "Note (optional)"), text: $collabNote)
                    .textFieldStyle(.roundedBorder)
                HStack {
                    AsyncActionButton(variant: .prominent, controlSize: .regular, disabled: isLoading) {
                        await performCreateCollab()
                    } label: {
                        Label(l10n.t("生成邀请并复制", "Create & Copy Invite"), systemImage: "link.badge.plus")
                    }
                    Spacer()
                }
            } else {
                HStack {
                    Text(l10n.t("发起协助需先登录账号。", "Sign in to request assistance."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button(l10n.t("前往登录", "Sign In")) {
                        store.activeDestination = .account
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color(nsColor: .controlBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(AppTheme.subtleBorder, lineWidth: 1))
    }

    private var collabAcceptCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 7) {
                Image(systemName: "arrow.down.forward.circle.fill")
                    .font(.system(size: 13))
                    .foregroundStyle(AppTheme.accent)
                Text(l10n.t("协助好友电脑", "Assist a Friend"))
                    .font(.system(size: 13.5, weight: .semibold))
                Spacer()
            }

            TextField(l10n.t("粘贴邀请链接或 C- 开头的口令", "Paste invite link or C-XXXXXXXX"), text: $collabInviteInput)
                .textFieldStyle(.roundedBorder)

            HStack(spacing: 8) {
                if !store.accountSession.isLoggedIn {
                    TextField(l10n.t("你的称呼", "Your Name"), text: $collabGuestName)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 150)
                }
                AsyncActionButton(variant: .bordered, controlSize: .regular, disabled: collabInviteInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isLoading) {
                    await performInspectCollab()
                } label: {
                    Label(l10n.t("识别邀请", "Check Invite"), systemImage: "magnifyingglass")
                }
                Spacer()
            }

            if let info = collabInspectInfo {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 6) {
                        Image(systemName: "desktopcomputer")
                            .foregroundStyle(AppTheme.accent)
                        Text(l10n.t(
                            "发起人：\(info.inviterUsername) · \(info.hostDeviceName) (\(info.hostPlatform))",
                            "Host: \(info.inviterUsername) · \(info.hostDeviceName) (\(info.hostPlatform))"
                        ))
                        .font(.callout.weight(.medium))
                    }
                    HStack(spacing: 8) {
                        AsyncActionButton(variant: .prominent, controlSize: .regular, disabled: isLoading) {
                            await performAcceptCollabAndStream(info)
                        } label: {
                            Label(l10n.t("接受并连接", "Accept & Connect"), systemImage: "play.display")
                        }
                        Button(l10n.t("取消", "Cancel")) {
                            collabInspectInfo = nil
                        }
                        .buttonStyle(.bordered)
                        .disabled(isLoading)
                    }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(AppTheme.accent.opacity(0.08)))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(AppTheme.accent.opacity(0.24), lineWidth: 1))
            }
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color(nsColor: .controlBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(AppTheme.subtleBorder, lineWidth: 1))
    }

    // MARK: - Actions

    private func creds() -> (String, String)? {
        let s = store.accountSession
        guard !s.token.isEmpty else { return nil }
        return (s.serverUrl, s.token)
    }

    private func copyText(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        infoMsg = l10n.t("邀请内容已复制到剪贴板，直接发给好友即可。", "Invite copied to clipboard.")
    }

    private func refreshCollab(silent: Bool = false) async {
        if !silent { isLoading = true }
        defer { if !silent { isLoading = false } }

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

        store.activeRemoteAssistName = activeCollabRoom?.name
        store.reconcileEphemeralCollabCert(activeCollabRoom: activeCollabRoom)
    }

    private func performCreateCollab() async {
        guard let (url, tok) = creds() else {
            errorMsg = l10n.t("发起远程协助需先登录 NodeDeck 账号", "Sign in required to host assistance")
            return
        }
        isLoading = true; errorMsg = nil
        defer { isLoading = false }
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
            await refreshCollab()
        } catch {
            errorMsg = error.localizedDescription
        }
    }

    private func performInspectCollab(rawOverride: String? = nil, serverOverride: String? = nil) async {
        let raw = (rawOverride ?? collabInviteInput).trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parsed = CoopRoomClient.parseInviteLink(raw) else {
            errorMsg = l10n.t("无法识别邀请内容，请确认包含完整链接或以 C- 开头的协作口令。", "Invalid invite link or code.")
            return
        }
        let srv = serverOverride ?? parsed.serverUrl
        isLoading = true; errorMsg = nil
        defer { isLoading = false }
        do {
            collabInspectInfo = try await CoopRoomClient.inspectCollab(serverURL: srv, inviteCode: parsed.code)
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
        let devName = Host.current().localizedName ?? "Mac-Assist"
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
                errorMsg = l10n.t("服务器未返回协助会话信息", "Missing session response")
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
            await refreshCollab()
            await waitAndLaunchCollabStream(rm)
        } catch {
            errorMsg = error.localizedDescription
        }
    }

    private func launchActiveCollabStream(_ rm: CoopRoom) {
        Task {
            isLoading = true
            errorMsg = nil
            defer { isLoading = false }
            await waitAndLaunchCollabStream(rm)
        }
    }

    /// Waits for the isolated `10.100.x.0/24` EasyTier collab tunnel and completes zero-restart
    /// standard Moonlight PIN pairing (`POST /api/pin` on Host, ~0.5s) before opening the stream!
    private func waitAndLaunchCollabStream(_ rm: CoopRoom) async {
        let hostIp = rm.host?.virtualIp.isEmpty == false
            ? rm.host!.virtualIp
            : (rm.mesh.subnet.replacingOccurrences(of: ".0/24", with: "") + ".1")
        let myIp = rm.myVirtualIp.isEmpty
            ? (rm.mesh.subnet.replacingOccurrences(of: ".0/24", with: "") + ".2")
            : rm.myVirtualIp
        let httpPort = rm.hostSunshineHttpPort > 0 ? rm.hostSunshineHttpPort : 47989
        let collabPin = SunshineClient.deriveCollabPin(
            roomId: rm.id,
            networkSecret: rm.mesh.networkSecret,
            peerVirtualIp: myIp
        )

        var pairedReady = false
        var reachedHostUnpaired = false
        var pinAttempts = 0
        for attempt in 1...18 {
            let elapsed = attempt * 2 - 1
            if reachedHostUnpaired {
                infoMsg = l10n.t(
                    "已连通对方主机（\(hostIp)），正在完成无重启加密配对（\(elapsed)s）…",
                    "Connected to host (\(hostIp)), completing live encrypted pairing (\(elapsed)s)…"
                )
            } else {
                infoMsg = l10n.t(
                    "正在建立安全协助隧道并等待对方主机就绪（\(elapsed)s）…",
                    "Establishing isolated tunnel & waiting for host (\(elapsed)s)…"
                )
            }
            if let serverInfo = try? await SunshineClient.shared.fetchServerInfo(address: hostIp, httpPort: httpPort) {
                if serverInfo.pairStatus {
                    pairedReady = true
                    break
                } else {
                    reachedHostUnpaired = true
                    // Trigger standard zero-restart Moonlight PIN handshake; Host daemon approves via /api/pin in ~0.3s!
                    if pinAttempts < 3 {
                        pinAttempts += 1
                        if (try? await SunshineClient.shared.pairWithPin(address: hostIp, httpPort: httpPort, pin: collabPin)) != nil {
                            pairedReady = true
                            break
                        }
                    }
                }
            }
            try? await Task.sleep(for: .milliseconds(1200))
        }

        guard pairedReady else {
            errorMsg = reachedHostUnpaired
                ? l10n.t(
                    "已连通对方临时隧道（\(hostIp)），但对方主机临时授权证书仍在重载中。请稍等片刻后点击「连接远程桌面」重试。",
                    "Reached host (\(hostIp)) but ephemeral pairing cert is still reloading. Wait a moment and click Connect again."
                )
                : l10n.t(
                    "暂未连通对方协助隧道（\(hostIp):\(httpPort)）。请确认双方 NodeDeck 在线且已启用组网，稍后点击「连接远程桌面」重试。",
                    "Could not reach collab host (\(hostIp):\(httpPort)) yet. Ensure both sides are online and try Connect again."
                )
            return
        }

        infoMsg = l10n.t("临时加密隧道与单次授权已就绪，正在打开对方远程桌面…", "Tunnel & ephemeral authorization ready, opening desktop…")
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
        store.activeRemoteAssistName = nil
        store.reconcileEphemeralCollabCert(activeCollabRoom: nil)
        infoMsg = l10n.t("已断开临时协助并收回全部控制权。", "Session ended and control revoked.")
        await refreshCollab()
    }
}
