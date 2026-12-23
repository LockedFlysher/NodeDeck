import SwiftUI

// MARK: - Edge-Docked Floating Control Orb & Stream HUD

struct StreamHUDView: View {
    @ObservedObject var session: StreamSession
    let onToggleFullscreen: () -> Void
    let onDisconnect: () -> Void

    @State private var isMenuOpen = false
    @State private var isHoveringOrb = false
    @State private var dockedRight: Bool = {
        if UserDefaults.standard.object(forKey: "nodedeck.streamOrbDockedRight") == nil { return true }
        return UserDefaults.standard.bool(forKey: "nodedeck.streamOrbDockedRight")
    }()
    @State private var orbYRatio: CGFloat = {
        let v = UserDefaults.standard.double(forKey: "nodedeck.streamOrbYRatio")
        return (v >= 0.08 && v <= 0.92) ? CGFloat(v) : 0.28
    }()
    @State private var dragOffset: CGSize = .zero
    @State private var didDragOrb = false

    private let orbSize: CGFloat = 44
    private let accentColor = Color(red: 0.24, green: 0.56, blue: 0.98)

    private var lang: StreamLanguage { session.lang }

    var body: some View {
        GeometryReader { geo in
            ZStack {
                StreamCanvasView(
                    displayLayer: session.displayLayer,
                    videoAspectRatio: CGFloat(session.stats.videoAspectRatio),
                    fillScreen: session.fillScreen,
                    swapCmdToCtrl: session.swapCmdToCtrl,
                    relativeMouseEnabled: session.relativeMouseEnabled,
                    onRelativeMouseChange: { enabled in
                        session.relativeMouseEnabled = enabled
                    },
                    onToggleSwapCmdToCtrl: {
                        session.swapCmdToCtrl.toggle()
                        session.showNotice(
                            session.swapCmdToCtrl
                                ? lang.t("⌘ → Ctrl 已开启（⌘C/V 直接复制粘贴，保留 ⌃）", "⌘ → Ctrl ON (keep ⌃ as Ctrl)")
                                : lang.t("⌘ → Ctrl 已关闭（原生 1:1 映射）", "⌘ → Ctrl OFF (Native 1:1)"),
                            autoDismissSeconds: 2.5
                        )
                    },
                    onToggleFullscreen: onToggleFullscreen,
                    onRequestDisconnect: onDisconnect
                )
                .ignoresSafeArea()

                // Connecting / Disconnected center overlay
                switch session.state {
                case .streaming:
                    EmptyView()
                case .connecting(let msg):
                    VStack(spacing: 12) {
                        ProgressView().controlSize(.large)
                        Text(msg)
                            .font(.callout)
                            .foregroundStyle(.white)
                        Button(lang.t("取消连接", "Cancel"), action: onDisconnect)
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .padding(.top, 4)
                    }
                    .padding(24)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .preferredColorScheme(.dark)
                case .disconnected(let reason):
                    VStack(spacing: 10) {
                        Image(systemName: "display.trianglebadge.exclamationmark")
                            .font(.system(size: 32))
                            .foregroundStyle(.secondary)
                        Text(lang.t("远程桌面已断开", "Stream Disconnected"))
                            .font(.headline)
                            .foregroundStyle(.white)
                        Text(reason)
                            .font(.callout)
                            .foregroundStyle(.white.opacity(0.85))
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: 440)
                        Button(lang.t("关闭窗口", "Close Window"), action: onDisconnect)
                            .buttonStyle(.borderedProminent)
                            .tint(accentColor)
                    }
                    .padding(24)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .preferredColorScheme(.dark)
                }

                // Non-blocking toast notice banner
                if let notice = session.streamNoticeMessage, !notice.isEmpty, session.state == .streaming {
                    VStack {
                        HStack(spacing: 10) {
                            Image(systemName: "bolt.horizontal.fill")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(accentColor)
                            Text(notice)
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(.white)
                            Button {
                                session.streamNoticeMessage = nil
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.system(size: 10, weight: .bold))
                                    .foregroundStyle(.white.opacity(0.75))
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(.ultraThinMaterial, in: Capsule())
                        .overlay(Capsule().stroke(Color.white.opacity(0.22), lineWidth: 1))
                        .shadow(color: .black.opacity(0.4), radius: 10, y: 3)
                        .padding(.top, 16)
                        .preferredColorScheme(.dark)
                        Spacer()
                    }
                    .transition(.move(edge: .top).combined(with: .opacity))
                    .animation(.easeOut(duration: 0.2), value: session.streamNoticeMessage)
                }

                // Always-present edge-docked floating Control Orb
                floatingEdgeOrb(in: geo.size)
            }
        }
        .background(Color.black)
        .frame(minWidth: 800, minHeight: 500)
    }

