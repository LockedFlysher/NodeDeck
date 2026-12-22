import CryptoKit
import Foundation
import UIKit

// MARK: - Stream Settings

enum StreamResolutionPreset: String, CaseIterable, Identifiable, Codable, Sendable {
    case hd720 = "720p"
    case hd1080 = "1080p"
    case qhd1440 = "1440p"
    case uhd4k = "4K"
    case ipadNative = "Native"

    var id: String { rawValue }

    @MainActor
    var dimensions: (width: Int, height: Int) {
        switch self {
        case .hd720: return (1280, 720)
        case .hd1080: return (1920, 1080)
        case .qhd1440: return (2560, 1440)
        case .uhd4k: return (3840, 2160)
        case .ipadNative:
            let screen = UIScreen.main
            let bounds = screen.bounds
            let scale = screen.scale
            let longSide = max(bounds.width, bounds.height) * scale
            let shortSide = min(bounds.width, bounds.height) * scale
            // Allow full native iPad Pro 11"/12.9"/13" pixel resolution (up to 2880 long side) for crisp Sidecar-like secondary display
            let capRatio = longSide > 2880 ? (2880.0 / longSide) : 1.0
            let w = max(1280, (Int((longSide * capRatio).rounded()) / 16) * 16)
            let h = max(720, (Int((shortSide * capRatio).rounded()) / 16) * 16)
            return (w, h)
        }
    }

    @MainActor
    var label: String {
        switch self {
        case .ipadNative:
            let d = dimensions
            return "\(L("Native", "原生")) (\(d.width)×\(d.height))"
        default:
            return rawValue
        }
    }
}

enum StreamRefreshRate: Int, CaseIterable, Identifiable, Codable, Sendable {
    case hz30 = 30
    case hz60 = 60
    case hz120 = 120
    case hz144 = 144
    case hz165 = 165

    var id: Int { rawValue }
    var fps: Int { rawValue }
    var label: String { "\(rawValue)Hz" }
}

enum StreamCodecPreference: String, CaseIterable, Identifiable, Codable, Sendable {
    case auto = "Auto"
    case hevc = "HEVC"
    case h264 = "H.264"

    var id: String { rawValue }
}

enum StreamInputMode: String, CaseIterable, Identifiable, Codable, Sendable {
    case trackpad
    case directTouch

    var id: String { rawValue }
}

struct StreamQualityProfile: Equatable, Sendable {
    let width: Int
    let height: Int
    let fps: Int
    let bitrateKbps: Int
    let wasAdapted: Bool
    let reason: String?

    var shortLabel: String {
        let hLabel: String
        switch height {
        case 2160...: hLabel = "4K"
        case 1400..<2160: hLabel = "1440p"
        case 1000..<1400: hLabel = "1080p"
        case 700..<1000: hLabel = "720p"
        default: hLabel = "\(width)×\(height)"
        }
        let mbpsStr: String
        if bitrateKbps % 1000 == 0 {
            mbpsStr = "\(bitrateKbps / 1000) Mbps"
        } else {
            mbpsStr = String(format: "%.1f Mbps", Double(bitrateKbps) / 1000.0)
        }
        return "\(hLabel) \(fps)Hz · \(mbpsStr)"
    }
}

enum StreamQualityMath {
    static func recommendedBitrateKbps(width: Int, height: Int, fps: Int) -> Int {
        Int(ffiRecommendedStreamBitrateKbps(
            width: UInt32(max(0, width)),
            height: UInt32(max(0, height)),
            fps: UInt32(max(0, fps))
        ))
    }

