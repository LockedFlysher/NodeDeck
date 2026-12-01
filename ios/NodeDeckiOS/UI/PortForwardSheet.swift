import SwiftUI

struct PortForwardSheet: View {
    @EnvironmentObject var store: AppStore
    @Environment(\.dismiss) private var dismiss

    let host: HostRecord
    let existing: SSHPortForwardConfig?

    @State private var label: String = ""
    @State private var localPortText: String = "8888"
    @State private var remoteHost: String = "127.0.0.1"
    @State private var remotePortText: String = "8888"
    @State private var autoStart: Bool = false

    private var isValid: Bool {
        guard let lp = Int(localPortText), (1024...65535).contains(lp),
              let rp = Int(remotePortText), (1...65535).contains(rp),
              !remoteHost.trimmingCharacters(in: .whitespaces).isEmpty else {
            return false
        }
        return true
    }

    var body: some View {
        NavigationStack {
            Form {
                Section(L("Forward Rule", "转发规则")) {
                    LabeledContent(L("Label", "名称")) {
                        TextField("Jupyter / TensorBoard", text: $label)
                            .multilineTextAlignment(.trailing)
                    }
                    LabeledContent(L("Local Port", "本地端口")) {
                        TextField("8888", text: $localPortText)
                            .keyboardType(.numberPad)
                            .multilineTextAlignment(.trailing)
                            .font(.body.monospaced())
                    }
                    LabeledContent(L("Remote Host", "远端地址")) {
                        TextField("127.0.0.1", text: $remoteHost)
                            .multilineTextAlignment(.trailing)
                            .font(.body.monospaced())
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }
                    LabeledContent(L("Remote Port", "远端端口")) {
                        TextField("8888", text: $remotePortText)
                            .keyboardType(.numberPad)
                            .multilineTextAlignment(.trailing)
                            .font(.body.monospaced())
                    }
                    Toggle(L("Auto-start", "自动启动"), isOn: $autoStart)
                }

                Section {
                    HStack {
                        Text(L("Presets", "常用预设"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("Jupyter :8888") { applyPreset("Jupyter", 8888) }
                        Button("TensorBoard :6006") { applyPreset("TensorBoard", 6006) }
                        Button("Web :8080") { applyPreset("Web", 8080) }
                    }
                    .font(.caption)
                    .buttonStyle(.bordered)
                }
            }
            .navigationTitle(existing == nil ? L("Add Port Forward", "添加端口转发") : L("Edit Port Forward", "编辑端口转发"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L("Cancel", "取消")) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(L("Save", "保存")) {
                        let lp = Int(localPortText) ?? 8888
                        let rp = Int(remotePortText) ?? 8888
                        let cleanRemote = remoteHost.trimmingCharacters(in: .whitespacesAndNewlines)
                        let cleanLabel = label.trimmingCharacters(in: .whitespacesAndNewlines)
                        let cfg = SSHPortForwardConfig(
                            id: existing?.id ?? UUID(),
                            hostId: host.id,
                            label: cleanLabel.isEmpty ? ":\(lp) → :\(rp)" : cleanLabel,
                            localPort: lp,
                            remoteHost: cleanRemote.isEmpty ? "127.0.0.1" : cleanRemote,
                            remotePort: rp,
                            autoStart: autoStart
                        )
                        store.upsertPortForward(cfg)
                        dismiss()
                    }
                    .disabled(!isValid)
                }
            }
            .onAppear {
                if let e = existing {
                    label = e.label
                    localPortText = String(e.localPort)
                    remoteHost = e.remoteHost
                    remotePortText = String(e.remotePort)
                    autoStart = e.autoStart
                }
            }
        }
    }

    private func applyPreset(_ name: String, _ port: Int) {
        label = name
        localPortText = String(port)
        remoteHost = "127.0.0.1"
        remotePortText = String(port)
    }
}
