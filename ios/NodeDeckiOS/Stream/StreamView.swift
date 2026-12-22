import SwiftUI
import UIKit

struct StreamView: View {
    let target: ActiveStreamTarget
    let onDismiss: () -> Void

    @EnvironmentObject var store: AppStore
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var session = MoonlightStreamSession()
    @State private var isPanelOpen = false
    @State private var showShortcutBar = false
    @State private var showSoftwareKeyboard = false
    @State private var showDisconnectConfirm = false
    @State private var showRememberPasswordBanner = false
    @State private var hasHandledRememberPrompt = false

    // Edge-docked draggable floating orb state (aligned with macOS, persisted)
    @State private var dockedRight: Bool = {
        if UserDefaults.standard.object(forKey: "nodedeck.ios.streamOrbDockedRight") == nil { return true }
        return UserDefaults.standard.bool(forKey: "nodedeck.ios.streamOrbDockedRight")
    }()
    @State private var orbYRatio: CGFloat = {
        let v = UserDefaults.standard.double(forKey: "nodedeck.ios.streamOrbYRatio")
        return (v >= 0.08 && v <= 0.92) ? CGFloat(v) : 0.28
    }()
    @State private var dragOffset: CGSize = .zero
    @State private var didDragOrb = false
    private let orbSize: CGFloat = 46

    private var remoteIsMacOS: Bool {
        let p = target.host.platform.lowercased()
        if p.contains("mac") || p.contains("darwin") { return true }
        return p.isEmpty && target.host.alias.lowercased().contains("mac")
    }

    private func resolvedSwapCmdToCtrl() -> Bool {
        let key = remoteIsMacOS ? "nodedeck.ios.swapCmdToCtrl.mac" : "nodedeck.ios.swapCmdToCtrl.pc"
        if UserDefaults.standard.object(forKey: key) != nil {
            return UserDefaults.standard.bool(forKey: key)
        }
        // Smart OS-aware default: iPadOS -> macOS stays native ⌘; iPadOS -> Windows/Linux maps ⌘ -> Ctrl.
        return remoteIsMacOS ? false : store.swapCmdToCtrl
    }

    private func performFinalStop() {
        let hostForRevoke = target.host
        store.clearLocalSunshineBusy(for: hostForRevoke.id)
        session.stop(quitRemoteApp: true) { [store] in
            await store.revokeEphemeralHostAuthAsync(for: hostForRevoke)
        }
    }