    /// Latency-first initial stream profile matching desktop commit c6f6476 / bc6fe6e.
    /// Caps resolution, FPS, and bitrate to prevent EasyTier userspace smoltcp & relay buffer bloat
    /// so iOS/iPadOS streams stay fluid and never freeze solid.
    static func latencyFirstProfile(
        requestedWidth: Int,
        requestedHeight: Int,
        requestedFPS: Int,
        requestedBitrateKbps: Int,
        isMeshTunnel: Bool,
        latencyFirst: Bool,
        peer: MeshPeerTransport?
    ) -> StreamQualityProfile {
        guard isMeshTunnel, latencyFirst else {
            return StreamQualityProfile(
                width: requestedWidth,
                height: requestedHeight,
                fps: requestedFPS,
                bitrateKbps: requestedBitrateKbps,
                wasAdapted: false,
                reason: nil
            )
        }

        var w = requestedWidth
        var h = requestedHeight
        var fps = requestedFPS
        var capKbps = requestedBitrateKbps
        var reason: String? = nil

        func clampResolution(maxW: Int, maxH: Int) {
            if w > maxW || h > maxH {
                let scale = min(Double(maxW) / Double(max(1, w)), Double(maxH) / Double(max(1, h)))
                w = max(1280, (Int((Double(w) * scale).rounded()) / 16) * 16)
                h = max(720, (Int((Double(h) * scale).rounded()) / 16) * 16)
            }
        }

        if let peer {
            let lat = peer.latencyMs
            let loss = peer.lossRate
            if peer.isTCPRelay {
                clampResolution(maxW: 1280, maxH: 720)
                fps = min(fps, 30)
                capKbps = min(capKbps, 4_500)
                reason = "TCP Relay"
            } else if peer.isRelay {
                if lat >= 90 || loss >= 0.03 {
                    clampResolution(maxW: 1280, maxH: 720)
                    fps = min(fps, 30)
                    capKbps = min(capKbps, 4_500)
                } else {
                    clampResolution(maxW: 1920, maxH: 1080)
                    fps = min(fps, 30)
                    capKbps = min(capKbps, 6_000)
                }
                reason = "UDP Relay"
            } else {
                // Direct P2P over EasyTier userspace smoltcp
                if lat >= 100 || loss >= 0.05 {
                    clampResolution(maxW: 1280, maxH: 720)
                    fps = min(fps, 30)
                    capKbps = min(capKbps, 6_000)
                    reason = "High-RTT P2P"
                } else if lat >= 55 || loss >= 0.02 {
                    clampResolution(maxW: 1920, maxH: 1080)
                    fps = min(fps, 60)
                    capKbps = min(capKbps, 10_000)
                    reason = "WAN P2P"
                } else if lat >= 20 {
                    clampResolution(maxW: 1920, maxH: 1080)
                    fps = min(fps, 60)
                    capKbps = min(capKbps, 14_000)
                    reason = "Mesh P2P"
                } else {
                    // Fast LAN/Metro P2P via userspace smoltcp — cap to avoid socket buffer stalls
                    clampResolution(maxW: 2560, maxH: 1440)
                    fps = min(fps, 60)
                    capKbps = min(capKbps, 20_000)
                    reason = "Fast Mesh P2P"
                }
            }
        } else {
            // Peer telemetry not settled yet — start conservative for zero-freeze startup
            clampResolution(maxW: 1920, maxH: 1080)
            fps = min(fps, 60)
            capKbps = min(capKbps, 10_000)
            reason = "Mesh"
        }

        // Keep bitrate aligned with clamped resolution & FPS
        let recForClamped = recommendedBitrateKbps(width: w, height: h, fps: fps)
        let finalBitrate = max(1_500, min(capKbps, recForClamped))
        let changed = (w != requestedWidth || h != requestedHeight || fps != requestedFPS || finalBitrate < requestedBitrateKbps)
        return StreamQualityProfile(
            width: w,
            height: h,
            fps: fps,
            bitrateKbps: finalBitrate,
            wasAdapted: changed,
            reason: changed ? reason : nil
        )
    }

