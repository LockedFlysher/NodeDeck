import Foundation

public enum StreamResolutionPreset: String, CaseIterable, Identifiable, Codable, Sendable {
    case hd720 = "720p"
    case hd1080 = "1080p"
    case qhd1440 = "1440p"
    case uhd4k = "4K"

    public var id: String { rawValue }

    public var width: Int {
        switch self {
        case .hd720: return 1280
        case .hd1080: return 1920
        case .qhd1440: return 2560
        case .uhd4k: return 3840
        }
    }

    public var height: Int {
        switch self {
        case .hd720: return 720
        case .hd1080: return 1080
        case .qhd1440: return 1440
        case .uhd4k: return 2160
        }
    }

    public var label: String { rawValue }

    public init?(width: Int, height: Int) {
        switch (width, height) {
        case (1280, 720): self = .hd720
        case (1920, 1080): self = .hd1080
        case (2560, 1440): self = .qhd1440
        case (3840, 2160): self = .uhd4k
        default: return nil
        }
    }

    public func modeString(fps: Int) -> String {
        "\(width)x\(height)x\(fps)"
    }
}

public enum StreamRefreshRate: Int, CaseIterable, Identifiable, Codable, Sendable {
    case hz30 = 30
    case hz60 = 60
    case hz120 = 120
    case hz144 = 144
    case hz165 = 165

    public var id: Int { rawValue }
    public var fps: Int { rawValue }
    public var label: String { "\(rawValue)Hz" }
    public var clientRefreshRateX100: Int { rawValue * 100 }
}

public enum StreamQualityMath {
    /// Computes a recommended Moonlight/Sunshine video bitrate (in kbps) scaled smoothly
    /// by resolution pixel count and refresh rate, rounded to 2 Mbps increments (4..120 Mbps).
    /// Delegated directly to Rust `nodedeck_core::recommended_stream_bitrate_kbps` via UniFFI.
    public static func recommendedBitrateKbps(width: Int, height: Int, fps: Int) -> Int {
        Int(ffiRecommendedStreamBitrateKbps(
            width: UInt32(max(0, width)),
            height: UInt32(max(0, height)),
            fps: UInt32(max(0, fps))
        ))
    }
}
