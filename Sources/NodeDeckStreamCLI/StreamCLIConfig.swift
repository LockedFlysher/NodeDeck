import CMoonlightCommon
import Foundation

// MARK: - Stream Enums & Exit Report

public enum StreamCodecPreference: String, Equatable, Sendable {
    case auto
    case hevc
    case h264
    case av1

    public init?(cliValue: String) {
        switch cliValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "", "auto":
            self = .auto
        case "hevc", "h265", "h.265":
            self = .hevc
        case "h264", "h.264", "avc":
            self = .h264
        case "av1":
            self = .av1
        default:
            return nil
        }
    }

    /// VideoToolbox / AVSampleBufferDisplayLayer supports hardware HEVC & H.264 decoding.
    /// For `av1`, advertise HEVC + H.264 fallback so Sunshine always negotiates a codec
    /// that our Annex-B -> CMVideoFormatDescription pipeline decodes cleanly.
    public var limelightSupportedFormats: Int32 {
        switch self {
        case .h264:
            return Int32(VIDEO_FORMAT_H264)
        case .hevc:
            return Int32(VIDEO_FORMAT_H265)
        case .auto, .av1:
            return Int32(VIDEO_FORMAT_H265 | VIDEO_FORMAT_H264)
        }
    }
}

public enum StreamHWAccelPreference: String, Equatable, Sendable {
    case auto
    case videotoolbox
    case none

    public init?(cliValue: String) {
        switch cliValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "", "auto":
            self = .auto
        case "videotoolbox", "vt", "hw":
            self = .videotoolbox
        case "none", "sw", "software":
            self = .none
        default:
            // Tolerate cross-platform hwaccel values (e.g. d3d11va/vaapi/cuda) passed by shared callers.
            self = .auto
        }
    }
}

public enum StreamLanguage: String, Equatable, Sendable {
    case zh
    case en

    public init(cliValue: String) {
        let lower = cliValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        self = lower.hasPrefix("en") ? .en : .zh
    }

    public func t(_ zh: String, _ en: String) -> String {
        self == .en ? en : zh
    }
}

public enum StreamTransportKind: Equatable, Sendable {
    case p2pUdp
    case p2pTcp
    case udpRelay
    case tcpRelay
    case direct

    public static func classify(label: String) -> StreamTransportKind {
        let lower = label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower.contains("tcp") && lower.contains("relay") { return .tcpRelay }
        if lower.contains("udp") && lower.contains("relay") { return .udpRelay }
        if lower.contains("relay") || lower.contains("tunnel") { return .udpRelay }
        if lower.contains("p2p") && lower.contains("tcp") { return .p2pTcp }
        if lower.contains("p2p") { return .p2pUdp }
        return .direct
    }

    public static func defaultRoute(for host: String) -> (label: String, kind: StreamTransportKind) {
        let addr = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if addr == "127.0.0.1" || addr == "::1" || addr == "localhost" {
            return ("SSH Tunnel", .tcpRelay)
        }
        if addr.hasPrefix("10.100.") {
            return ("Room Mesh", .direct)
        }
        if addr.hasPrefix("10.99.") {
            return ("Mesh", .direct)
        }
        if addr.hasPrefix("100.") {
            return ("Mesh / Tailscale", .direct)
        }
        if addr.hasPrefix("192.168.") || addr.hasPrefix("10.")
            || addr.hasPrefix("172.16.") || addr.hasPrefix("172.17.")
            || addr.hasPrefix("172.18.") || addr.hasPrefix("172.19.")
            || addr.hasPrefix("172.2") || addr.hasPrefix("172.30.") || addr.hasPrefix("172.31.")
        {
            return ("LAN Direct", .direct)
        }
        return ("Direct", .direct)
    }
}

public struct StreamPerformanceStats: Equatable, Sendable {
    public var codec: String = "HEVC (VideoToolbox)"
    public var resolution: String = "1920×1080"
    public var videoAspectRatio: Double = 16.0 / 9.0
    public var fps: Int = 0
    public var bitrateMbps: Double = 0.0
    public var hostLatencyMs: Double = 0.0
    public var networkRttMs: Int = 0
    public var networkJitterMs: Int = 0
    public var transportRoute: String = "Direct"
    public var transportKind: StreamTransportKind = .direct
    public var rendererStatus: String = "Ready"
}

public struct StreamExitReport: Codable, Equatable, Sendable {
    public let remoteTerminated: Bool
    public let code: Int32
    public let messageZh: String
    public let messageEn: String