    /// Runtime latency-first step-down ladder when live RTT spikes, FPS collapses under load,
    /// or repeated decoder stalls occur. Preserves aspect ratio cleanly when stepping down.
    static func nextLowerLatencyStep(
        width: Int,
        height: Int,
        fps: Int,
        bitrateKbps: Int
    ) -> StreamQualityProfile? {
        struct Rung {
            let maxW: Int
            let maxH: Int
            let fps: Int
            let bitrateKbps: Int
        }
        let ladder: [Rung] = [
            Rung(maxW: 2560, maxH: 1440, fps: 60, bitrateKbps: 16_000),
            Rung(maxW: 1920, maxH: 1080, fps: 60, bitrateKbps: 12_000),
            Rung(maxW: 1920, maxH: 1080, fps: 60, bitrateKbps: 8_000),
            Rung(maxW: 1920, maxH: 1080, fps: 30, bitrateKbps: 6_000),
            Rung(maxW: 1280, maxH: 720,  fps: 30, bitrateKbps: 4_000),
            Rung(maxW: 1280, maxH: 720,  fps: 30, bitrateKbps: 2_500),
            Rung(maxW: 1280, maxH: 720,  fps: 30, bitrateKbps: 1_500),
        ]

        let curPixels = width * height
        for rung in ladder {
            var nextW = width
            var nextH = height
            if nextW > rung.maxW || nextH > rung.maxH {
                let scale = min(Double(rung.maxW) / Double(max(1, width)), Double(rung.maxH) / Double(max(1, height)))
                nextW = max(1280, (Int((Double(width) * scale).rounded()) / 16) * 16)
                nextH = max(720, (Int((Double(height) * scale).rounded()) / 16) * 16)
            }
            let nextFPS = min(fps, rung.fps)
            let nextBitrate = min(bitrateKbps, rung.bitrateKbps)
            let nextPixels = nextW * nextH

            let meaningfulBitrateDrop = nextBitrate <= Int(Double(bitrateKbps) * 0.80)
            let lowerResolution = nextPixels < curPixels
            let lowerFPS = nextFPS < fps

            if meaningfulBitrateDrop || (lowerResolution && nextBitrate <= bitrateKbps) || (lowerFPS && nextBitrate <= bitrateKbps) {
                if nextW == width && nextH == height && nextFPS == fps && nextBitrate == bitrateKbps {
                    continue
                }
                return StreamQualityProfile(
                    width: nextW,
                    height: nextH,
                    fps: nextFPS,
                    bitrateKbps: max(1_500, nextBitrate),
                    wasAdapted: true,
                    reason: "Auto Latency-First"
                )
            }
        }
        return nil
    }
}

struct StreamPerformanceStats: Equatable, Sendable {
    var codec: String = "HEVC"
    var resolution: String = "--"
    var videoAspectRatio: Double = 16.0 / 9.0
    var fps: Int = 0
    var bitrateMbps: Double = 0
    var hostLatencyMs: Double = 0
    var networkRttMs: Int = 0
    var networkJitterMs: Int = 0
    var transportRoute: String = "Direct"
    var rendererStatus: String = "Connecting..."
}

// MARK: - Sidebar Filter

enum SidebarFilter: String, CaseIterable, Identifiable, Sendable {
    case all
    case online
    case paired
    case gpu

    var id: String { rawValue }

    @MainActor
    var title: String {
        switch self {
        case .all: return L("All", "全部")
        case .online: return L("Online", "在线")
        case .paired: return L("Paired", "已配对")
        case .gpu: return "GPU"
        }
    }
}

// MARK: - Full macOS-Parity Telemetry Models (CPU / Mem / Disk / GPU / Slurm / Processes)

struct GPUInfo: Identifiable, Hashable, Sendable {
    let id = UUID()
    let name: String
    let utilization: Double?
    let memoryUsedMB: Double?
    let memoryTotalMB: Double?
    let temperatureC: Double?
    let powerW: Double?
    let isSleeping: Bool

    var isAMD: Bool {
        let lower = name.lowercased()
        return lower.contains("amd") || lower.contains("radeon") || lower.contains("instinct")
    }

    var memoryFraction: Double? {
        guard let used = memoryUsedMB, let total = memoryTotalMB, total > 0 else { return nil }
        return min(max(used / total, 0), 1)
    }
}

struct RemoteProcess: Identifiable, Hashable, Sendable {
    let id = UUID()
    let name: String
    let cpuPercent: Double
    let memoryPercent: Double
}

