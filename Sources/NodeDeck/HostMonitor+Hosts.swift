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
                updateSyncedAliasOnRename(from: oldAlias, to: newAlias)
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
        let trackedAliases = loadSyncedAccountAliases()
        let hostIp = host.hostName.trimmingCharacters(in: .whitespacesAndNewlines)

        // 1. Live accountDevices match by exact virtualIp (survives alias renames; never falsely matches LAN/WAN hosts).
        if !hostIp.isEmpty,
           let byIp = accountDevices.first(where: { !$0.virtualIp.isEmpty && $0.virtualIp.caseInsensitiveCompare(hostIp) == .orderedSame }) {
            return byIp
        }

        // 2. Persisted synced_account_devices.json match (survives cold launch before first heartbeat and alias renames).
        if let ref = SyncedDeviceRef.match(host: host, in: syncedAccountDevices, syncedAliases: trackedAliases) {
            if let live = accountDevices.first(where: { !$0.deviceId.isEmpty && $0.deviceId == ref.deviceId }) {
                return live
            }
            return ControlPlaneDevice(
                deviceId: ref.deviceId,
                deviceName: ref.deviceName,
                virtualIp: ref.virtualIp
            )
        }

        // 3. Live accountDevices match by alias ONLY when the alias is explicitly tracked in syncedAccountAliases.
        let trackedLower = Set(trackedAliases.map { $0.lowercased() })
        let hostAliasesLower = Set(host.allAliases.map { $0.lowercased() })
        guard !trackedLower.isDisjoint(with: hostAliasesLower) else {
            return nil
        }
        return accountDevices.first { dev in
            !dev.deviceName.isEmpty &&
            host.allAliases.contains(where: { $0.caseInsensitiveCompare(dev.deviceName) == .orderedSame })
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

        if isCloud {
            guard accountSession.isLoggedIn else {
                showFeedback(.error, AppLocalization.shared.t(
                    "无法删除云端设备 \"\(host.alias)\"：当前未登录 NodeDeck 账号，请先登录后重试。",
                    "Cannot delete Cloud device \"\(host.alias)\": not signed in. Please sign in and retry."
                ))
                return
            }

            let serverUrl = accountSession.serverUrl
            let token = accountSession.token
            let devId = cloudDev?.deviceId ?? ""
            let devIp = (cloudDev?.virtualIp.isEmpty == false ? cloudDev!.virtualIp : host.hostName)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let devIpLower = devIp.lowercased()
            let devName = (cloudDev?.deviceName.isEmpty == false ? cloudDev!.deviceName : host.alias)
                .trimmingCharacters(in: .whitespacesAndNewlines)

            if (!devId.isEmpty && revokingDeviceIds.contains(devId)) ||
               (!devIpLower.isEmpty && revokingVirtualIPs.contains(devIpLower)) {
                return
            }

            if !devId.isEmpty {
                revokingDeviceIds.insert(devId)
            }
            if !devIpLower.isEmpty {
                revokingVirtualIPs.insert(devIpLower)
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
                } catch let cpError as ControlPlaneError where cpError.isUnauthorized {
                    if !devId.isEmpty { self.revokingDeviceIds.remove(devId) }
                    if !devIpLower.isEmpty { self.revokingVirtualIPs.remove(devIpLower) }
                    await self.handleRevokedSessionLocally()
                    return
                } catch {
                    if !devId.isEmpty { self.revokingDeviceIds.remove(devId) }
                    if !devIpLower.isEmpty { self.revokingVirtualIPs.remove(devIpLower) }
                    self.showFeedback(.error, AppLocalization.shared.t(
                        "云端删除设备 \"\(host.alias)\" 失败，已保留本地配置：\(error.localizedDescription)",
                        "Failed to revoke \"\(host.alias)\" from Cloud (kept intact): \(error.localizedDescription)"
                    ))
                    return
                }

                // Cloud revoke succeeded (2xx or idempotent 404). Now delete local entries cleanly.
                _ = try? SSHConfigEditor.deleteHost(
                    alias: host.alias,
                    alternateAliases: host.alternateAliases,
                    configURL: self.configURL
                )

                self.accountDevices.removeAll { dev in
                    (!devId.isEmpty && dev.deviceId == devId) ||
                    (!devIp.isEmpty && dev.virtualIp.caseInsensitiveCompare(devIp) == .orderedSame) ||
                    (!devName.isEmpty && dev.deviceName.caseInsensitiveCompare(devName) == .orderedSame)
                }
                self.syncedAccountDevices.removeAll { ref in
                    (!devId.isEmpty && ref.deviceId == devId) ||
                    (!devIp.isEmpty && ref.virtualIp.caseInsensitiveCompare(devIp) == .orderedSame) ||
                    (!devName.isEmpty && ref.deviceName.caseInsensitiveCompare(devName) == .orderedSame)
                }
                EmbeddedEasyTierManager.saveSyncedAccountDevices(self.syncedAccountDevices)
                self.removeSyncedAccountAliases(for: host, deviceName: devName)
                self.removeLocalHostArtifacts(
                    for: host,
                    extraAliases: devName.isEmpty ? [] : [devName],
                    extraAddress: devIp,
                    removeAssociatedData: removeAssociatedData
                )
                self.reloadConfiguration()
                self.showFeedback(.success, AppLocalization.shared.t(
                    "已从云端账号和本地彻底删除设备 \"\(host.alias)\"。",
                    "Deleted \"\(host.alias)\" from Cloud account and local config."
                ))

                // Keep revoking guard for 12s (longer than a single in-flight 10s heartbeat) before releasing.
                Task { [weak self] in
                    try? await Task.sleep(nanoseconds: 12_000_000_000)
                    guard let self else { return }
                    if !devId.isEmpty { self.revokingDeviceIds.remove(devId) }
                    if !devIpLower.isEmpty { self.revokingVirtualIPs.remove(devIpLower) }
                }
            }
            return
        }

        // Non-cloud local SSH host: delete synchronously from ~/.ssh/config as before.
        do {
            try SSHConfigEditor.deleteHost(
                alias: host.alias,
                alternateAliases: host.alternateAliases,
                configURL: configURL
            )
        } catch {
            let msg = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            showFeedback(.error, msg)
            return
        }

        removeLocalHostArtifacts(for: host, removeAssociatedData: removeAssociatedData)
        reloadConfiguration()
        showFeedback(.info, AppLocalization.shared.t(
            "已从 ~/.ssh/config 删除本地设备 \"\(host.alias)\"。",
            "Deleted local device \"\(host.alias)\" from ~/.ssh/config."
        ))
    }

    private func removeLocalHostArtifacts(
        for host: SSHHost,
        extraAliases: [String] = [],
        extraAddress: String? = nil,
        removeAssociatedData: Bool
    ) {
        var aliasesLower = Set(host.allAliases.map { $0.lowercased() })
        for a in extraAliases where !a.isEmpty {
            aliasesLower.insert(a.lowercased())
        }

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
            sunshineHostConfigs.removeAll { cfg in
                aliasesLower.contains(cfg.hostAlias.lowercased()) ||
                    cfg.address.caseInsensitiveCompare(host.hostName) == .orderedSame ||
                    (extraAddress.map { !$0.isEmpty && cfg.address.caseInsensitiveCompare($0) == .orderedSame } ?? false)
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