    enum CodingKeys: String, CodingKey {
        case remoteTerminated = "remote_terminated"
        case code
        case messageZh = "message_zh"
        case messageEn = "message_en"
    }

    public init(remoteTerminated: Bool, code: Int32, messageZh: String, messageEn: String) {
        self.remoteTerminated = remoteTerminated
        self.code = code
        self.messageZh = messageZh
        self.messageEn = messageEn
    }

    public static func userDisconnect() -> StreamExitReport {
        StreamExitReport(
            remoteTerminated: false,
            code: 0,
            messageZh: "用户已断开远程桌面连接。",
            messageEn: "Remote desktop session disconnected by user."
        )
    }

    public static func remoteTermination(code: Int32) -> StreamExitReport {
        let (zh, en) = explainTerminationReason(errorCode: code)
        return StreamExitReport(
            remoteTerminated: true,
            code: code,
            messageZh: zh,
            messageEn: en
        )
    }

    public static func explainTerminationReason(errorCode: Int32) -> (zh: String, en: String) {
        switch errorCode {
        case 0:
            return (
                "远程桌面会话已被远端结束（可能被其他设备接管连接，或远端桌面服务已停止/重启）。",
                "Remote session ended by host (another device may have taken over the session, or the remote host stopped/restarted)."
            )
        case -1:
            return (
                "与远端主机的控制通道已断开（可能是网络波动、组网重连，或会话被其他设备抢占）。",
                "Lost control connection to host (network drop, mesh reconnect, or session taken over by another device)."
            )
        case -100:
            return (
                "未收到远端视频流数据（UDP 47998 视频端口可能被防火墙拦截，或链路丢包严重，错误码 -100）。",
                "No video traffic received from host (UDP 47998 may be blocked or severe packet loss, error -100)."
            )
        case -101:
            return (
                "未能解出完整视频帧（中继拥塞或远端无可用显示器/编码器异常，错误码 -101）。建议降低分辨率或帧率后重试。",
                "No decodable video frame received (relay congestion or remote display/encoder issue, error -101). Try lowering resolution or FPS."
            )
        case -102:
            return (
                "远端主机在建立画面后意外中止了串流（编码器异常、无可用屏幕或会话被其他设备抢占，错误码 -102）。",
                "Host unexpectedly terminated the stream right after start (encoder error, no display, or preempted, error -102)."
            )
        case -103:
            return (
                "远端正在播放受 DRM 版权保护的内容，系统禁止捕获该画面（错误码 -103）。",
                "Stream stopped because the host is displaying DRM-protected content (error -103)."
            )
        case -104:
            return (
                "远端视频帧格式/色彩空间转换失败（建议在远端切换编码器或关闭 HDR，错误码 -104）。",
                "Remote host failed to convert video frame format (try changing encoder or disabling HDR, error -104)."
            )
        default:
            return (
                "远程桌面连接意外中断（错误码 \(errorCode)），请检查网络或远端主机状态后重连。",
                "Remote desktop connection terminated unexpectedly (error \(errorCode)). Check network or host status and reconnect."
            )
        }
    }

    public func write(toPath path: String) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var data = try encoder.encode(self)
        data.append(0x0A)
        let url = URL(fileURLWithPath: path)
        let parent = url.deletingLastPathComponent()
        if !FileManager.default.fileExists(atPath: parent.path) {
            try? FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        }
        try data.write(to: url, options: .atomic)
    }
}

// MARK: - CLI Configuration & Parser

public struct StreamCLIConfig: Equatable, Sendable {
    public let host: String
    public let alias: String
    public let appVersion: String
    public let gfeVersion: String
    public let rtspURL: String
    public let rikeyHex: String
    public let rikeyData: Data
    public let rikeyId: UInt32
    public let width: Int
    public let height: Int
    public let fps: Int
    public let bitrateKbps: Int
    public let serverCodecModeSupport: UInt32
    public let codec: StreamCodecPreference
    public let hwaccel: StreamHWAccelPreference
    public let remoteOS: String
    public let language: StreamLanguage
    public let initialRoute: String?
    public let routeFile: String?
    public let exitFile: String?
    public let startFullscreen: Bool
    public let fillScreen: Bool
    public let secondaryDisplay: Bool
    public let peerHost: String?
    public let peerPort: Int
    public let peerToken: String?
    public let peerClientToken: String
    public let texturePort: UInt16
    public let textureToken: String

    public var isTexturePipeMode: Bool {
        texturePort > 0
    }

    public var displayName: String {
        alias.isEmpty ? host : alias
    }

    public var isMeshAddress: Bool {
        host.hasPrefix("10.99.") || host.hasPrefix("10.100.")
    }

