import AppKit
import NodeDeckCore
import SwiftUI

struct LocalHostSheet: View {
    @EnvironmentObject private var store: HostMonitor
    @ObservedObject private var l10n = AppLocalization.shared
    @Environment(\.dismiss) private var dismiss

    @State private var isRestarting = false
    @State private var hostAccessPassword: String = HostAccessManager.shared.currentPassword
    @State private var authorizedCount: Int = HostAccessManager.shared.authorizedClients.count
    @State private var revealPassword = false
    @State private var isEditingPassword = false
    @State private var draftPassword = ""
    @State private var passwordFeedback: String? = nil

    private var isRunning: Bool {
        store.localSunshineHostState == .running
    }

    private var perms: LocalHostPermissionStatus {
        store.localHostPermissions
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            // Header
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(isRunning ? AppTheme.accent.opacity(0.18) : Color.secondary.opacity(0.12))
                    Image(systemName: "desktopcomputer")
                        .font(.system(size: 20, weight: .semibold))
                        .foregroundStyle(isRunning ? AppTheme.accent : .secondary)
                }
                .frame(width: 40, height: 40)

                VStack(alignment: .leading, spacing: 2) {
                    Text(l10n.t("本机 Mac 被控端设置", "Local Mac Remote Host"))
                        .font(.headline)
                    Text(l10n.t(
                        "开启后，同账号联机好友仅能进行局域网游戏；远控/文件/剪贴板必须输入下方本机访问密码。",
                        "Same-account peers can play LAN games freely; remote desktop, files & clipboard require this local access password."
                    ))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }

                Spacer()

                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.title3)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }

            // Master Toggle Card
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(isRunning ? (perms.screenRecording && perms.lastLogHint == nil ? Color.green : Color.orange) : Color.secondary.opacity(0.5))
                            .frame(width: 9, height: 9)
                        Text(l10n.t("打开本机被控", "Enable Local Mac Host"))
                            .font(.system(size: 14, weight: .semibold))
                    }
                    if isRunning {
                        let ip = store.accountSession.virtualIp.isEmpty ? "127.0.0.1" : store.accountSession.virtualIp
                        Text(l10n.t("服务运行中 · 监听 \(ip):47989", "Running · Listening on \(ip):47989"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else if store.localSunshineHostState == .notInstalled {
                        Text(l10n.t("未检测到内置 nodedeck-host 引擎", "Built-in nodedeck-host binary not found"))
                            .font(.caption)
                            .foregroundStyle(.red)
                    } else {
                        Text(l10n.t("当前未开启，其他设备无法串流本机桌面", "Stopped · Remote desktop disabled on this Mac"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Spacer()

                Toggle(
                    "",
                    isOn: Binding(
                        get: { isRunning },
                        set: { enabled in
                            store.setLocalSunshineHostEnabled(enabled)
                        }
                    )
                )
                .toggleStyle(.switch)
                .labelsHidden()
                .disabled(store.localSunshineHostState == .notInstalled)
            }
            .padding(14)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color(nsColor: .controlBackgroundColor))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(AppTheme.subtleBorder, lineWidth: 1)
            )

            // Local Access Password Security Card (strictly local, never uploaded to server)
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Image(systemName: "lock.shield.fill")
                        .foregroundStyle(AppTheme.accent)
                    Text(l10n.t("本机访问密码（防同账号越权远控）", "Local Access Password (Zero Auto-Trust)"))
                        .font(.system(size: 13, weight: .semibold))
                    Spacer()
                    Text(l10n.t("已记住设备: \(authorizedCount)", "Trusted: \(authorizedCount)"))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }

                Text(l10n.t(
                    "密码仅保存在本机，永不上传服务器。其他设备（含同账号好友）首次远控、传文件或同步剪贴板前必须验证此密码。",
                    "Stored strictly on this Mac and never uploaded. Any peer must enter this password before remote control, file transfer, or clipboard sync."
                ))
                .font(.caption)
                .foregroundStyle(.secondary)

                if isEditingPassword {
                    HStack(spacing: 8) {
                        TextField(l10n.t("输入新密码（4-64位）", "New password (4-64 chars)"), text: $draftPassword)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 13, design: .monospaced))
                        Button(l10n.t("保存", "Save")) {
                            if HostAccessManager.shared.setPassword(draftPassword, revokeExisting: true) {
                                _ = SunshineHostManager.shared.revokeClientCertificates()
                                hostAccessPassword = HostAccessManager.shared.currentPassword
                                authorizedCount = HostAccessManager.shared.authorizedClients.count
                                isEditingPassword = false
                                revealPassword = true
                                passwordFeedback = l10n.t("密码已更新，旧设备需重新验证", "Password updated; previous devices revoked")
                            } else {
                                passwordFeedback = l10n.t("密码长度需为 4~64 位", "Password must be 4-64 characters")
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        Button(l10n.t("取消", "Cancel")) {
                            isEditingPassword = false
                            draftPassword = ""
                        }
                        .controlSize(.small)
                    }
                } else {
                    HStack(spacing: 8) {
                        Text(revealPassword ? hostAccessPassword : String(repeating: "•", count: max(8, hostAccessPassword.count)))
                            .font(.system(size: 15, weight: .bold, design: .monospaced))
                            .textSelection(.enabled)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(RoundedRectangle(cornerRadius: 7).fill(Color(nsColor: .textBackgroundColor)))
                            .overlay(RoundedRectangle(cornerRadius: 7).stroke(AppTheme.subtleBorder, lineWidth: 1))

                        Button {
                            revealPassword.toggle()
                        } label: {
                            Image(systemName: revealPassword ? "eye.slash" : "eye")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .help(l10n.t("显示/隐藏密码", "Show / Hide Password"))

                        Button {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(hostAccessPassword, forType: .string)
                            passwordFeedback = l10n.t("已复制访问密码", "Password copied")
                        } label: {
                            Label(l10n.t("复制", "Copy"), systemImage: "doc.on.doc")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)

                        Button(l10n.t("修改", "Edit")) {
                            draftPassword = hostAccessPassword
                            isEditingPassword = true
                            passwordFeedback = nil
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)

                        Button(l10n.t("重置", "Reset")) {
                            hostAccessPassword = HostAccessManager.shared.regeneratePassword(revokeExisting: true)
                            _ = SunshineHostManager.shared.revokeClientCertificates()
                            authorizedCount = HostAccessManager.shared.authorizedClients.count
                            revealPassword = true
                            passwordFeedback = l10n.t("已生成新密码并撤销全部已授权设备", "New password generated; all devices revoked")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }

                HStack(spacing: 8) {
                    if let fb = passwordFeedback {
                        Text(fb)
                            .font(.caption2)
                            .foregroundStyle(AppTheme.accent)
                    }
                    Spacer()
                    if authorizedCount > 0 {
                        Button(role: .destructive) {
                            HostAccessManager.shared.revokeAllClients()
                            _ = SunshineHostManager.shared.revokeClientCertificates()
                            authorizedCount = HostAccessManager.shared.authorizedClients.count
                            passwordFeedback = l10n.t("已撤销全部已授权设备", "All trusted devices revoked")
                        } label: {
                            Label(l10n.t("撤销全部已授权设备", "Revoke All Trusted Devices"), systemImage: "person.crop.circle.badge.xmark")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
            }
            .padding(14)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color(nsColor: .controlBackgroundColor))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(AppTheme.accent.opacity(0.28), lineWidth: 1)
            )

            // Warning banner if running but Screen Recording TCC denied
            if isRunning && (!perms.screenRecording || perms.lastLogHint == "TCC_DENIED") {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .padding(.top, 2)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(l10n.t("录屏权限尚未对当前版本的 NodeDeck 生效", "Screen Recording Permission Needs Refresh"))
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.orange)
                        Text(l10n.t(
                            "macOS 在应用更新重签后会要求重新确认录屏权限。若「系统设置 → 录屏与系统录音」里 NodeDeck 开关已显示打开，请先关闭再重新打开（或点减号移除后重新添加 /Applications/NodeDeck.app），然后点击下方「重启本机被控」。",
                            "macOS invalidates ad-hoc Screen Recording grants after an app rebuild. Toggle NodeDeck OFF and back ON in Screen & System Audio Recording (or remove & re-add /Applications/NodeDeck.app), then click Restart Local Host below."
                        ))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                }
                .padding(12)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Color.orange.opacity(0.1))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .stroke(Color.orange.opacity(0.35), lineWidth: 1)
                )
            }

            // 3-step System Permission Guidance
            VStack(alignment: .leading, spacing: 10) {
                Text(l10n.t("macOS 系统权限引导（开启被控必需）", "macOS Permission Checklist"))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)

                permissionRow(
                    title: l10n.t("1. 录屏与系统录音", "1. Screen & System Audio Recording"),
                    subtitle: l10n.t("必需 · 用于采集本机屏幕画面与系统声音（请授权 NodeDeck）", "Required · Captures Mac screen & audio for NodeDeck"),
                    granted: perms.screenRecording && perms.lastLogHint != "TCC_DENIED",
                    actionLabel: l10n.t("前往授权", "Open Settings")
                ) {
                    SunshineHostManager.requestScreenRecordingPermission()
                    openSystemSettings("x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")
                }

                permissionRow(
                    title: l10n.t("2. 辅助功能（键鼠控制）", "2. Accessibility (Mouse & Keyboard)"),
                    subtitle: l10n.t("必需 · 用于远端点击、拖拽与键盘输入", "Required · Injects remote mouse & keyboard events"),
                    granted: perms.accessibility,
                    actionLabel: l10n.t("前往授权", "Open Settings")
                ) {
                    SunshineHostManager.requestAccessibilityPermission()
                    openSystemSettings("x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
                }

                permissionRow(
                    title: l10n.t("3. 远程登录 SSH（端口 22）", "3. Remote Login SSH (Port 22)"),
                    subtitle: l10n.t("推荐 · 用于手机/Linux 终端直连与自动多显示器切换", "Recommended · Enables remote terminal & display switching"),
                    granted: perms.sshRemoteLogin,
                    actionLabel: l10n.t("共享设置", "Sharing")
                ) {
                    openSystemSettings("x-apple.systempreferences:com.apple.Sharing-Settings.extension")
                }
            }

            Divider()

            // Footer Actions
            HStack(spacing: 10) {
                Button {
                    store.refreshLocalSunshineHostState()
                } label: {
                    Label(l10n.t("重新检测权限", "Re-check"), systemImage: "arrow.clockwise")
                }

                if isRunning {
                    Button {
                        isRestarting = true
                        store.restartLocalSunshineHost()
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                            isRestarting = false
                            store.refreshLocalSunshineHostState()
                        }
                    } label: {
                        if isRestarting {
                            ProgressView().controlSize(.small)
                        } else {
                            Label(l10n.t("重启本机被控使权限生效", "Restart Host"), systemImage: "arrow.triangle.2.circlepath")
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(isRestarting)
                }

                Spacer()

                Button(l10n.t("完成", "Done")) {
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 520)
        .onAppear {
            store.refreshLocalSunshineHostState()
            hostAccessPassword = HostAccessManager.shared.currentPassword
            authorizedCount = HostAccessManager.shared.authorizedClients.count
        }
    }

    private func permissionRow(
        title: String,
        subtitle: String,
        granted: Bool,
        actionLabel: String,
        action: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 10) {
            Image(systemName: granted ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                .font(.system(size: 16))
                .foregroundStyle(granted ? Color.green : Color.orange)

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 13, weight: .medium))
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 8)

            Button(actionLabel, action: action)
                .controlSize(.small)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor).opacity(0.65))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(granted ? Color.green.opacity(0.25) : Color.orange.opacity(0.3), lineWidth: 1)
        )
    }

    private func openSystemSettings(_ urlString: String) {
        if let url = URL(string: urlString) {
            NSWorkspace.shared.open(url)
        }
    }
}