enum SlurmNodeCategory: String, Sendable {
    case idle
    case allocated
    case mixed
    case unavailable
    case other

    var label: String {
        switch self {
        case .idle: return "Idle"
        case .allocated: return "Allocated"
        case .mixed: return "Mixed"
        case .unavailable: return "Down"
        case .other: return "Other"
        }
    }
}

struct SlurmNode: Identifiable, Hashable, Sendable {
    var id: String { name }
    let name: String
    let partition: String
    let state: String
    let allocatedCPUs: Int
    let idleCPUs: Int
    let otherCPUs: Int
    let totalCPUs: Int
    let memoryMB: UInt64
    let gres: String
    let features: String

    var category: SlurmNodeCategory {
        let normalized = state.lowercased()
        if normalized.hasPrefix("idle") { return .idle }
        if normalized.hasPrefix("alloc") { return .allocated }
        if normalized.hasPrefix("mix") { return .mixed }
        if normalized.hasPrefix("down") || normalized.hasPrefix("drain") || normalized.hasPrefix("fail") || normalized.hasPrefix("error") || normalized.hasPrefix("maint") {
            return .unavailable
        }
        return .other
    }

    var gpuDescription: String? {
        guard gres.hasPrefix("gpu:"), !gres.contains("(null)") else { return nil }
        let parts = gres.split(separator: ":").map(String.init)
        guard parts.count >= 3 else { return nil }
        return "\(parts[1].uppercased()) ×\(parts[2])"
    }
}

struct SlurmInfo: Equatable, Sendable {
    let nodes: [SlurmNode]

    var idleNodeCount: Int { nodes.filter { $0.category == .idle }.count }
    var allocatedNodeCount: Int { nodes.filter { $0.category == .allocated }.count }
    var mixedNodeCount: Int { nodes.filter { $0.category == .mixed }.count }
    var idleCPUs: Int { nodes.reduce(0) { $0 + $1.idleCPUs } }
    var totalCPUs: Int { nodes.reduce(0) { $0 + $1.totalCPUs } }
}

struct HostMetricsSnapshot: Equatable, Sendable {
    var hostname: String = ""
    var osSummary: String = ""
    var kernel: String = ""
    var architecture: String = ""
    var cpuModel: String = ""
    var cpuCores: Int = 0
    var cpuPercent: Double?
    var load1: Double = 0
    var load5: Double = 0
    var load15: Double = 0
    var uptimeSeconds: UInt64 = 0
    var uptimeText: String = ""
    var memTotalBytes: UInt64 = 0
    var memAvailableBytes: UInt64 = 0
    var swapTotalBytes: UInt64 = 0
    var swapFreeBytes: UInt64 = 0
    var diskTotalBytes: UInt64 = 0
    var diskUsedBytes: UInt64 = 0
    var diskAvailableBytes: UInt64 = 0
    var gpus: [GPUInfo] = []
    var processes: [RemoteProcess] = []
    var slurm: SlurmInfo?
    var homeDir: String = ""
    var sunshineRunning: Bool?
    var sunshineDetectedPort: Int?
    var collectedAt: Date = Date()

    var memUsedBytes: UInt64 {
        memTotalBytes >= memAvailableBytes ? (memTotalBytes - memAvailableBytes) : 0
    }

    var memoryFraction: Double {
        guard memTotalBytes > 0 else { return 0 }
        return min(max(Double(memUsedBytes) / Double(memTotalBytes), 0), 1)
    }

    var swapUsedBytes: UInt64 {
        swapTotalBytes >= swapFreeBytes ? (swapTotalBytes - swapFreeBytes) : 0
    }

    var diskFraction: Double {
        guard diskTotalBytes > 0 else { return 0 }
        return min(max(Double(diskUsedBytes) / Double(diskTotalBytes), 0), 1)
    }
}

// MARK: - Linux Multi-User Host Isolation Profile (1:1 Parity with macOS)

enum LinuxHostDisplayMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case physicalDesktop
    case isolatedVirtualDesktop

    var id: String { rawValue }
}