    public var isRemoteMacOS: Bool {
        let lower = remoteOS.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower.contains("mac") || lower.contains("darwin") {
            return true
        }
        if lower.isEmpty && alias.lowercased().contains("mac") {
            return true
        }
        return false
    }

    /// macOS -> Windows/Linux maps Cmd -> Ctrl by default; macOS -> macOS stays 1:1.
    public var defaultSwapCmdToCtrl: Bool {
        !isRemoteMacOS
    }

    public var resolvedPeerHost: String? {
        guard let token = peerToken, !token.isEmpty else { return nil }
        if let ph = peerHost, !ph.isEmpty { return ph }
        return host
    }

    public var hasPeerAPI: Bool {
        resolvedPeerHost != nil && !(peerToken ?? "").isEmpty
    }

    public var initialWindowTitle: String {
        if secondaryDisplay {
            return language.t("NodeDeck 无线副屏 — \(displayName)", "NodeDeck Side Display — \(displayName)")
        }
        return "NodeDeck — \(displayName)"
    }

    public static let usageText: String = """
    NodeDeck Native macOS Hardware Streamer (VideoToolbox + AVSampleBufferDisplayLayer + Limelight)

    Usage:
      nodedeck-stream --host <addr> --rtsp <url> --rikey <32-hex> --rikeyid <uint32> [options]

    Required Flags:
      --host <addr>               Remote Sunshine host IP or hostname
      --rtsp <rtsp_url>           Pre-negotiated RTSP session URL
      --rikey <32-hex-chars>      16-byte remote input AES-128 key (32 hex chars)
      --rikeyid <uint32>          Remote input AES IV key ID

    Stream & Protocol Options:
      --alias <name>              Display alias for window title & HUD
      --appver <ver>              Sunshine server appversion (default: 7.1.431.-1)
      --gfever <ver>              Sunshine server GfeVersion (default: 3.23.0.74)
      --width <int>               Stream width in pixels (default: 1920)
      --height <int>              Stream height in pixels (default: 1080)
      --fps <int>                 Target refresh rate / FPS (default: 60)
      --bitrate <kbps>            Target video bitrate in kbps (default: 20000)
      --codec-support <uint32>    Sunshine ServerCodecModeSupport bitmask (default: 0)
      --codec <auto|hevc|h264|av1>
                                  Preferred video codec (default: auto)
      --hwaccel <auto|videotoolbox|none>
                                  Hardware decode preference (default: auto)

    UX, Input & Integration Options:
      --remote-os <macos|windows|linux>
                                  Remote host OS for Cmd<->Ctrl mapping (default: linux)
      --lang <zh|en>              HUD language (default: zh)
      --route <badge>             Initial transport route badge for HUD
      --route-file <path>         Path polled every 2s for live route badge updates
      --exit-file <path>          Path to write JSON disconnect report on exit
      --fullscreen                Start in native macOS fullscreen mode
      --fill-screen               Fill viewport (aspect-fill) instead of letterbox
      --secondary-display         Wireless extended secondary display mode

    Optional Peer Agent Integration (Privacy Screen & Clipboard Sync):
      --peer-host <addr>          PeerFS host address (default: --host)
      --peer-port <port>          PeerFS TCP port (default: 48025)
      --peer-token <tok>          Mesh auth token (X-NodeDeck-Mesh-Auth)
      --peer-client-token <ctok>  Optional client token (X-NodeDeck-Client-Token)

    Headless Embedded Texture-Pipe Mode (Flutter Unified Viewport):
      --texture-port <uint16>     Loopback TCP port on 127.0.0.1 for headless BGRA texture pipe (0 = standalone NSWindow)
      --texture-token <hex>       Optional 32-hex auth token sent as `AUTH <token>\\n`

    General:
      -h, --help                  Show this help text and exit 0
    """

    public static func hexToBytes(_ hex: String) -> Data? {
        let trimmed = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count == 32 else { return nil }
        var data = Data(capacity: 16)
        var idx = trimmed.startIndex
        for _ in 0..<16 {
            let next = trimmed.index(idx, offsetBy: 2)
            guard let byte = UInt8(trimmed[idx..<next], radix: 16) else { return nil }
            data.append(byte)
            idx = next
        }
        return data
    }
}

public enum StreamCLIParseResult: Equatable, Sendable {
    case help(String)
    case run(StreamCLIConfig)
    case error(String)
}

