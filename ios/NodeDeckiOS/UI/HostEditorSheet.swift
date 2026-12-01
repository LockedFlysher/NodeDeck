import SwiftUI

struct HostEditorSheet: View {
    @EnvironmentObject var store: AppStore
    @Environment(\.dismiss) private var dismiss

    let existingHost: HostRecord?

    @State private var alias: String = ""
    @State private var address: String = ""
    @State private var httpPortText: String = "47989"
    @State private var sshUser: String = ""
    @State private var sshPortText: String = "22"
    @State private var sshPassword: String = ""
    @State private var selectedKeyName: String = ""
    @State private var keyPassphrase: String = ""
    @State private var proxyJump: String = ""
    @State private var availableKeys: [String] = []
    @State private var platform: String = "linux"
    @State private var preferredApp: String = "Desktop"
    @State private var notes: String = ""

    private let platforms = ["linux", "macos", "windows"]

    var body: some View {
        NavigationStack {
            Form {
                Section(L("Host", "基本信息")) {
                    LabeledContent(L("Name", "名称")) {
                        TextField("Lab GPU-01", text: $alias)
                            .multilineTextAlignment(.trailing)
                    }
                    LabeledContent(L("Address", "地址")) {
                        TextField("192.168.1.10", text: $address)
                            .multilineTextAlignment(.trailing)
                            .keyboardType(.URL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }
                    Picker(L("Platform", "系统"), selection: $platform) {
                        Text("Linux").tag("linux")
                        Text("macOS").tag("macos")
                        Text("Windows").tag("windows")
                    }
                }

                Section("SSH") {
                    LabeledContent(L("Username", "用户名")) {
                        TextField("ubuntu", text: $sshUser)
                            .multilineTextAlignment(.trailing)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }
                    LabeledContent(L("Port", "端口")) {
                        TextField("22", text: $sshPortText)
                            .keyboardType(.numberPad)
                            .multilineTextAlignment(.trailing)
                    }
                    LabeledContent(L("Password", "密码")) {
                        SecureField(L("Optional", "留空使用密钥"), text: $sshPassword)
                            .multilineTextAlignment(.trailing)
                    }
                    Picker(L("Private Key", "私钥"), selection: $selectedKeyName) {
                        Text(L("Default (id_ed25519)", "默认密钥 (id_ed25519)")).tag("")
                        ForEach(availableKeys.filter { $0 != "id_ed25519" }, id: \.self) { k in
                            Text(k).tag(k)
                        }
                    }
                    if !selectedKeyName.isEmpty {
                        LabeledContent(L("Key Passphrase", "私钥口令")) {
                            SecureField(L("Optional", "可选"), text: $keyPassphrase)
                                .multilineTextAlignment(.trailing)
                        }
                    }
                    LabeledContent("ProxyJump") {
                        TextField(L("Optional", "可选"), text: $proxyJump)
                            .multilineTextAlignment(.trailing)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }
                }

                Section(L("Remote Desktop", "远程桌面")) {
                    LabeledContent(L("HTTP Port", "HTTP 端口")) {
                        TextField("47989", text: $httpPortText)
                            .keyboardType(.numberPad)
                            .multilineTextAlignment(.trailing)
                    }
                    LabeledContent(L("Default App", "默认应用")) {
                        TextField("Desktop", text: $preferredApp)
                            .multilineTextAlignment(.trailing)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }
                }

                Section(L("Notes", "备注")) {
                    TextField(L("Optional notes", "可选备注"), text: $notes)
                }

                if let existing = existingHost, existing.source == .manual {
                    Section {
                        Button(role: .destructive) {
                            store.deleteHost(id: existing.id)
                            dismiss()
                        } label: {
                            HStack {
                                Spacer()
                                Text(L("Delete Host", "删除主机"))
                                Spacer()
                            }
                        }
                    }
                }
            }
            .navigationTitle(existingHost == nil ? L("Add Host", "添加主机") : L("Edit Host", "编辑主机"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L("Cancel", "取消")) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(L("Save", "保存")) { save() }
                        .disabled(address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .onAppear {
                availableKeys = SSHClient.shared.listPrivateKeys()
                if let h = existingHost {
                    alias = h.alias
                    address = h.address
                    httpPortText = String(h.httpPort)
                    sshUser = h.sshUser
                    sshPortText = String(h.sshPort > 0 ? h.sshPort : 22)
                    sshPassword = h.sshPassword ?? ""
                    selectedKeyName = h.privateKeyName ?? ""
                    keyPassphrase = h.privateKeyPassphrase ?? ""
                    proxyJump = h.proxyJump ?? ""
                    platform = platforms.contains(h.platform.lowercased()) ? h.platform.lowercased() : "linux"
                    preferredApp = h.preferredAppTitle
                    notes = h.notes
                }
            }
        }
    }

    private func save() {
        let trimmedAddr = address.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedAlias = alias.trimmingCharacters(in: .whitespacesAndNewlines)
        let httpPort = Int(httpPortText.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 47989
        let httpsPort = max(1, httpPort - 5)
        let sshPort = Int(sshPortText.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 22
        let trimmedUser = sshUser.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanJump = proxyJump.trimmingCharacters(in: .whitespacesAndNewlines)

        if var updated = existingHost {
            updated.alias = trimmedAlias.isEmpty ? trimmedAddr : trimmedAlias
            updated.address = trimmedAddr
            if updated.httpPort != httpPort {
                updated.hasCustomPort = true
            }
            updated.httpPort = httpPort
            updated.httpsPort = httpsPort
            updated.sshUser = trimmedUser
            updated.sshPort = sshPort
            updated.sshPassword = sshPassword.isEmpty ? nil : sshPassword
            updated.privateKeyName = selectedKeyName.isEmpty ? nil : selectedKeyName
            updated.privateKeyPassphrase = keyPassphrase.isEmpty ? nil : keyPassphrase
            updated.proxyJump = cleanJump.isEmpty ? nil : cleanJump
            updated.platform = platform
            updated.preferredAppTitle = preferredApp.isEmpty ? "Desktop" : preferredApp
            updated.notes = notes
            store.upsertHost(updated)
        } else {
            let record = HostRecord(
                alias: trimmedAlias.isEmpty ? trimmedAddr : trimmedAlias,
                address: trimmedAddr,
                httpPort: httpPort,
                httpsPort: httpsPort,
                hasCustomPort: httpPort != 47989 ? true : nil,
                sshUser: trimmedUser,
                sshPort: sshPort,
                sshPassword: sshPassword.isEmpty ? nil : sshPassword,
                privateKeyName: selectedKeyName.isEmpty ? nil : selectedKeyName,
                privateKeyPassphrase: keyPassphrase.isEmpty ? nil : keyPassphrase,
                proxyJump: cleanJump.isEmpty ? nil : cleanJump,
                platform: platform,
                source: .manual,
                preferredAppTitle: preferredApp.isEmpty ? "Desktop" : preferredApp,
                notes: notes
            )
            store.upsertHost(record)
        }
        dismiss()
    }
}