    private func floatingEdgeOrb(in size: CGSize) -> some View {
        let isExpanded = isHoveringOrb || isMenuOpen || dragOffset != .zero
        let clampedY = min(max(44, size.height * orbYRatio + dragOffset.height), max(44, size.height - 44))
        let baseX: CGFloat = dockedRight
            ? (isExpanded ? size.width - (orbSize / 2 + 10) : size.width - 6)
            : (isExpanded ? (orbSize / 2 + 10) : 6)

        // Attach hover/gesture/popover BEFORE offset so hit area is strictly limited to the 44x44 orb.
        let orbControl = Button {
            if didDragOrb {
                didDragOrb = false
                return
            }
            isMenuOpen.toggle()
        } label: {
            ZStack {
                Circle()
                    .fill(.ultraThinMaterial)
                    .overlay(
                        Circle()
                            .stroke(Color.white.opacity(isExpanded ? 0.35 : 0.2), lineWidth: 1)
                    )
                    .shadow(color: .black.opacity(0.4), radius: 8, y: 2)

                VStack(spacing: 2) {
                    Image(systemName: isMenuOpen ? "xmark" : "slider.horizontal.3")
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
        .onHover { hovering in
            withAnimation(.spring(response: 0.22, dampingFraction: 0.82)) {
                isHoveringOrb = hovering
            }
        }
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
                    UserDefaults.standard.set(newDockedRight, forKey: "nodedeck.streamOrbDockedRight")
                    UserDefaults.standard.set(Double(newYRatio), forKey: "nodedeck.streamOrbYRatio")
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
        .popover(isPresented: $isMenuOpen, arrowEdge: dockedRight ? .leading : .trailing) {
            floatingControlPanel
        }
        .help(lang.t("NodeDeck 串流控制球（可拖动停靠边缘）", "NodeDeck Stream Controls (drag to reposition along edge)"))

        return orbControl
            .offset(
                x: (baseX + dragOffset.width) - size.width / 2,
                y: clampedY - size.height / 2
            )
    }

    private var floatingControlPanel: some View {
        VStack(alignment: .leading, spacing: 12) {
            // Header
            HStack(spacing: 8) {
                Circle()
                    .fill(statusColor)
                    .frame(width: 8, height: 8)
                Text(session.streamTitle)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                Spacer()
                Button {
                    withAnimation(.spring(response: 0.22, dampingFraction: 0.85)) {
                        isMenuOpen = false
                    }
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.white.opacity(0.65))
                }
                .buttonStyle(.plain)
            }

            // Live Telemetry Stats Grid
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Label(lang.t("性能监测", "Telemetry"), systemImage: "gauge.with.dots.needle.67percent")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.9))
                    Spacer()
                }

                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 6) {
                    statCell("FPS", "\(session.stats.fps) / \(session.config.fps) fps")
                    statCell(lang.t("码率", "Bitrate"), String(format: "%.1f Mbps", session.stats.bitrateMbps))
                    statCell(lang.t("分辨率", "Resolution"), session.stats.resolution)
                    statCell(lang.t("编解码", "Codec"), session.stats.codec.replacingOccurrences(of: " (VideoToolbox)", with: ""))
                    statCell(
                        lang.t("网络 RTT", "Network RTT"),
                        session.stats.networkRttMs > 0 ? "\(session.stats.networkRttMs) ms (±\(session.stats.networkJitterMs))" : "—"
                    )
                    statCell(lang.t("传输路径", "Route"), session.stats.transportRoute)
                    statCell(
                        lang.t("主机编码", "Host Encode"),
                        session.stats.hostLatencyMs > 0 ? String(format: "%.1f ms", session.stats.hostLatencyMs) : "—"
                    )
                    statCell(lang.t("渲染状态", "Renderer"), session.stats.rendererStatus)
                }
            }
            .padding(10)
            .background(Color.black.opacity(0.32), in: RoundedRectangle(cornerRadius: 9, style: .continuous))

            // Primary Quick Controls: Fullscreen, Release Mouse, Audio Mute
            HStack(spacing: 8) {
                Button {
                    isMenuOpen = false
                    onToggleFullscreen()
                } label: {
                    Label(lang.t("全屏", "Fullscreen"), systemImage: "arrow.up.left.and.arrow.down.right")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button {
                    isMenuOpen = false
                    session.releaseMouseAndKeys()
                } label: {
                    Label(lang.t("释放鼠标", "Release Mouse"), systemImage: "cursorarrow.click.badge.clock")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button {
                    session.isAudioMuted.toggle()
                } label: {
                    Image(systemName: session.isAudioMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                        .frame(width: 22)
                }
                .buttonStyle(.borderedProminent)
                .tint(session.isAudioMuted ? .orange : Color.white.opacity(0.18))
                .controlSize(.small)
                .help(session.isAudioMuted ? lang.t("取消静音", "Unmute Audio") : lang.t("静音", "Mute Audio"))
            }

            // Optional Privacy Screen Toggle (when --peer-token provided)
            if session.canUsePeerAPI {
                VStack(alignment: .leading, spacing: 4) {
                    Button {
                        session.togglePrivacyScreen()
                    } label: {
                        Label(
                            session.isPrivacyScreenEnabled ? lang.t("隐私屏已开启", "Privacy Screen On") : lang.t("开启隐私屏", "Privacy Screen"),
                            systemImage: session.isPrivacyScreenEnabled ? "eye.slash.fill" : "eye.slash"
                        )
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(session.isPrivacyScreenEnabled ? .orange : Color.white.opacity(0.18))
                    .controlSize(.small)
                    .disabled(session.state != .streaming || session.isTogglingPrivacyScreen)

                    if let privacyMsg = session.privacyStatusMessage, !privacyMsg.isEmpty {
                        Text(privacyMsg)
                            .font(.system(size: 10.5))
                            .foregroundStyle(session.isPrivacyScreenEnabled ? .orange.opacity(0.95) : .white.opacity(0.75))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }

            // Input & Display Switches
            VStack(alignment: .leading, spacing: 7) {
                Toggle(
                    lang.t("⌘ 映射为 Ctrl（⌘C/V 复制粘贴 · ⌃⌥⇧K）", "Map ⌘ to Ctrl (keep ⌃ · ⌃⌥⇧K)"),
                    isOn: $session.swapCmdToCtrl
                )
                .toggleStyle(.switch)
                .controlSize(.mini)
                .font(.caption)
                .foregroundStyle(.white.opacity(0.88))

                Toggle(
                    lang.t("相对鼠标锁定（3D/FPS · ⌃⌥⇧M）", "Relative Mouse Lock (3D/FPS · ⌃⌥⇧M)"),
                    isOn: $session.relativeMouseEnabled
                )
                .toggleStyle(.switch)
                .controlSize(.mini)
                .font(.caption)
                .foregroundStyle(.white.opacity(0.88))

                Toggle(
                    lang.t("画面铺满窗口（无黑边）", "Fill Viewport (Crop Letterbox)"),
                    isOn: $session.fillScreen
                )
                .toggleStyle(.switch)
                .controlSize(.mini)
                .font(.caption)
                .foregroundStyle(.white.opacity(0.88))
            }

            if session.canUsePeerAPI {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Label(lang.t("剪贴板无感同步", "Seamless Clipboard Sync"), systemImage: "doc.on.clipboard")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.white.opacity(0.88))
                        Spacer()
                        Toggle("", isOn: $session.clipboardAutoSync)
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .controlSize(.mini)
                    }
                    if session.clipboardAutoSync, let msg = session.clipboardStatusMessage {
                        Text(msg)
                            .font(.system(size: 10))
                            .foregroundStyle(.white.opacity(0.62))
                            .lineLimit(1)
                    }
                }
                .padding(8)
                .background(Color.black.opacity(0.28), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }

            Divider().overlay(Color.white.opacity(0.15))

            // System Actions
            HStack(spacing: 8) {
                Button("Ctrl+Alt+Del") {
                    session.sendCtrlAltDel()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(session.state != .streaming)

                Spacer()

                Button(lang.t("断开连接", "Disconnect")) {
                    isMenuOpen = false
                    onDisconnect()
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
                .controlSize(.small)
            }
        }
        .padding(14)
        .frame(width: 310)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(Color.white.opacity(0.18), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.45), radius: 18, y: 6)
        .preferredColorScheme(.dark)
    }

    private func statCell(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.system(size: 9.5))
                .foregroundStyle(.white.opacity(0.55))
            Text(value)
                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                .foregroundStyle(.white)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var statusColor: Color {
        switch session.state {
        case .streaming: return .green
        case .connecting: return .orange
        case .disconnected: return .red
        }
    }
}