public enum StreamCLIParser {
    /// Parses CLI arguments (expects `CommandLine.arguments`, where index 0 is the executable path;
    /// pass `includesExecutableName: false` when passing only flag arguments in tests).
    public static func parse(
        arguments: [String],
        includesExecutableName: Bool = true
    ) -> StreamCLIParseResult {
        let rawArgs = includesExecutableName ? Array(arguments.dropFirst()) : arguments

        // Expand `--flag=value` tokens into `["--flag", "value"]` for uniform parsing.
        var tokens: [String] = []
        tokens.reserveCapacity(rawArgs.count)
        for arg in rawArgs {
            if arg.hasPrefix("--"), let eqIdx = arg.firstIndex(of: "=") {
                let flag = String(arg[..<eqIdx])
                let val = String(arg[arg.index(after: eqIdx)...])
                tokens.append(flag)
                tokens.append(val)
            } else {
                tokens.append(arg)
            }
        }

        // Check help first so `--help` always succeeds regardless of missing required flags.
        for tok in tokens {
            if tok == "--help" || tok == "-h" {
                return .help(StreamCLIConfig.usageText)
            }
        }

        var host: String?
        var alias = ""
        var appVersion = "7.1.431.-1"
        var gfeVersion = "3.23.0.74"
        var rtspURL: String?
        var rikeyHex: String?
        var rikeyId: UInt32?
        var width = 1920
        var height = 1080
        var fps = 60
        var bitrateKbps = 20000
        var codecSupport: UInt32 = 0
        var codec: StreamCodecPreference = .auto
        var hwaccel: StreamHWAccelPreference = .auto
        var remoteOS = "linux"
        var language: StreamLanguage = .zh
        var initialRoute: String?
        var routeFile: String?
        var exitFile: String?
        var startFullscreen = false
        var fillScreen = false
        var secondaryDisplay = false
        var peerHost: String?
        var peerPort = 48025
        var peerToken: String?
        var peerClientToken = ""
        var texturePort: UInt16 = 0
        var textureToken = ""

        var i = 0
        func nextValue(for flag: String) -> String? {
            guard i + 1 < tokens.count else { return nil }
            i += 1
            return tokens[i]
        }

        while i < tokens.count {
            let flag = tokens[i]
            switch flag {
            case "--fullscreen":
                startFullscreen = true
            case "--fill-screen":
                fillScreen = true
            case "--secondary-display":
                secondaryDisplay = true
            case "--host":
                guard let v = nextValue(for: flag) else { return .error("Missing value for \(flag)") }
                host = v
            case "--alias":
                guard let v = nextValue(for: flag) else { return .error("Missing value for \(flag)") }
                alias = v
            case "--appver":
                guard let v = nextValue(for: flag) else { return .error("Missing value for \(flag)") }
                if !v.isEmpty { appVersion = v }
            case "--gfever":
                guard let v = nextValue(for: flag) else { return .error("Missing value for \(flag)") }
                if !v.isEmpty { gfeVersion = v }
            case "--rtsp":
                guard let v = nextValue(for: flag) else { return .error("Missing value for \(flag)") }
                rtspURL = v
            case "--rikey":
                guard let v = nextValue(for: flag) else { return .error("Missing value for \(flag)") }
                rikeyHex = v
            case "--rikeyid":
                guard let v = nextValue(for: flag) else { return .error("Missing value for \(flag)") }
                guard let parsed = UInt32(v) else { return .error("Invalid --rikeyid value '\(v)' (expected uint32)") }
                rikeyId = parsed
            case "--width":
                guard let v = nextValue(for: flag) else { return .error("Missing value for \(flag)") }
                guard let parsed = Int(v), parsed > 0 else { return .error("Invalid --width value '\(v)'") }
                width = parsed
            case "--height":
                guard let v = nextValue(for: flag) else { return .error("Missing value for \(flag)") }
                guard let parsed = Int(v), parsed > 0 else { return .error("Invalid --height value '\(v)'") }
                height = parsed
            case "--fps":
                guard let v = nextValue(for: flag) else { return .error("Missing value for \(flag)") }
                guard let parsed = Int(v), parsed > 0 else { return .error("Invalid --fps value '\(v)'") }
                fps = parsed
            case "--bitrate":
                guard let v = nextValue(for: flag) else { return .error("Missing value for \(flag)") }
                guard let parsed = Int(v), parsed > 0 else { return .error("Invalid --bitrate value '\(v)'") }
                bitrateKbps = parsed
            case "--codec-support":
                guard let v = nextValue(for: flag) else { return .error("Missing value for \(flag)") }
                if let u = UInt32(v) {
                    codecSupport = u
                } else if let s = Int32(v) {
                    codecSupport = UInt32(bitPattern: s)
                } else {
                    return .error("Invalid --codec-support value '\(v)' (expected uint32)")
                }
            case "--codec":
                guard let v = nextValue(for: flag) else { return .error("Missing value for \(flag)") }
                guard let parsed = StreamCodecPreference(cliValue: v) else {
                    return .error("Invalid --codec value '\(v)' (expected auto|hevc|h264|av1)")
                }
                codec = parsed
            case "--hwaccel":
                guard let v = nextValue(for: flag) else { return .error("Missing value for \(flag)") }
                guard let parsed = StreamHWAccelPreference(cliValue: v) else {
                    return .error("Invalid --hwaccel value '\(v)' (expected auto|videotoolbox|none)")
                }
                hwaccel = parsed
            case "--remote-os":
                guard let v = nextValue(for: flag) else { return .error("Missing value for \(flag)") }
                remoteOS = v
            case "--lang":
                guard let v = nextValue(for: flag) else { return .error("Missing value for \(flag)") }
                language = StreamLanguage(cliValue: v)
            case "--route":
                guard let v = nextValue(for: flag) else { return .error("Missing value for \(flag)") }
                initialRoute = v.isEmpty ? nil : v
            case "--route-file":
                guard let v = nextValue(for: flag) else { return .error("Missing value for \(flag)") }
                routeFile = v.isEmpty ? nil : v
            case "--exit-file":
                guard let v = nextValue(for: flag) else { return .error("Missing value for \(flag)") }
                exitFile = v.isEmpty ? nil : v
            case "--peer-host":
                guard let v = nextValue(for: flag) else { return .error("Missing value for \(flag)") }
                peerHost = v.isEmpty ? nil : v
            case "--peer-port":
                guard let v = nextValue(for: flag) else { return .error("Missing value for \(flag)") }
                guard let parsed = Int(v), (1...65535).contains(parsed) else {
                    return .error("Invalid --peer-port value '\(v)'")
                }
                peerPort = parsed
            case "--peer-token":
                guard let v = nextValue(for: flag) else { return .error("Missing value for \(flag)") }
                peerToken = v.isEmpty ? nil : v
            case "--peer-client-token":
                guard let v = nextValue(for: flag) else { return .error("Missing value for \(flag)") }
                peerClientToken = v
            case "--texture-port":
                guard let v = nextValue(for: flag) else { return .error("Missing value for \(flag)") }
                guard let parsed = UInt16(v) else {
                    return .error("Invalid --texture-port value '\(v)' (expected uint16 0..65535)")
                }
                texturePort = parsed
            case "--texture-token":
                guard let v = nextValue(for: flag) else { return .error("Missing value for \(flag)") }
                textureToken = v.trimmingCharacters(in: .whitespacesAndNewlines)
            default:
                return .error("Unknown argument: \(flag)")
            }
            i += 1
        }

        guard let hostVal = host, !hostVal.isEmpty else {
            return .error("Missing required flag --host <addr>")
        }
        guard let rtspVal = rtspURL, !rtspVal.isEmpty else {
            return .error("Missing required flag --rtsp <rtsp_url>")
        }
        guard let rikeyVal = rikeyHex, !rikeyVal.isEmpty else {
            return .error("Missing required flag --rikey <32-hex-chars>")
        }
        guard let rikeyBytes = StreamCLIConfig.hexToBytes(rikeyVal) else {
            return .error("Invalid --rikey '\(rikeyVal)': expected exactly 32 hexadecimal characters (16 bytes)")
        }
        guard let rikeyIdVal = rikeyId else {
            return .error("Missing required flag --rikeyid <uint32>")
        }

        let config = StreamCLIConfig(
            host: hostVal,
            alias: alias,
            appVersion: appVersion,
            gfeVersion: gfeVersion,
            rtspURL: rtspVal,
            rikeyHex: rikeyVal,
            rikeyData: rikeyBytes,
            rikeyId: rikeyIdVal,
            width: width,
            height: height,
            fps: fps,
            bitrateKbps: bitrateKbps,
            serverCodecModeSupport: codecSupport,
            codec: codec,
            hwaccel: hwaccel,
            remoteOS: remoteOS,
            language: language,
            initialRoute: initialRoute,
            routeFile: routeFile,
            exitFile: exitFile,
            startFullscreen: startFullscreen,
            fillScreen: fillScreen,
            secondaryDisplay: secondaryDisplay,
            peerHost: peerHost,
            peerPort: peerPort,
            peerToken: peerToken,
            peerClientToken: peerClientToken,
            texturePort: texturePort,
            textureToken: textureToken
        )
        return .run(config)
    }
}
