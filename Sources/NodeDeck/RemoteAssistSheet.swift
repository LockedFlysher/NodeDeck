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

    @State private var collabShareText = ""
    @State private var collabInviteInput = ""
    @State private var collabGuestName = "协作者"
    @State private var collabInspectInfo: CollabInspectResponse?
    @State private var collabInspectServerUrl = CoopRoomClient.defaultControlPlaneURL
    @State private var maskCode = false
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

    private var activeHostCollab: CoopRoom? {
        guard let rm = activeCollabRoom, rm.myRole == "host" else { return nil }
        return rm
    }

    private var activeAssistantCollab: CoopRoom? {
        guard let rm = activeCollabRoom, rm.myRole != "host" else { return nil }
        return rm
    }

    private var localDeviceDisplayId: String {
        let vip = store.accountSession.virtualIp.trimmingCharacters(in: .whitespacesAndNewlines)
        if !vip.isEmpty { return vip }
        let dn = store.accountSession.deviceName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !dn.isEmpty { return dn }
        return Host.current().localizedName ?? "Mac"
    }

    private var localDeviceLabel: String {
        let dn = store.accountSession.deviceName.trimmingCharacters(in: .whitespacesAndNewlines)
        return dn.isEmpty ? (Host.current().localizedName ?? "Mac") : dn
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
                    .frame(maxWidth: 760, alignment: .leading)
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
                    .frame(maxWidth: 760, alignment: .leading)
                }

                ScrollView {
                    VStack(spacing: 16) {
                        thisDeviceCard
                        partnerConnectCard
                    }
                    .frame(maxWidth: 760, alignment: .leading)
                    .padding(.bottom, 16)
                }
            }
            .padding(24)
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

    private func formatAssistCode(_ code: String) -> String {
        let clean = code.trimmingCharacters(in: .whitespacesAndNewlines)
        if clean.count > 6, clean.hasPrefix("C-") {
            let body = String(clean.dropFirst(2))
            let mid = body.count / 2
            let left = body.prefix(mid)
            let right = body.suffix(body.count - mid)
            return "C-\(left) \(right)"
        }
        return clean
    }

    private var thisDeviceCard: some View {
        let hostRm = activeHostCollab
        let isHosting = hostRm != nil
        let who = store.accountSession.effectiveDisplayName.isEmpty
            ? (hostRm?.ownerUsername ?? store.accountSession.username)
            : store.accountSession.effectiveDisplayName
        let shareStr: String = {
            if let rm = hostRm {
                if !collabShareText.isEmpty { return collabShareText }
                return "嘿，我是 \(who)，邀请你通过 NodeDeck 临时远程协助我的电脑。\n协作口令：\(rm.roomCode)"
            }
            return ""
        }()

        let allowBinding = Binding<Bool>(
            get: { isHosting },
            set: { newVal in
                guard !isLoading else { return }
                Task {
                    if newVal {
                        await performCreateCollab()
                    } else if let rm = activeHostCollab {
                        await performEndCollab(rm.id)
                    }
                }
            }
        )

        return VStack(alignment: .leading, spacing: 18) {
            HStack(alignment: .center) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(l10n.t("本设备", "This Device"))
                        .font(.system(size: 16, weight: .semibold))
                    Text(localDeviceLabel)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if store.accountSession.isLoggedIn {
                    HStack(spacing: 8) {
                        Text(l10n.t("允许他人远程协助", "Allow Remote Assistance"))
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        Toggle("", isOn: allowBinding)
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .tint(AppTheme.accent)
                            .disabled(isLoading)
                    }
                } else {
                    Button(l10n.t("登录后可发起被协助", "Sign in to Host")) {
                        store.activeDestination = .account
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }

            Divider()

            HStack(alignment: .top, spacing: 28) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(l10n.t("本设备标识", "Device Address"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(localDeviceDisplayId)
                        .font(.system(size: 24, weight: .bold, design: .monospaced))
                        .textSelection(.enabled)
                    Text(l10n.t("独立加密临时通道", "Isolated temporary channel"))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .frame(minWidth: 180, alignment: .leading)

                VStack(alignment: .leading, spacing: 6) {
                    Text(l10n.t("临时协助口令 · 断开后自动失效", "Temporary Code · Auto-revokes on disconnect"))
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    HStack(spacing: 10) {
                        if let rm = hostRm {
                            Text(maskCode ? "C-•••• ••••" : formatAssistCode(rm.roomCode))
                                .font(.system(size: 24, weight: .bold, design: .monospaced))
                                .foregroundStyle(AppTheme.accent)
                                .textSelection(.enabled)

                            Button {
                                maskCode.toggle()
                            } label: {
                                Image(systemName: maskCode ? "eye" : "eye.slash")
                                    .font(.system(size: 13))
                            }
                            .buttonStyle(.borderless)
                            .help(l10n.t("显示/隐藏口令", "Show/Hide Code"))

                            Button {
                                Task {
                                    await performEndCollab(rm.id)
                                    await performCreateCollab()
                                }
                            } label: {
                                Image(systemName: "arrow.clockwise")
                                    .font(.system(size: 13))
                            }
                            .buttonStyle(.borderless)
                            .disabled(isLoading)
                            .help(l10n.t("刷新临时口令", "Regenerate Code"))

                            Spacer(minLength: 8)

                            Button {
                                copyText(shareStr)
                            } label: {
                                Label(l10n.t("复制并分享", "Copy & Share"), systemImage: "doc.on.doc")
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(AppTheme.accent)
                            .controlSize(.regular)
                        } else {
                            Text(l10n.t("未开启", "Disabled"))
                                .font(.system(size: 22, weight: .semibold, design: .monospaced))
                                .foregroundStyle(.tertiary)
                            Spacer(minLength: 8)
                            if store.accountSession.isLoggedIn {
                                AsyncActionButton(variant: .bordered, controlSize: .regular, disabled: isLoading) {
                                    await performCreateCollab()
                                } label: {
                                    Label(l10n.t("生成临时口令", "Generate Code"), systemImage: "key.fill")
                                }
                            }
                        }
                    }

                    Text(isHosting
                         ? l10n.t("将口令或邀请链接发给好友，对方免账号即可协助本机", "Share the code or link; friends can connect even without an account")
                         : l10n.t("开启右上角开关后即刻生成一次性协助口令", "Turn on the switch above to generate a one-time code"))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            if let rm = hostRm {
                HStack(spacing: 8) {
                    if let peer = rm.collabPeer {
                        Circle().fill(Color.green).frame(width: 8, height: 8)
                        Text(l10n.t("已接入：\(peer.displayName) (\(peer.deviceName))", "Connected: \(peer.displayName) (\(peer.deviceName))"))
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.green)
                    } else {
                        ProgressView().controlSize(.mini)
                        Text(l10n.t("等待好友接入…", "Waiting for partner to connect…"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    AsyncActionButton(variant: .destructiveProminent, controlSize: .small, disabled: isLoading) {
                        await performEndCollab(rm.id)
                    } label: {
                        Text(l10n.t("断开并回收权限", "Disconnect & Revoke"))
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.green.opacity(0.07)))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(Color.green.opacity(0.28), lineWidth: 1))
            }
        }
        .padding(20)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color(nsColor: .controlBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(isHosting ? AppTheme.accent.opacity(0.45) : AppTheme.subtleBorder, lineWidth: 1))
    }

    private var partnerConnectCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 3) {
                Text(l10n.t("远控伙伴设备", "Connect to Partner Device"))
                    .font(.system(size: 16, weight: .semibold))
                Text(l10n.t("输入伙伴的协助口令或粘贴分享链接即可发起临时协助（免账号可用）", "Enter a partner's temporary code or invite link (no account required)"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if let active = activeAssistantCollab {
                HStack(spacing: 10) {
                    Circle().fill(Color.green).frame(width: 8, height: 8)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(l10n.t("已连接到 \(active.ownerUsername) · \(active.host?.deviceName ?? active.roomCode)", "Connected to \(active.ownerUsername) · \(active.host?.deviceName ?? active.roomCode)"))
                            .font(.subheadline.weight(.semibold))
                        Text(active.roomCode)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    BriefBusyButton(prominent: true, busyDurationMs: 1200) {
                        launchActiveCollabStream(active)
                    } label: {
                        Label(l10n.t("打开远程桌面", "Open Desktop"), systemImage: "play.display")
                    }
                    .controlSize(.regular)
                    AsyncActionButton(variant: .destructiveProminent, controlSize: .regular, disabled: isLoading) {
                        await performEndCollab(active.id)
                    } label: {
                        Text(l10n.t("断开", "Disconnect"))
                    }
                }
                .padding(12)
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.green.opacity(0.07)))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(Color.green.opacity(0.32), lineWidth: 1))
            }

            VStack(alignment: .leading, spacing: 8) {
                Text(l10n.t("伙伴的协助口令或邀请链接", "Partner Code or Invite Link"))
                    .font(.caption)
                    .foregroundStyle(.secondary)

                HStack(spacing: 10) {
                    TextField(l10n.t("例如：C-XXXXXXXX 或粘贴完整邀请消息", "e.g. C-XXXXXXXX or paste invite link"), text: $collabInviteInput)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 14, design: .monospaced))
                        .onSubmit {
                            Task { await performInspectCollab() }
                        }

                    if !store.accountSession.isLoggedIn {
                        TextField(l10n.t("称呼", "Name"), text: $collabGuestName)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 110)
                    }

                    AsyncActionButton(variant: .prominent, controlSize: .regular, disabled: collabInviteInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isLoading) {
                        await performInspectCollab()
                    } label: {
                        Text(l10n.t("连接", "Connect"))
                            .frame(minWidth: 54)
                    }
                }
            }

            if let info = collabInspectInfo {
                HStack(spacing: 12) {
                    Image(systemName: "desktopcomputer")
                        .font(.title3)
                        .foregroundStyle(AppTheme.accent)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(l10n.t(
                            "\(info.inviterUsername) 的 \(info.hostDeviceName) (\(info.hostPlatform))",
                            "\(info.inviterUsername)'s \(info.hostDeviceName) (\(info.hostPlatform))"
                        ))
                        .font(.subheadline.weight(.semibold))
                        Text(l10n.t("口令 \(info.inviteCode) · 断开后权限立即收回", "Code \(info.inviteCode) · Auto-revokes on disconnect"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(l10n.t("取消", "Cancel")) {
                        collabInspectInfo = nil
                    }
                    .buttonStyle(.bordered)
                    .disabled(isLoading)

                    AsyncActionButton(variant: .prominent, controlSize: .regular, disabled: isLoading) {
                        await performAcceptCollabAndStream(info)
                    } label: {
                        Label(l10n.t("立即连接", "Connect Now"), systemImage: "play.display")
                    }
                }
                .padding(12)
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(AppTheme.accent.opacity(0.08)))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(AppTheme.accent.opacity(0.28), lineWidth: 1))
            }
        }
        .padding(20)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color(nsColor: .controlBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(AppTheme.subtleBorder, lineWidth: 1))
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
                note: "",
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