    var body: some View {
        GeometryReader { geo in
            ZStack {
                Color.black.ignoresSafeArea()

                StreamSurfaceRepresentable(
                    displayLayer: session.displayLayer,
                    videoWidth: session.actualVideoWidth,
                    videoHeight: session.actualVideoHeight,
                    inputMode: session.inputMode,
                    swapCmdToCtrl: session.swapCmdToCtrl,
                    relativeMouseEnabled: session.relativeMouseEnabled,
                    isStreaming: session.state == .streaming,
                    showShortcutBar: showShortcutBar,
                    showSoftwareKeyboard: $showSoftwareKeyboard
                )
                .ignoresSafeArea()

                // Clean forehead: optional pinned HUD (off by default), transient latency-first toast, and bottom shortcut bar
                VStack(spacing: 0) {
                    if case .streaming = session.state {
                        if session.showPerformanceHUD {
                            HStack {
                                Spacer()
                                perfMetricsPill
                                    .onTapGesture { session.showPerformanceHUD = false }
                                Spacer()
                            }
                            .padding(.top, 10)
                            .padding(.horizontal, 14)
                        }

                        if showRememberPasswordBanner {
                            HStack(spacing: 10) {
                                Image(systemName: "key.fill")
                                    .foregroundStyle(AppTheme.accent)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(L("Connected! Remember access password?", "已连通，是否记住此主机访问密码？"))
                                        .font(.system(size: 12.5, weight: .semibold))
                                        .foregroundStyle(.white)
                                    Text(L("Future connections will be seamless.", "记住后下次将无感直连；选「仅本次」断开后收回权限。"))
                                        .font(.system(size: 11))
                                        .foregroundStyle(.white.opacity(0.75))
                                }
                                Spacer(minLength: 6)
                                Button(L("One-Time", "仅本次")) {
                                    showRememberPasswordBanner = false
                                    hasHandledRememberPrompt = true
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                Button(L("Remember", "记住密码")) {
                                    showRememberPasswordBanner = false
                                    hasHandledRememberPrompt = true
                                    store.rememberHostAuth(
                                        for: target.host,
                                        peerHost: target.peerClipboardHost,
                                        peerPort: target.peerClipboardPort,
                                        meshToken: target.peerClipboardToken,
                                        clientToken: target.peerClientToken
                                    )
                                }
                                .buttonStyle(.borderedProminent)
                                .tint(AppTheme.accent)
                                .controlSize(.small)
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)
                            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(.white.opacity(0.22), lineWidth: 0.8))
                            .padding(.top, 10)
                            .padding(.horizontal, 16)
                            .transition(.move(edge: .top).combined(with: .opacity))
                        }

                        if let pending = session.pendingQualityDowngrade {
                            VStack(spacing: 8) {
                                HStack(spacing: 8) {
                                    Image(systemName: "waveform.path.ecg")
                                        .font(.system(size: 13, weight: .semibold))
                                        .foregroundStyle(AppTheme.warning)
                                    Text(L(
                                        "Network issue (\(pending.reason)): lower to \(pending.shortLabel)?",
                                        "网络波动（\(pending.reason)）：建议降为 \(pending.shortLabel)？"
                                    ))
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(.white)
                                    .lineLimit(2)
                                }
                                HStack(spacing: 8) {
                                    Button(L("Downgrade", "降级")) {
                                        session.acceptPendingDowngrade(alwaysAuto: false)
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .tint(AppTheme.accent)
                                    .controlSize(.small)

                                    Button(L("Keep Original", "保持原画")) {
                                        session.declinePendingDowngrade()
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)

                                    Button(L("Auto Next Time", "以后自动")) {
                                        session.acceptPendingDowngrade(alwaysAuto: true)
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                }
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)
                            .background(.ultraThinMaterial.opacity(0.95), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(.white.opacity(0.22), lineWidth: 0.8))
                            .padding(.top, 10)
                            .padding(.horizontal, 16)
                            .transition(.move(edge: .top).combined(with: .opacity))
                        }

                        if let notice = session.adaptiveQualityNotice {
                            HStack(spacing: 6) {
                                Image(systemName: "bolt.horizontal.circle.fill")
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(AppTheme.warning)
                                Text(notice)
                                    .font(.system(size: 11.5, weight: .medium))
                                    .foregroundStyle(.white.opacity(0.95))
                                    .lineLimit(2)
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .background(.ultraThinMaterial.opacity(0.92), in: Capsule())
                            .overlay(Capsule().stroke(.white.opacity(0.18), lineWidth: 0.6))
                            .padding(.top, 10)
                            .padding(.horizontal, 16)
                            .transition(.move(edge: .top).combined(with: .opacity))
                        }
                    }

                    Spacer()

                    if showShortcutBar {
                        quickShortcutBar
                            .padding(.horizontal, 12)
                            .padding(.bottom, 8)
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                    }
                }
                .animation(.easeOut(duration: 0.22), value: session.adaptiveQualityNotice)

                // Connection / Disconnection center overlay (above HUD VStack so Cancel/Retry/Close are always interactive)
                if case .connecting(let message) = session.state {
                    statusOverlay(isError: false, title: session.streamTitle, message: message)
                } else if case .disconnected(let message) = session.state {
                    statusOverlay(
                        isError: true,
                        title: L("Disconnected", "已断开连接"),
                        message: message ?? L("Stream ended.", "串流已结束。")
                    )
                }

                // Edge-docked draggable floating orb
                floatingEdgeOrb(in: geo.size)
            }
        }
        .statusBarHidden(true)
        .persistentSystemOverlays(.hidden)
        .onAppear {
            UIApplication.shared.isIdleTimerDisabled = true
            store.activeStreamSession = session
            session.swapCmdToCtrl = resolvedSwapCmdToCtrl()
            session.start(target: target)
        }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
            if store.activeStreamSession === session {
                store.activeStreamSession = nil
            }
            performFinalStop()
        }
        .onChange(of: scenePhase) { _, newPhase in
            if newPhase == .background {
                let shouldTeardown: Bool
                switch session.state {
                case .streaming, .connecting:
                    shouldTeardown = true
                case .idle, .disconnected:
                    shouldTeardown = session.hasPendingDisplayOrSessionTeardown
                }
                if shouldTeardown {
                    performFinalStop()
                }
            }
        }
        .onChange(of: session.swapCmdToCtrl) { _, newVal in
            let key = remoteIsMacOS ? "nodedeck.ios.swapCmdToCtrl.mac" : "nodedeck.ios.swapCmdToCtrl.pc"
            UserDefaults.standard.set(newVal, forKey: key)
            if !remoteIsMacOS {
                store.swapCmdToCtrl = newVal
            }
        }
        .onChange(of: session.inputMode) { _, newVal in
            store.defaultInputMode = newVal
        }
        .onChange(of: session.autoQualityAdaptEnabled) { _, newVal in
            store.updateHost(id: target.host.id) { $0.latencyFirst = newVal }
        }
        .onChange(of: session.state) { _, newState in
            if newState == .streaming && target.isEphemeralAuth && !hasHandledRememberPrompt && !target.peerClientToken.isEmpty {
                showRememberPasswordBanner = true
            }
        }
        .alert(
            L("End Stream Session", "结束串流"),
            isPresented: $showDisconnectConfirm
        ) {
            Button(L("Disconnect", "断开连接"), role: .destructive) {
                performFinalStop()
                onDismiss()
            }
            Button(L("Cancel", "取消"), role: .cancel) {}
        } message: {
            Text(L("Disconnects the remote stream and releases the Sunshine host session cleanly so other devices can connect immediately.", "断开当前远程桌面连接并自动释放远端 Sunshine 会话，避免主机残留占用状态。"))
        }
    }

    // MARK: - Top Transport & Telemetry Pills

    private var statusColor: Color {
        switch session.state {
        case .streaming: return AppTheme.online
        case .connecting: return AppTheme.warning
        case .disconnected, .idle: return AppTheme.offline
        }
    }

    private var perfMetricsPill: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(AppTheme.online)
                .frame(width: 7, height: 7)
            Text(session.routeLabel)
                .fontWeight(.semibold)
                .foregroundStyle(session.routeLabel == "LAN" || session.routeLabel.contains("P2P") ? AppTheme.online : .cyan)
            Text("·").foregroundStyle(.white.opacity(0.45))
            Text("\(session.stats.fps) FPS").fontWeight(.semibold)
            Text("·").foregroundStyle(.white.opacity(0.45))
            Text(String(format: "%.1f Mbps", session.stats.bitrateMbps))
            if session.stats.networkRttMs > 0 {
                Text("·").foregroundStyle(.white.opacity(0.45))
                Text("\(session.stats.networkRttMs) ms")
            }
            if session.stats.hostLatencyMs > 0 {
                Text("·").foregroundStyle(.white.opacity(0.45))
                Text(String(format: "Host %.1fms", session.stats.hostLatencyMs))
            }
        }
        .font(.system(size: 11, weight: .medium, design: .monospaced))
        .foregroundStyle(.white.opacity(0.92))
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(.ultraThinMaterial.opacity(0.85), in: Capsule())
        .overlay(Capsule().stroke(.white.opacity(0.14), lineWidth: 0.5))
    }

    // MARK: - Edge-Docked Floating Orb & Control Panel (1:1 macOS Parity)

    private func floatingEdgeOrb(in size: CGSize) -> some View {
        let isExpanded = isPanelOpen || dragOffset != .zero
        let clampedY = min(max(52, size.height * orbYRatio + dragOffset.height), max(52, size.height - 52))
        let baseX: CGFloat = dockedRight
            ? (isExpanded ? size.width - (orbSize / 2 + 12) : size.width - 10)
            : (isExpanded ? (orbSize / 2 + 12) : 10)

        let orb = Button {
            if didDragOrb {
                didDragOrb = false
                return
            }
            isPanelOpen.toggle()
        } label: {
            ZStack {
                Circle()
                    .fill(.ultraThinMaterial)
                    .overlay(Circle().stroke(Color.white.opacity(isExpanded ? 0.35 : 0.22), lineWidth: 1))
                    .shadow(color: .black.opacity(0.42), radius: 8, y: 2)

                VStack(spacing: 2) {
                    Image(systemName: isPanelOpen ? "xmark" : "slider.horizontal.3")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.white)
                    Circle()
                        .fill(statusColor)
                        .frame(width: 5.5, height: 5.5)
                }
            }
            .frame(width: orbSize, height: orbSize)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .simultaneousGesture(
            DragGesture(minimumDistance: 8, coordinateSpace: .global)
                .onChanged { value in
                    didDragOrb = true
                    dragOffset = value.translation
                }
                .onEnded { value in
                    let finalX = baseX + value.translation.width
                    let finalY = clampedY
                    let newDockedRight = finalX >= size.width / 2
                    let newYRatio = min(max(0.08, finalY / max(1, size.height)), 0.92)
                    UserDefaults.standard.set(newDockedRight, forKey: "nodedeck.ios.streamOrbDockedRight")
                    UserDefaults.standard.set(Double(newYRatio), forKey: "nodedeck.ios.streamOrbYRatio")
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.82)) {
                        dockedRight = newDockedRight
                        orbYRatio = newYRatio
                        dragOffset = .zero
                    }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                        didDragOrb = false
                    }
                }
        )
        .popover(isPresented: $isPanelOpen, arrowEdge: dockedRight ? .trailing : .leading) {
            floatingControlPanel
                .presentationCompactAdaptation(.popover)
        }

        return orb
            .offset(
                x: (baseX + dragOffset.width) - size.width / 2,
                y: clampedY - size.height / 2
            )
    }

    private var floatingControlPanel: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 8) {
                    Circle().fill(statusColor).frame(width: 8, height: 8)
                    Text(session.streamTitle)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                    Spacer()
                    Button { isPanelOpen = false } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }

                // 8-Cell Telemetry Grid + Pin HUD
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Label(L("Telemetry", "性能监测"), systemImage: "gauge.with.dots.needle.67percent")
                            .font(.caption.weight(.semibold))
                        Spacer()
                        Toggle(L("Pin HUD", "常驻浮窗"), isOn: $session.showPerformanceHUD)
                            .labelsHidden()
                            .scaleEffect(0.8)
                    }

                    LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 6) {
                        statCell("FPS", "\(session.stats.fps) / \(session.targetFPS)")
                        statCell(L("Bitrate", "码率"), String(format: "%.1f Mbps", session.stats.bitrateMbps))
                        statCell(L("Resolution", "分辨率"), session.stats.resolution)
                        statCell(L("Codec", "编码"), session.stats.codec)
                        statCell(L("Network RTT", "网络 RTT"), session.stats.networkRttMs > 0 ? "\(session.stats.networkRttMs) ms (±\(session.stats.networkJitterMs))" : "—")
                        statCell(L("Route", "传输路径"), session.routeLabel)
                        statCell(L("Host Encode", "主机编码"), session.stats.hostLatencyMs > 0 ? String(format: "%.1f ms", session.stats.hostLatencyMs) : "—")
                        statCell(L("Renderer", "渲染状态"), session.stats.rendererStatus)
                    }
                }
                .padding(10)
                .background(Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))

                // Wireless Secondary Display live placement selector
                if session.isExtendedSecondaryDisplay {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Label(L("Side Display Placement", "无线副屏方位"), systemImage: "display.2")
                                .font(.caption.weight(.semibold))
                            Spacer()
                            Text(session.secondaryDisplayPlacement.label)
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(AppTheme.accent)
                        }
                        HStack(spacing: 6) {
                            ForEach(SecondaryDisplayPlacement.allCases) { pos in
                                Button {
                                    session.updateSecondaryDisplayPlacement(pos)
                                } label: {
                                    Text(pos.label)
                                        .font(.caption2.weight(.medium))
                                        .frame(maxWidth: .infinity)
                                }
                                .buttonStyle(.borderedProminent)
                                .tint(session.secondaryDisplayPlacement == pos ? AppTheme.accent : Color.secondary.opacity(0.22))
                                .controlSize(.small)
                                .disabled(session.isUpdatingPlacement)
                            }
                        }
                    }
                    .padding(8)
                    .background(Color.secondary.opacity(0.10), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                }

                // Input & Display Quick Controls
                HStack(spacing: 8) {
                    Button {
                        session.inputMode = (session.inputMode == .trackpad) ? .directTouch : .trackpad
                    } label: {
                        Label(
                            session.inputMode == .trackpad ? L("Trackpad", "触控板") : L("Direct Touch", "直接点击"),
                            systemImage: session.inputMode == .trackpad ? "hand.draw" : "hand.point.up.left"
                        )
                        .font(.caption.weight(.medium))
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)

                    Button {
                        isPanelOpen = false
                        showSoftwareKeyboard.toggle()
                    } label: {
                        Label(L("Keyboard", "键盘"), systemImage: "keyboard")
                            .font(.caption.weight(.medium))
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                }

                HStack(spacing: 8) {
                    Button {
                        withAnimation(.spring(duration: 0.25)) { showShortcutBar.toggle() }
                    } label: {
                        Label(L("Shortcut Bar", "快捷键栏"), systemImage: "command")
                            .font(.caption.weight(.medium))
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(showShortcutBar ? AppTheme.accent : Color.secondary.opacity(0.35))

                    Button {
                        session.isMuted.toggle()
                    } label: {
                        Image(systemName: session.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                            .font(.caption.weight(.semibold))
                            .frame(width: 22)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(session.isMuted ? AppTheme.warning : Color.secondary.opacity(0.35))

                    if session.canTogglePrivacyScreen {
                        Button {
                            session.togglePrivacyScreen()
                        } label: {
                            Label(
                                session.isPrivacyScreenEnabled ? L("Privacy On", "隐私屏已开") : L("Privacy Screen", "隐私屏"),
                                systemImage: session.isPrivacyScreenEnabled ? "eye.slash.fill" : "eye.slash"
                            )
                            .font(.caption.weight(.medium))
                            .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(session.isPrivacyScreenEnabled ? AppTheme.warning : Color.secondary.opacity(0.35))
                        .disabled(session.state != .streaming || session.isTogglingPrivacyScreen)
                    }
                }

                Toggle(L("Latency-First Quality Monitor", "延迟优先 · 卡顿检测提醒"), isOn: $session.autoQualityAdaptEnabled)
                    .font(.caption)

                if session.autoQualityAdaptEnabled {
                    Toggle(L("Auto-Downgrade Without Asking", "自动降画质免询问"), isOn: $session.autoDowngradeWithoutAsking)
                        .font(.caption)
                }

                Toggle(L("Map ⌘ to Ctrl (keep ⌃)", "⌘ 映射为 Ctrl（保留 ⌃ 键）"), isOn: $session.swapCmdToCtrl)
                    .font(.caption)

                Toggle(L("Relative Mouse Lock", "相对鼠标锁定"), isOn: $session.relativeMouseEnabled)
                    .font(.caption)

                // Seamless Bidirectional Clipboard Sync
                if session.canSyncClipboard {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Label(L("Seamless Clipboard Sync", "剪贴板无感同步"), systemImage: "doc.on.clipboard")
                                .font(.caption.weight(.semibold))
                            Spacer()
                            Toggle("", isOn: $session.clipboardAutoSync)
                                .labelsHidden()
                                .scaleEffect(0.82)
                        }
                        if session.clipboardAutoSync, let msg = session.clipboardStatusMessage {
                            Text(msg)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    .padding(10)
                    .background(Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }

                // Resolution & Refresh Rate Switcher
                VStack(alignment: .leading, spacing: 6) {
                    Text(L("Resolution", "切换分辨率"))
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 4) {
                            ForEach(StreamResolutionPreset.allCases) { preset in
                                let dims = preset.dimensions
                                let active = session.targetWidth == dims.width && session.targetHeight == dims.height
                                Button(preset.rawValue) {
                                    store.updateHost(id: target.host.id) { $0.resolution = preset }
                                    session.switchResolution(preset)
                                }
                                .buttonStyle(.bordered)
                                .tint(active ? AppTheme.accent : .secondary)
                                .controlSize(.small)
                            }
                        }
                    }

                    Text(L("Refresh Rate", "刷新率"))
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 4) {
                            ForEach(StreamRefreshRate.allCases) { rate in
                                let active = session.targetFPS == rate.fps
                                Button(rate.label) {
                                    store.updateHost(id: target.host.id) { $0.refreshRate = rate }
                                    session.switchRefreshRate(rate)
                                }
                                .buttonStyle(.bordered)
                                .tint(active ? AppTheme.accent : .secondary)
                                .controlSize(.small)
                            }
                        }
                    }
                }

                Divider()

                HStack(spacing: 8) {
                    Button("Ctrl+Alt+Del") {
                        session.sendCtrlAltDel()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    Button(L("Reconnect", "重连")) {
                        session.reconnect()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    Spacer()

                    Button(L("Disconnect", "断开")) {
                        isPanelOpen = false
                        // Wait for UIKit popover dismissal before presenting the alert to avoid presentation collisions on iPadOS.
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                            showDisconnectConfirm = true
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                    .controlSize(.small)
                }
            }
            .padding(14)
        }
        .frame(width: 356, height: 530)
    }

    private func statCell(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
            Text(value)
                .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
    }

    // MARK: - Quick Shortcut Bar

    private var quickShortcutBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                shortcutChip("Esc") { LimelightLifecycle.shared.tapKey(vk: 0x1B) }
                shortcutChip("Tab") { LimelightLifecycle.shared.tapKey(vk: 0x09) }
                if remoteIsMacOS {
                    shortcutChip("⌘C") { LimelightLifecycle.shared.tapCombo(modifierVK: 0x5B, modifierBit: Int8(MODIFIER_META), modifierExtended: true, keyVK: 0x43) }
                    shortcutChip("⌘V") { LimelightLifecycle.shared.tapCombo(modifierVK: 0x5B, modifierBit: Int8(MODIFIER_META), modifierExtended: true, keyVK: 0x56) }
                    shortcutChip("⌘Z") { LimelightLifecycle.shared.tapCombo(modifierVK: 0x5B, modifierBit: Int8(MODIFIER_META), modifierExtended: true, keyVK: 0x5A) }
                    shortcutChip("⌘Space") { LimelightLifecycle.shared.tapCombo(modifierVK: 0x5B, modifierBit: Int8(MODIFIER_META), modifierExtended: true, keyVK: 0x20) }
                    shortcutChip("⌃C") { LimelightLifecycle.shared.tapCombo(modifierVK: 0xA2, modifierBit: Int8(MODIFIER_CTRL), keyVK: 0x43) }
                } else {
                    shortcutChip("Win") { LimelightLifecycle.shared.tapKey(vk: 0x5B, extended: true) }
                    shortcutChip("Ctrl+C") { LimelightLifecycle.shared.tapCombo(modifierVK: 0xA2, modifierBit: Int8(MODIFIER_CTRL), keyVK: 0x43) }
                    shortcutChip("Ctrl+V") { LimelightLifecycle.shared.tapCombo(modifierVK: 0xA2, modifierBit: Int8(MODIFIER_CTRL), keyVK: 0x56) }
                    shortcutChip("Ctrl+Z") { LimelightLifecycle.shared.tapCombo(modifierVK: 0xA2, modifierBit: Int8(MODIFIER_CTRL), keyVK: 0x5A) }
                    shortcutChip("Alt+Tab") { LimelightLifecycle.shared.tapCombo(modifierVK: 0xA4, modifierBit: Int8(MODIFIER_ALT), keyVK: 0x09) }
                    shortcutChip("Ctrl+Alt+Del") { session.sendCtrlAltDel() }
                }
                Divider().frame(height: 18).overlay(.white.opacity(0.25))
                shortcutChip("←") { LimelightLifecycle.shared.tapKey(vk: 0x25, extended: true) }
                shortcutChip("↑") { LimelightLifecycle.shared.tapKey(vk: 0x26, extended: true) }
                shortcutChip("↓") { LimelightLifecycle.shared.tapKey(vk: 0x28, extended: true) }
                shortcutChip("→") { LimelightLifecycle.shared.tapKey(vk: 0x27, extended: true) }
                Divider().frame(height: 18).overlay(.white.opacity(0.25))
                shortcutChip(L("Right Click", "右键")) {
                    LimelightLifecycle.shared.sendMouseButton(button: Int32(BUTTON_RIGHT), pressed: true)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.04) {
                        LimelightLifecycle.shared.sendMouseButton(button: Int32(BUTTON_RIGHT), pressed: false)
                    }
                }
                shortcutChip("F11") { LimelightLifecycle.shared.tapKey(vk: 0x7A) }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
        .background(.ultraThinMaterial.opacity(0.92), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(.white.opacity(0.15), lineWidth: 0.5))
    }

    private func shortcutChip(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 12, weight: .semibold, design: .rounded))
                .foregroundStyle(.white)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(.white.opacity(0.14), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
    }

    // MARK: - Status Overlay

    private func statusOverlay(isError: Bool, title: String, message: String) -> some View {
        VStack(spacing: 14) {
            if isError {
                Image(systemName: "wifi.exclamationmark")
                    .font(.system(size: 36))
                    .foregroundStyle(AppTheme.warning)
            } else {
                ProgressView()
                    .scaleEffect(1.25)
                    .tint(AppTheme.accent)
            }
            Text(title)
                .font(.headline)
                .foregroundStyle(.white)
            Text(message)
                .font(.subheadline)
                .foregroundStyle(.white.opacity(0.78))
                .multilineTextAlignment(.center)
                .frame(maxWidth: 360)

            if isError {
                let lower = message.lowercased()
                if lower.contains("encoder") || lower.contains("capture") || lower.contains("display") || lower.contains("declined") {
                    Text(L("Check that the remote display is awake, or open Encoder settings to switch to Software (libx264) / VA-API.", "请确认远端屏幕未休眠；双显卡 Linux 主机请返回点击「编码器」切换为软编或 VA-API 后重试。"))
                        .font(.caption)
                        .foregroundStyle(AppTheme.warning)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 360)
                }
            }

            HStack(spacing: 12) {
                if isError {
                    Button {
                        session.reconnect()
                    } label: {
                        Label(L("Retry", "重试"), systemImage: "arrow.clockwise")
                            .fontWeight(.semibold)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(AppTheme.accent)
                }
                Button(role: .cancel) {
                    performFinalStop()
                    onDismiss()
                } label: {
                    Text(isError ? L("Close", "关闭") : L("Cancel", "取消"))
                }
                .buttonStyle(.bordered)
                .tint(.white)
            }
            .padding(.top, 4)
        }
        .padding(24)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).stroke(.white.opacity(0.16), lineWidth: 1))
        .padding()
    }
}
