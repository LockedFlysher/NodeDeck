import AppKit
import Foundation
import NodeDeckCore

extension HostMonitor {
    // MARK: - Device (SSH Host) Management

    func presentAddHost() {
        editingHostTarget = nil
        editingHostDraft = SSHConfigEditor.makeDefaultNewDraft()
        isShowingHostEditorSheet = true
    }

    func presentEditHost(_ host: SSHHost) {
        editingHostTarget = host
        editingHostDraft = SSHConfigEditor.makeDraft(from: host, configURL: configURL)
        isShowingHostEditorSheet = true
    }

    @discardableResult
    func saveHostDraft(_ draft: SSHHostDraft) -> String? {
        do {
            try SSHConfigEditor.upsertHost(draft, configURL: configURL)
            let newAlias = draft.alias.trimmingCharacters(in: .whitespacesAndNewlines)

            if let oldAlias = draft.originalAlias, oldAlias != newAlias {
                if pinnedAliases.remove(oldAlias) != nil {
                    pinnedAliases.insert(newAlias)
                    UserDefaults.standard.set(Array(pinnedAliases).sorted(), forKey: Self.pinnedAliasesKey)
                }
            }

            selectedAlias = newAlias
            isShowingHostEditorSheet = false
            editingHostDraft = nil
            editingHostTarget = nil
            reloadConfiguration()
            showFeedback(
                .success,
                draft.isEditing ? "Updated device \"\(newAlias)\"." : "Added device \"\(newAlias)\"."
            )
            return nil
        } catch {
            return (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
    }

    func matchedAccountDevice(for host: SSHHost) -> ControlPlaneDevice? {
        accountDevices.first { dev in
            if !dev.virtualIp.isEmpty && dev.virtualIp.caseInsensitiveCompare(host.hostName) == .orderedSame {
                return true
            }
            if !dev.deviceName.isEmpty && host.allAliases.contains(where: { $0.caseInsensitiveCompare(dev.deviceName) == .orderedSame }) {
                return true
            }
            return false
        }
    }

    func isCloudDevice(_ host: SSHHost) -> Bool {
        if matchedAccountDevice(for: host) != nil {
            return true
        }
        if accountSession.isLoggedIn && !accountSession.virtualIp.isEmpty &&
            host.hostName.caseInsensitiveCompare(accountSession.virtualIp) == .orderedSame {
            return true
        }
        return false
    }

    func requestDeleteHost(_ host: SSHHost) {
        hostPendingDeletion = host
    }

    func confirmDeleteHost(_ host: SSHHost, removeAssociatedData: Bool = true) {
        hostPendingDeletion = nil
        let cloudDev = matchedAccountDevice(for: host)
        let isCloud = cloudDev != nil || isCloudDevice(host)

        var sshDeleted = false
        do {
            try SSHConfigEditor.deleteHost(
                alias: host.alias,
                alternateAliases: host.alternateAliases,
                configURL: configURL
            )
            sshDeleted = true
        } catch {
            // If this is a cloud-synced device that wasn't in ~/.ssh/config, still proceed to revoke it on the Cloud!
            if !isCloud {
                let msg = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                showFeedback(.error, msg)
                return
            }
        }

        if isCloud && accountSession.isLoggedIn {
            let serverUrl = accountSession.serverUrl
            let token = accountSession.token
            let devId = cloudDev?.deviceId ?? ""
            let devIp = cloudDev?.virtualIp ?? host.hostName
            let devName = cloudDev?.deviceName ?? host.alias
            accountDevices.removeAll { dev in
                (!devId.isEmpty && dev.deviceId == devId) ||
                (!devIp.isEmpty && dev.virtualIp.caseInsensitiveCompare(devIp) == .orderedSame) ||
                (!devName.isEmpty && dev.deviceName.caseInsensitiveCompare(devName) == .orderedSame)
            }
            Task { [weak self] in
                guard let self else { return }
                do {
                    try await self.controlPlaneClient.revokeDevice(
                        serverUrl: serverUrl,
                        token: token,
                        deviceId: devId,
                        virtualIp: devIp,
                        deviceName: devName
                    )
                } catch {
                    self.showFeedback(.error, AppLocalization.shared.t(
                        "本地已移除，但云端删除失败：\(error.localizedDescription)",
                        "Removed locally, but cloud revoke failed: \(error.localizedDescription)"
                    ))
                }
            }
        }

        let aliasesLower = Set(host.allAliases.map { $0.lowercased() })

        let removedPins = pinnedAliases.filter { aliasesLower.contains($0.lowercased()) }
        if !removedPins.isEmpty {
            for pin in removedPins {
                pinnedAliases.remove(pin)
            }
            UserDefaults.standard.set(Array(pinnedAliases).sorted(), forKey: Self.pinnedAliasesKey)
        }

        if selectedAlias.map({ aliasesLower.contains($0.lowercased()) }) == true {
            selectedAlias = nil
        }

        if removeAssociatedData {
            let matchingForwards = portForwardConfigs.filter { aliasesLower.contains($0.hostAlias.lowercased()) }
            if !matchingForwards.isEmpty {
                for fwd in matchingForwards {
                    PortForwardManager.shared.stop(id: fwd.id)
                }
                portForwardConfigs.removeAll { aliasesLower.contains($0.hostAlias.lowercased()) }
                persistPortForwardConfigs(portForwardConfigs)
                syncPortForwardSnapshots()
            }

            let beforeSunshine = sunshineHostConfigs.count
            sunshineHostConfigs.removeAll {
                aliasesLower.contains($0.hostAlias.lowercased()) ||
                    $0.address.caseInsensitiveCompare(host.hostName) == .orderedSame
            }
            if sunshineHostConfigs.count != beforeSunshine {
                let updated = sunshineHostConfigs
                Task.detached(priority: .utility) {
                    try? SunshineClient.saveHosts(updated)
                }
            }

            let matchingMounts = mountConfigs.filter { aliasesLower.contains($0.hostAlias.lowercased()) }
            if !matchingMounts.isEmpty {
                let currentItems = mountItems(for: host)
                mountConfigs.removeAll { aliasesLower.contains($0.hostAlias.lowercased()) }
                persistMountConfigs(mountConfigs)
                Task {
                    for cfg in matchingMounts {
                        let id = cfg.id.uuidString
                        if let mounted = currentItems.first(where: { $0.id == id && $0.isMounted }) {
                            try? await MountManager.unmount(localPath: mounted.localPath, sourceKind: mounted.sourceKind)
                        }
                        mountErrors.removeValue(forKey: id)
                    }
                    await refreshMountStatus()
                }
            }
        }

        reloadConfiguration()
        if isCloud {
            showFeedback(.info, AppLocalization.shared.t(
                "已删除设备 \"\(host.alias)\" 并同步从云端账号移除。",
                "Deleted \"\(host.alias)\" locally and revoked from Cloud account."
            ))
        } else if sshDeleted {
            showFeedback(.info, AppLocalization.shared.t(
                "已从 ~/.ssh/config 删除本地设备 \"\(host.alias)\"。",
                "Deleted local device \"\(host.alias)\" from ~/.ssh/config."
            ))
        }
    }

    func openSSHConfigInEditor() {
        if !FileManager.default.fileExists(atPath: configURL.path) {
            try? FileManager.default.createDirectory(
                at: configURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try? "".write(to: configURL, atomically: true, encoding: .utf8)
        }
        NSWorkspace.shared.open(configURL)
    }
}
