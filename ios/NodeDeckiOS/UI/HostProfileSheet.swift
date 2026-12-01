import SwiftUI

struct HostProfileSheet: View {
    @EnvironmentObject var store: AppStore
    @Environment(\.dismiss) private var dismiss

    let host: HostRecord

    @State private var profile: LinuxHostProfile
    @State private var captureMethod: String
    @State private var basePortText: String
    @State private var isLoadingRemote = false
    @State private var isApplying = false
    @State private var remoteStatus: RemoteHostEncoderStatus?
    @State private var errorMessage: String?

    init(host: HostRecord, initialProfile: LinuxHostProfile) {
        self.host = host
        _profile = State(initialValue: initialProfile)
        _captureMethod = State(initialValue: initialProfile.effectiveCaptureMethod)
        _basePortText = State(initialValue: String(initialProfile.basePort))
    }

    private var availableRenderNodes: [String] {
        var nodes = ["auto"]
        if let remoteNodes = remoteStatus?.renderNodes {
            for rn in remoteNodes where !nodes.contains(rn) {
                nodes.append(rn)
            }
        }
        if !profile.drmRenderNode.isEmpty && !nodes.contains(profile.drmRenderNode) {
            nodes.append(profile.drmRenderNode)
        }
        return nodes
    }

    var body: some View {
        NavigationStack {
            Form {
                if let st = remoteStatus {
                    Section(L("Live Host Status", "远端当前状态")) {
                        if !st.sessionType.isEmpty {
                            LabeledContent(L("Session", "桌面会话"), value: st.sessionType.uppercased())
                        }
                        if !st.activeEncoder.isEmpty {
                            HStack {
                                Text(L("Active Encoder", "当前生效编码器"))
                                Spacer()
                                Text(st.activeEncoder)
                                    .font(.caption.monospaced().weight(.semibold))
                                    .foregroundStyle(AppTheme.online)
                            }
                        } else if !st.encoderWarning.isEmpty {
                            Label(
                                L("Last startup failed to initialize encoder or capture. Choose Software or VA-API and apply.", "上次启动未能初始化编码器或采集，建议切换为软编或 VA-API 后保存重启。"),
                                systemImage: "exclamationmark.triangle.fill"
                            )
                            .font(.caption)
                            .foregroundStyle(AppTheme.warning)
                        }
                        if !st.confPath.isEmpty {
                            LabeledContent(L("Config File", "配置文件")) {
                                Text(st.confPath)
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                        }
                    }
                } else if isLoadingRemote {
                    Section {
                        HStack(spacing: 10) {
                            ProgressView()
                            Text(L("Reading remote host.conf & encoder status…", "正在读取远端编码器与配置…"))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                Section {
                    Picker(L("Video Encoder", "视频编码器"), selection: $profile.encoder) {
                        Text(L("Auto", "自动 (auto)")).tag("auto")
                        Text("NVIDIA NVENC").tag("nvenc")
                        Text("VA-API (Intel/AMD)").tag("vaapi")
                        Text("Vulkan Video").tag("vulkan")
                        Text(L("Software libx264", "CPU 软编 (libx264)")).tag("software")
                    }

                    Picker(L("Capture Method", "画面采集方式"), selection: $captureMethod) {
                        Text(L("Auto", "自动 (auto)")).tag("auto")
                        Text("KMS (Wayland)").tag("kms")
                        Text("X11 (Xorg)").tag("x11")
                    }

                    Picker(L("DRM Render Node", "渲染设备节点"), selection: $profile.drmRenderNode) {
                        ForEach(availableRenderNodes, id: \.self) { node in
                            Text(node == "auto" ? L("Auto", "自动") : node).tag(node)
                        }
                    }

                    LabeledContent(L("Base Port", "监听端口")) {
                        TextField("47989", text: $basePortText)
                            .keyboardType(.numberPad)
                            .multilineTextAlignment(.trailing)
                            .font(.body.monospaced())
                    }
                } header: {
                    Text(L("Encoder & Capture", "视频编码器与采集"))
                } footer: {
                    Text(L("Hybrid Intel+NVIDIA Wayland laptops work best with Software (libx264) or VA-API + Auto/KMS.", "双显卡 Wayland 笔记本（屏幕接在核显时）推荐选择 CPU 软编或 VA-API，采集方式选自动或 KMS。"))
                }

                Section(L("Desktop Isolation Mode", "多用户桌面模式")) {
                    Picker(L("Mode", "模式"), selection: $profile.mode) {
                        Text(L("Physical Desktop", "物理桌面")).tag(LinuxHostDisplayMode.physicalDesktop)
                        Text(L("Isolated Virtual (:99)", "独立虚拟屏 (:99)")).tag(LinuxHostDisplayMode.isolatedVirtualDesktop)
                    }
                    .pickerStyle(.segmented)

                    if profile.mode == .isolatedVirtualDesktop {
                        LabeledContent("DISPLAY") {
                            TextField(":99", text: $profile.display)
                                .multilineTextAlignment(.trailing)
                                .font(.body.monospaced())
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                        }

                        LabeledContent("CUDA_VISIBLE_DEVICES") {
                            TextField("0", text: $profile.cudaDeviceIndex)
                                .multilineTextAlignment(.trailing)
                                .font(.body.monospaced())
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                        }
                    }

                    Toggle(L("Isolated Silent Virtual Audio Sink", "用户专属静音虚拟音频汇"), isOn: $profile.virtualAudioSink)
                    Toggle(L("Remote Clipboard Sync", "远端剪贴板同步"), isOn: $profile.clipboardSync)
                }

                if let errorMessage {
                    Section {
                        Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                            .font(.footnote)
                            .foregroundStyle(AppTheme.offline)
                    }
                }
            }
            .navigationTitle(L("Encoder & Host — \(host.alias)", "编码器与主机配置"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L("Cancel", "取消")) { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        Task { await loadRemoteStatus() }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .disabled(isLoadingRemote || isApplying)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        saveAndApply()
                    } label: {
                        if isApplying {
                            ProgressView()
                        } else {
                            Text(L("Apply", "保存并重启"))
                        }
                    }
                    .disabled(isApplying)
                }
            }
            .task {
                await loadRemoteStatus()
            }
        }
    }

    private func loadRemoteStatus() async {
        isLoadingRemote = true
        errorMessage = nil
        defer { isLoadingRemote = false }
        do {
            let st = try await store.fetchRemoteHostEncoderStatus(for: host)
            remoteStatus = st
            profile.encoder = st.encoder
            captureMethod = st.captureMethod
            profile.basePort = st.port
            basePortText = String(st.port)
            profile.drmRenderNode = st.adapterName
            profile.virtualAudioSink = st.virtualAudioSink
            profile.clipboardSync = st.clipboardSync
            profile.mode = st.mode
            profile.display = st.display
        } catch {
            // Keep local defaults if SSH is not yet configured
            errorMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
    }

    private func saveAndApply() {
        guard let port = Int(basePortText.trimmingCharacters(in: .whitespaces)), (1024...65000).contains(port) else {
            errorMessage = L("Port must be between 1024 and 65000.", "端口必须在 1024–65000 之间。")
            return
        }
        var updated = profile
        updated.basePort = port
        updated.captureMethod = captureMethod
        isApplying = true
        errorMessage = nil

        Task {
            if let err = await store.saveAndReconcileHostProfile(updated, for: host, force: true) {
                isApplying = false
                errorMessage = err
            } else {
                isApplying = false
                dismiss()
            }
        }
    }
}
