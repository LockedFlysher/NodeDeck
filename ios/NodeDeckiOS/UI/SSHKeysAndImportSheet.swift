import SwiftUI
import UIKit

struct SSHKeysAndImportSheet: View {
    @EnvironmentObject var store: AppStore
    @Environment(\.dismiss) private var dismiss

    @State private var sshConfigText: String = ""
    @State private var keyName: String = ""
    @State private var keyPem: String = ""
    @State private var savedKeys: [String] = []
    @State private var statusMessage: String?
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    let pub = store.localSshPublicKey()
                    if !pub.isEmpty {
                        Text(pub)
                            .font(.caption2.monospaced())
                            .lineLimit(3)
                            .textSelection(.enabled)
                        Button {
                            UIPasteboard.general.string = pub
                            statusMessage = L("Public key copied", "已复制本机公钥")
                        } label: {
                            Label(L("Copy Device Public Key", "复制本机 SSH 公钥"), systemImage: "doc.on.doc")
                        }
                    }
                } header: {
                    Text(L("Device SSH Public Key", "本机 SSH 公钥"))
                }

                Section {
                    ForEach(savedKeys, id: \.self) { name in
                        HStack {
                            Image(systemName: "key.fill")
                                .foregroundStyle(AppTheme.accent)
                            Text(name)
                                .font(.subheadline.monospaced())
                            Spacer()
                            if name == "id_ed25519" {
                                Text(L("Default", "默认"))
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .swipeActions {
                            if name != "id_ed25519" {
                                Button(role: .destructive) {
                                    SSHClient.shared.deletePrivateKey(name: name)
                                    savedKeys = SSHClient.shared.listPrivateKeys()
                                } label: {
                                    Label(L("Delete", "删除"), systemImage: "trash")
                                }
                            }
                        }
                    }

                    TextField(L("Key name (e.g. id_rsa_lab)", "私钥名称（如 id_rsa_lab）"), text: $keyName)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextEditor(text: $keyPem)
                        .font(.caption.monospaced())
                        .frame(minHeight: 80)
                        .overlay(
                            Group {
                                if keyPem.isEmpty {
                                    Text("-----BEGIN OPENSSH PRIVATE KEY-----")
                                        .font(.caption.monospaced())
                                        .foregroundStyle(.tertiary)
                                        .padding(6)
                                }
                            },
                            alignment: .topLeading
                        )
                    Button(L("Save Private Key", "导入私钥")) {
                        do {
                            let saved = try SSHClient.shared.savePrivateKey(name: keyName, pem: keyPem)
                            savedKeys = SSHClient.shared.listPrivateKeys()
                            keyName = ""
                            keyPem = ""
                            errorMessage = nil
                            statusMessage = L("Saved key: \(saved)", "已保存私钥：\(saved)")
                        } catch {
                            errorMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                        }
                    }
                    .disabled(keyName.trimmingCharacters(in: .whitespaces).isEmpty || keyPem.trimmingCharacters(in: .whitespaces).isEmpty)
                } header: {
                    Text(L("Private Keys", "私钥管理"))
                }

                Section {
                    TextEditor(text: $sshConfigText)
                        .font(.caption.monospaced())
                        .frame(minHeight: 110)
                        .overlay(
                            Group {
                                if sshConfigText.isEmpty {
                                    Text("Host gpu-01\n  HostName 192.168.1.10\n  User ubuntu\n  Port 22")
                                        .font(.caption.monospaced())
                                        .foregroundStyle(.tertiary)
                                        .padding(6)
                                }
                            },
                            alignment: .topLeading
                        )

                    Button(L("Import SSH Config", "导入 SSH 配置")) {
                        let count = store.importSSHConfig(sshConfigText)
                        if count > 0 {
                            sshConfigText = ""
                            errorMessage = nil
                            statusMessage = L("Imported \(count) host(s).", "已导入 \(count) 台主机。")
                        } else {
                            errorMessage = L("No valid Host entries found.", "未解析到有效的 Host 配置。")
                        }
                    }
                    .disabled(sshConfigText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                } header: {
                    Text(L("Import ~/.ssh/config", "导入 ~/.ssh/config"))
                }

                if let statusMessage {
                    Section {
                        Label(statusMessage, systemImage: "checkmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(AppTheme.online)
                    }
                }
                if let errorMessage {
                    Section {
                        Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(AppTheme.offline)
                    }
                }
            }
            .navigationTitle(L("SSH Keys & Config", "SSH 密钥与配置导入"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(L("Done", "完成")) { dismiss() }
                }
            }
            .onAppear {
                savedKeys = SSHClient.shared.listPrivateKeys()
            }
        }
    }
}