struct LinuxHostProfile: Identifiable, Codable, Equatable, Sendable {
    var id: UUID
    var hostAlias: String
    var mode: LinuxHostDisplayMode
    var display: String
    var basePort: Int
    var encoder: String
    var captureMethod: String?
    var cudaDeviceIndex: String
    var drmRenderNode: String
    var virtualAudioSink: Bool
    var clipboardSync: Bool
    var autoReconcileOnStart: Bool

    init(
        id: UUID = UUID(),
        hostAlias: String,
        mode: LinuxHostDisplayMode = .physicalDesktop,
        display: String = ":99",
        basePort: Int = 47989,
        encoder: String = "auto",
        captureMethod: String? = "auto",
        cudaDeviceIndex: String = "",
        drmRenderNode: String = "auto",
        virtualAudioSink: Bool = false,
        clipboardSync: Bool = true,
        autoReconcileOnStart: Bool = false
    ) {
        self.id = id
        self.hostAlias = hostAlias
        self.mode = mode
        self.display = display
        self.basePort = basePort
        self.encoder = encoder
        self.captureMethod = captureMethod
        self.cudaDeviceIndex = cudaDeviceIndex
        self.drmRenderNode = drmRenderNode
        self.virtualAudioSink = virtualAudioSink
        self.clipboardSync = clipboardSync
        self.autoReconcileOnStart = autoReconcileOnStart
    }

    var effectiveCaptureMethod: String {
        let raw = (captureMethod ?? "auto").trimmingCharacters(in: .whitespacesAndNewlines)
        return raw.isEmpty ? "auto" : raw
    }

