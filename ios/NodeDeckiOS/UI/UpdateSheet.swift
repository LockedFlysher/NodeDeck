import SwiftUI
import UIKit

struct UpdateSheet: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            UpdateContentView()
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(L("Close", "关闭")) { dismiss() }
                    }
                }
        }
    }
}

struct UpdateContentView: View {
    @EnvironmentObject var store: AppStore
    @State private var shareItem: UpdateShareItem?

    var body: some View {
        List {
                Section {
                    HStack(spacing: 12) {
                        ZStack {
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(AppTheme.accent.opacity(0.16))
                                .frame(width: 42, height: 42)
                            Image(systemName: "arrow.down.circle.fill")
                                .font(.system(size: 22, weight: .semibold))
                                .foregroundStyle(AppTheme.accent)
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            Text(L("Software Update", "软件更新"))
                                .font(.headline)
                            Text(L("Current version: v\(AppUpdaterCore.currentAppVersion())", "当前版本：v\(AppUpdaterCore.currentAppVersion())"))
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 4)
                }

                switch store.updateState {
                case .idle, .checking:
                    Section {
                        HStack(spacing: 10) {
                            ProgressView()
                            Text(L("Checking GitHub Releases…", "正在检查 GitHub 最新 Release…"))
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                    }

                case .upToDate(let current):
                    Section {
                        Label(
                            L("You're up to date (v\(current))", "已是最新版本 (v\(current))"),
                            systemImage: "checkmark.circle.fill"
                        )
                        .foregroundStyle(AppTheme.online)
                        .font(.subheadline.weight(.semibold))
                        Text(L("NodeDeck automatically checks GitHub Releases on launch and notifies you when a new version is published.", "NodeDeck 启动时会自动检测 GitHub 最新 Release，发布后自动提示一键下载更新。"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                case .error(let msg):
                    Section {
                        Label(msg, systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(AppTheme.offline)
                    }

                case .available(let info):
                    releaseInfoSection(info)
                    Section {
                        Button {
                            store.downloadUpdate()
                        } label: {
                            Label(L("Download Verified IPA (\(DisplayFormat.bytes(UInt64(max(0, info.assetSizeBytes)))))", "一键下载并校验 IPA (\(DisplayFormat.bytes(UInt64(max(0, info.assetSizeBytes)))))"), systemImage: "arrow.down.circle.fill")
                                .frame(maxWidth: .infinity)
                                .fontWeight(.semibold)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(AppTheme.accent)
                        .listRowInsets(EdgeInsets(top: 8, leading: 12, bottom: 8, trailing: 12))
                    }

                case .downloading(let info, let received, let total):
                    releaseInfoSection(info)
                    Section {
                        VStack(alignment: .leading, spacing: 8) {
                            let frac = total > 0 ? min(max(Double(received) / Double(total), 0), 1) : 0
                            ProgressView(value: frac)
                                .tint(AppTheme.accent)
                            HStack {
                                Text("\(DisplayFormat.bytes(UInt64(max(0, received)))) / \(DisplayFormat.bytes(UInt64(max(0, max(total, info.assetSizeBytes)))))")
                                Spacer()
                                Text("\(Int((frac * 100).rounded()))%")
                            }
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)

                            Button(role: .destructive) {
                                store.cancelUpdateDownload()
                            } label: {
                                Text(L("Cancel Download", "取消下载"))
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.bordered)
                        }
                        .padding(.vertical, 4)
                    }

                case .verifying(let info):
                    releaseInfoSection(info)
                    Section {
                        HStack(spacing: 10) {
                            ProgressView()
                            Text(L("Verifying SHA-256 checksum…", "正在校验 IPA 的 SHA-256 完整性…"))
                                .font(.subheadline)
                        }
                    }

                case .readyToInstall(let info, let ipaURL):
                    releaseInfoSection(info)
                    Section {
                        Label(
                            L("SHA-256 verified! Saved to Files → NodeDeck/Updates.", "已通过 SHA-256 校验！已保存至「文件 → NodeDeck/Updates」。"),
                            systemImage: "checkmark.shield.fill"
                        )
                        .font(.caption)
                        .foregroundStyle(AppTheme.online)

                        Button {
                            shareItem = UpdateShareItem(url: ipaURL)
                        } label: {
                            Label(L("Install via LiveContainer / Sideload App", "用 LiveContainer / 侧载工具打开安装"), systemImage: "square.and.arrow.up")
                                .frame(maxWidth: .infinity)
                                .fontWeight(.semibold)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(AppTheme.accent)
                    }
                }

                Section {
                    if let url = store.updateState.availableInfo?.releaseURL ?? URL(string: AppUpdaterCore.releasesPageURL.absoluteString) {
                        Link(destination: url) {
                            Label(L("View Release on GitHub", "在 GitHub 查看 Release"), systemImage: "safari")
                        }
                    }
                    if !store.updateState.isBusy {
                        Button {
                            store.checkForUpdates(userInitiated: true)
                        } label: {
                            Label(L("Check Again", "重新检查更新"), systemImage: "arrow.clockwise")
                        }
                    }
                }
            }
        .navigationTitle(L("Update", "软件更新"))
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: $shareItem) { item in
            UpdateActivitySheet(url: item.url)
        }
    }

    @ViewBuilder
    private func releaseInfoSection(_ info: ReleaseUpdateInfo) -> some View {
        Section(header: Text("\(info.releaseTitle) · v\(info.currentVersion) → v\(info.latestVersion)")) {
            if !info.releaseNotes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Text(info.releaseNotes)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            HStack {
                Image(systemName: info.expectedSHA256 != nil ? "checkmark.shield" : "shippingbox")
                    .foregroundStyle(info.expectedSHA256 != nil ? AppTheme.online : .secondary)
                Text(info.assetName)
                    .font(.caption.monospaced())
                    .lineLimit(1)
            }
        }
    }
}

private struct UpdateShareItem: Identifiable, Equatable {
    var id: String { url.absoluteString }
    let url: URL
}

private struct UpdateActivitySheet: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [url], applicationActivities: nil)
    }
    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

/// Dedicated modal Settings & Updates sheet presented from ContentView above NavigationSplitView
/// so opening Settings/Updates on iPad never collapses or hides the sidebar or top chrome.
struct SettingsAndUpdatesSheet: View {
    @EnvironmentObject var store: AppStore
    @ObservedObject private var i18n = LocalizationStore.shared
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section(L("General", "通用设置")) {
                    Picker(L("Appearance", "外观模式"), selection: $i18n.appearance) {
                        ForEach(AppAppearance.allCases) { mode in
                            Text(mode.displayName).tag(mode)
                        }
                    }

                    Picker(L("Language", "语言"), selection: $i18n.language) {
                        ForEach(AppLanguage.allCases) { lang in
                            Text(lang.displayName).tag(lang)
                        }
                    }
                }

                Section(L("Software Update", "软件更新")) {
                    NavigationLink {
                        UpdateContentView()
                            .environmentObject(store)
                            .onAppear {
                                if store.updateState.availableInfo == nil && !store.updateState.isBusy {
                                    store.checkForUpdates(userInitiated: true)
                                }
                            }
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: "arrow.down.circle.fill")
                                .foregroundStyle(AppTheme.accent)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(L("Check for Updates", "检查更新"))
                                    .font(.subheadline.weight(.medium))
                                Text(updateSubtitle)
                                    .font(.caption)
                                    .foregroundStyle(store.updateState.availableInfo != nil ? AppTheme.accent : .secondary)
                            }
                            Spacer()
                            Text("v\(AppUpdaterCore.currentAppVersion())")
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                Section(L("Tools & About", "工具与关于")) {
                    NavigationLink {
                        SSHKeysAndImportContentView()
                            .environmentObject(store)
                    } label: {
                        Label(L("SSH Keys & Config Import", "SSH 密钥与配置导入"), systemImage: "key.fill")
                    }

                    NavigationLink {
                        ArchitectureGuideContentView()
                    } label: {
                        Label(L("About NodeDeck", "关于 NodeDeck"), systemImage: "info.circle")
                    }

                    NavigationLink {
                        IOSUserAgreementContentView(requireAcceptance: false)
                            .environmentObject(store)
                    } label: {
                        Label(L("Terms & Open-Source Credits", "用户须知与开源致谢"), systemImage: "doc.text.magnifyingglass")
                    }
                }
            }
            .navigationTitle(L("Settings & Updates", "设置与更新"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(L("Done", "完成")) { dismiss() }
                }
            }
        }
    }

    private var updateSubtitle: String {
        switch store.updateState {
        case .available(let info):
            return L("New version v\(info.latestVersion) available", "发现新版本 v\(info.latestVersion)")
        case .downloading(_, let received, let total):
            let pct = total > 0 ? Int((Double(received) / Double(total) * 100.0).rounded()) : 0
            return L("Downloading… \(pct)%", "正在下载… \(pct)%")
        case .verifying:
            return L("Verifying checksum…", "正在校验完整性…")
        case .readyToInstall(let info, _):
            return L("v\(info.latestVersion) ready to install", "v\(info.latestVersion) 已就绪，点击安装")
        case .checking:
            return L("Checking GitHub Releases…", "正在检查更新…")
        case .upToDate(let v):
            return L("Up to date (v\(v))", "已是最新版本 (v\(v))")
        case .error(let msg):
            return msg
        case .idle:
            return L("Tap to check GitHub Releases", "点击检查 GitHub 最新版本")
        }
    }
}
