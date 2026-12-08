import AppKit
import NodeDeckCore
import SwiftUI

struct UpdateSheet: View {
    @EnvironmentObject private var store: HostMonitor
    @ObservedObject private var l10n = AppLocalization.shared
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(AppTheme.accent.opacity(0.16))
                    Image(systemName: "arrow.down.circle.fill")
                        .font(.system(size: 22, weight: .semibold))
                        .foregroundStyle(AppTheme.accent)
                }
                .frame(width: 42, height: 42)

                VStack(alignment: .leading, spacing: 2) {
                    Text(l10n.t("软件更新", "Software Update"))
                        .font(.headline)
                    Text(l10n.t(
                        "当前版本：v\(AppUpdaterCore.currentAppVersion())",
                        "Current version: v\(AppUpdaterCore.currentAppVersion())"
                    ))
                    .font(.caption.monospaced())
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

            Divider()

            contentView

            Divider()

            footerButtons
        }
        .padding(20)
        .frame(width: 460)
    }

    @ViewBuilder
    private var contentView: some View {
        switch store.updateState {
        case .idle, .checking:
            HStack(spacing: 10) {
                ProgressView()
                    .controlSize(.small)
                Text(l10n.t("正在检查 GitHub 最新 Release…", "Checking GitHub Releases for updates…"))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 12)

        case .upToDate(let current, _):
            VStack(alignment: .leading, spacing: 6) {
                Label(
                    l10n.t("已是最新版本 (v\(current))", "You're up to date (v\(current))"),
                    systemImage: "checkmark.circle.fill"
                )
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(AppTheme.statusColor(.online))
                Text(l10n.t(
                    "每当 GitHub 发布新 Release 时，NodeDeck 会自动检测并提示一键更新。",
                    "NodeDeck automatically checks GitHub Releases and notifies you when a new version is published."
                ))
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            .padding(.vertical, 6)

        case .available(let info):
            releaseDetails(info)

        case .downloading(let info, let received, let total):
            VStack(alignment: .leading, spacing: 10) {
                releaseHeader(info)
                let fraction = total > 0 ? min(max(Double(received) / Double(total), 0), 1) : 0
                ProgressView(value: fraction)
                    .tint(AppTheme.accent)
                HStack {
                    Text(l10n.t("正在下载 \(info.assetName)…", "Downloading \(info.assetName)…"))
                    Spacer()
                    Text("\(formatBytes(received)) / \(formatBytes(max(total, info.assetSizeBytes))) (\(Int((fraction * 100).rounded()))%)")
                        .monospacedDigit()
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }

        case .verifying(let info):
            VStack(alignment: .leading, spacing: 10) {
                releaseHeader(info)
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(l10n.t("正在校验 SHA-256 并解压安装包…", "Verifying SHA-256 checksum & unpacking…"))
                        .font(.subheadline)
                }
            }

        case .installing(let info):
            VStack(alignment: .leading, spacing: 10) {
                releaseHeader(info)
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(l10n.t("正在替换应用并自动重启 NodeDeck…", "Applying update & relaunching NodeDeck…"))
                        .font(.subheadline)
                        .foregroundStyle(AppTheme.accent)
                }
            }

        case .error(let msg):
            VStack(alignment: .leading, spacing: 8) {
                Label(l10n.t("更新检查或下载失败", "Update Failed"), systemImage: "exclamationmark.triangle.fill")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.red)
                Text(msg)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            .padding(.vertical, 6)
        }
    }

    private func releaseHeader(_ info: ReleaseUpdateInfo) -> some View {
        HStack(spacing: 8) {
            Text(info.releaseTitle)
                .font(.subheadline.weight(.semibold))
            Text("v\(info.currentVersion) → v\(info.latestVersion)")
                .font(.caption.monospaced().weight(.semibold))
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(AppTheme.accent.opacity(0.15), in: Capsule())
                .foregroundStyle(AppTheme.accent)
            Spacer()
            if info.assetSizeBytes > 0 {
                Text(formatBytes(info.assetSizeBytes))
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func releaseDetails(_ info: ReleaseUpdateInfo) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            releaseHeader(info)
            if !info.releaseNotes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                ScrollView {
                    Text(info.releaseNotes)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                }
                .frame(maxHeight: 170)
                .padding(10)
                .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
            HStack(spacing: 6) {
                Image(systemName: info.expectedSHA256 != nil ? "checkmark.shield.fill" : "shippingbox")
                    .font(.caption)
                    .foregroundStyle(info.expectedSHA256 != nil ? AppTheme.statusColor(.online) : .secondary)
                Text(info.expectedSHA256 != nil
                    ? l10n.t("下载后将自动校验 SHA-256 并无感替换重启", "SHA-256 verified automatically before replacing & relaunching")
                    : l10n.t("下载后将自动解压替换并重启应用", "Downloads, replaces app bundle, and relaunches automatically"))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private var footerButtons: some View {
        HStack {
            if let info = store.updateState.availableInfo {
                Button(l10n.t("在 GitHub 查看", "View on GitHub")) {
                    NSWorkspace.shared.open(info.releaseURL)
                }
                .buttonStyle(.link)
            } else {
                Button(l10n.t("打开 Releases 页面", "Open Releases")) {
                    NSWorkspace.shared.open(AppUpdaterCore.releasesPageURL)
                }
                .buttonStyle(.link)
            }

            Spacer()

            switch store.updateState {
            case .available:
                Button(l10n.t("稍后", "Later")) { dismiss() }
                Button(l10n.t("一键更新并重启", "Update & Relaunch")) {
                    store.installAvailableUpdate()
                }
                .buttonStyle(.borderedProminent)
            case .downloading:
                Button(l10n.t("取消下载", "Cancel")) {
                    store.cancelUpdateDownload()
                }
            case .verifying, .installing:
                EmptyView()
            default:
                Button(l10n.t("重新检查", "Check Again")) {
                    store.checkForUpdates(userInitiated: true)
                }
                .disabled(store.updateState.isBusy)
                Button(l10n.t("关闭", "Close")) { dismiss() }
                    .buttonStyle(.borderedProminent)
            }
        }
    }

    private func formatBytes(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: max(0, bytes), countStyle: .file)
    }
}