    var configDigest: String {
        let canonical = [
            mode.rawValue,
            display.trimmingCharacters(in: .whitespaces),
            String(basePort),
            encoder.trimmingCharacters(in: .whitespaces),
            effectiveCaptureMethod,
            cudaDeviceIndex.trimmingCharacters(in: .whitespaces),
            drmRenderNode.trimmingCharacters(in: .whitespaces),
            virtualAudioSink ? "1" : "0",
            clipboardSync ? "1" : "0"
        ].joined(separator: "|")
        let digest = SHA256.hash(data: Data(canonical.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}

struct RemoteHostEncoderStatus: Equatable, Sendable {
    var confPath: String = ""
    var encoder: String = "auto"
    var captureMethod: String = "auto"
    var port: Int = 47989
    var adapterName: String = "auto"
    var virtualAudioSink: Bool = false
    var clipboardSync: Bool = true
    var mode: LinuxHostDisplayMode = .physicalDesktop
    var display: String = ":99"
    var sessionType: String = ""
    var activeEncoder: String = ""
    var encoderWarning: String = ""
    var renderNodes: [String] = []
}

// MARK: - SSH Port Forward & SFTP Models

struct SSHPortForwardConfig: Identifiable, Codable, Hashable, Sendable {
    var id: UUID
    var hostId: String
    var label: String
    var localPort: Int
    var remoteHost: String
    var remotePort: Int
    var autoStart: Bool

    init(
        id: UUID = UUID(),
        hostId: String,
        label: String,
        localPort: Int,
        remoteHost: String = "127.0.0.1",
        remotePort: Int,
        autoStart: Bool = false
    ) {
        self.id = id
        self.hostId = hostId
        self.label = label
        self.localPort = localPort
        self.remoteHost = remoteHost
        self.remotePort = remotePort
        self.autoStart = autoStart
    }

    var localURL: URL? {
        URL(string: "http://127.0.0.1:\(localPort)")
    }
}

struct SFTPEntry: Identifiable, Hashable, Sendable {
    var id: String { path }
    let name: String
    let path: String
    let isDir: Bool
    let size: UInt64
    let mtime: UInt64
    let perms: UInt32
}

// MARK: - Host Model

enum HostSource: String, Codable, Sendable {
    case manual
    case synced
}

enum HostProbeState: Equatable, Sendable {
    case idle
    case probing
    case online
    case offline(String)
}

struct HostRecord: Identifiable, Codable, Hashable, Sendable {
    var id: String
    var alias: String
    var address: String
    var virtualIP: String
    var lanIPs: [String]
    var macAddresses: [String]?
    var httpPort: Int
    var httpsPort: Int
    var hasCustomPort: Bool?
    var sshUser: String
    var sshPort: Int
    var sshPassword: String?
    var privateKeyName: String?
    var privateKeyPassphrase: String?
    var proxyJump: String?
    var alternateAliases: [String]?
    var platform: String
    var source: HostSource
    var deviceId: String?
    var isPinned: Bool
    var isPaired: Bool
    var serverName: String
    var controlPlaneOnline: Bool
    var sunshineEnabled: Bool
    var resolution: StreamResolutionPreset
    var refreshRate: StreamRefreshRate
    var codec: StreamCodecPreference
    var autoBitrate: Bool
    var customBitrateKbps: Int
    var latencyFirst: Bool
    var preferredAppTitle: String
    var notes: String

    init(
        id: String = UUID().uuidString,
        alias: String,
        address: String,
        virtualIP: String = "",
        lanIPs: [String] = [],
        macAddresses: [String]? = nil,
        httpPort: Int = 47989,
        httpsPort: Int = 47984,
        hasCustomPort: Bool? = nil,
        sshUser: String = "",
        sshPort: Int = 22,
        sshPassword: String? = nil,
        privateKeyName: String? = nil,
        privateKeyPassphrase: String? = nil,
        proxyJump: String? = nil,
        alternateAliases: [String]? = nil,
        platform: String = "linux",
        source: HostSource = .manual,
        deviceId: String? = nil,
        isPinned: Bool = false,
        isPaired: Bool = false,
        serverName: String = "",
        controlPlaneOnline: Bool = false,
        sunshineEnabled: Bool = true,
        resolution: StreamResolutionPreset = .hd1080,
        refreshRate: StreamRefreshRate = .hz60,
        codec: StreamCodecPreference = .auto,
        autoBitrate: Bool = true,
        customBitrateKbps: Int = 20_000,
        latencyFirst: Bool = true,
        preferredAppTitle: String = "Desktop",
        notes: String = ""
    ) {
        self.id = id
        self.alias = alias
        self.address = address
        self.virtualIP = virtualIP
        self.lanIPs = lanIPs
        self.macAddresses = macAddresses
        self.httpPort = httpPort
        self.httpsPort = httpsPort
        self.hasCustomPort = hasCustomPort
        self.sshUser = sshUser
        self.sshPort = sshPort
        self.sshPassword = sshPassword
        self.privateKeyName = privateKeyName
        self.privateKeyPassphrase = privateKeyPassphrase
        self.proxyJump = proxyJump
        self.alternateAliases = alternateAliases
        self.platform = platform
        self.source = source
        self.deviceId = deviceId
        self.isPinned = isPinned
        self.isPaired = isPaired
        self.serverName = serverName
        self.controlPlaneOnline = controlPlaneOnline
        self.sunshineEnabled = sunshineEnabled
        self.resolution = resolution
        self.refreshRate = refreshRate
        self.codec = codec
        self.autoBitrate = autoBitrate
        self.customBitrateKbps = customBitrateKbps
        self.latencyFirst = latencyFirst
        self.preferredAppTitle = preferredAppTitle
        self.notes = notes
    }

    var candidateAddresses: [String] {
        var result: [String] = []
        func appendUnique(_ ip: String) {
            let trimmed = ip.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !result.contains(trimmed) else { return }
            result.append(trimmed)
        }
        if source == .manual {
            appendUnique(address)
            lanIPs.forEach(appendUnique)
            appendUnique(virtualIP)
        } else {
            lanIPs.forEach(appendUnique)
            appendUnique(virtualIP)
            appendUnique(address)
        }
        return result
    }

    var primaryDisplayAddress: String {
        if !address.isEmpty { return address }
        if let lan = lanIPs.first, !lan.isEmpty { return lan }
        return virtualIP
    }

    var sshCommandString: String {
        let userPart = sshUser.isEmpty ? "" : "\(sshUser)@"
        let hostPart = virtualIP.isEmpty ? primaryDisplayAddress : virtualIP
        let portPart = (sshPort > 0 && sshPort != 22) ? " -p \(sshPort)" : ""
        return "ssh\(portPart) \(userPart)\(hostPart)"
    }

    func webUIURL(using activeAddress: String? = nil) -> URL? {
        let host = (activeAddress?.isEmpty == false ? activeAddress! : primaryDisplayAddress)
        guard !host.isEmpty else { return nil }
        return URL(string: "https://\(host):\(httpPort + 1)")
    }
}

struct HostProbeSnapshot: Equatable, Sendable {
    var state: HostProbeState = .idle
    var activeAddress: String?
    var sshActiveAddress: String?
    var sshActivePort: Int?
    var sshReachable: Bool = false
    var sunshineReachable: Bool = false
    var fileAgentReachable: Bool = false
    var fileAgentAddress: String?
    var fileAgentPort: Int?
    var peerHomeDirectory: String?
    var isMeshTunnel: Bool = false
    var probeHttpPort: Int?
    var probeHttpsPort: Int?
    var routeTag: String = ""
    var serverInfo: SunshineServerInfo?
    var metrics: HostMetricsSnapshot?
    var probeRttMs: Int?
    var lastUpdated: Date?

    var isOnline: Bool {
        if case .online = state { return true }
        return false
    }
}

enum SecondaryDisplayPlacement: String, CaseIterable, Identifiable, Codable, Sendable {
    case left
    case right
    case top
    case bottom

    var id: String { rawValue }

    @MainActor
    var label: String {
        switch self {
        case .left: return L("Left", "左侧")
        case .right: return L("Right", "右侧")
        case .top: return L("Top", "上方")
        case .bottom: return L("Bottom", "下方")
        }
    }
}

struct ActiveStreamTarget: Identifiable, Sendable {
    let id = UUID()
    let host: HostRecord
    let address: String
    let httpPort: Int
    let appTitle: String
    let width: Int
    let height: Int
    let fps: Int
    let bitrateKbps: Int
    let codec: StreamCodecPreference
    let inputMode: StreamInputMode
    let isMeshTunnel: Bool
    let isRelayRoute: Bool
    let autoAdaptQuality: Bool
    let initialAdaptNotice: String?
    let routeLabel: String
    let enablePrivacyScreen: Bool
    let enableVirtualDisplay: Bool
    let virtualDisplayMode: String
    let virtualDisplayPlacement: SecondaryDisplayPlacement
    let sshHost: String
    let sshPort: Int
    let sshUser: String
    let sshPassword: String
    let privateKeyName: String?
    let privateKeyPassphrase: String?
    let preferredDisplay: String?
    let peerClipboardHost: String?
    let peerClipboardPort: Int
    let peerClipboardToken: String
    let peerClientToken: String
    let isEphemeralAuth: Bool
}

// MARK: - Formatting Helpers

enum DisplayFormat {
    static func bytes(_ value: UInt64) -> String {
        let units = ["B", "KB", "MB", "GB", "TB"]
        var size = Double(value)
        var unit = 0
        while size >= 1024 && unit < units.count - 1 {
            size /= 1024
            unit += 1
        }
        if unit <= 1 {
            return String(format: "%.0f %@", size, units[unit])
        }
        return String(format: "%.1f %@", size, units[unit])
    }

    static func percent(_ fraction: Double) -> String {
        String(format: "%.0f%%", min(max(fraction, 0), 1) * 100.0)
    }

    static func number(_ value: Double) -> String {
        String(format: "%.2f", value)
    }

    static func uptime(_ seconds: UInt64) -> String {
        guard seconds > 0 else { return "--" }
        let days = seconds / 86400
        let hours = (seconds % 86400) / 3600
        let mins = (seconds % 3600) / 60
        if days > 0 { return "\(days)d \(hours)h \(mins)m" }
        if hours > 0 { return "\(hours)h \(mins)m" }
        return "\(mins)m"
    }

    static func time(_ date: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f.string(from: date)
    }
}
