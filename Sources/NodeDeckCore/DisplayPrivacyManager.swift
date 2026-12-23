import AppKit
import CNodeDeckDisplay
import CoreGraphics
import Foundation

public enum VirtualDisplayMode: String, Codable, CaseIterable, Equatable, Sendable {
    case extend
    case isolated
    case matchClient = "match_client"

    public static func parse(_ raw: String?) -> VirtualDisplayMode {
        switch (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "extend", "secondary", "wireless_secondary":
            return .extend
        case "match_client", "match-client", "matchclient", "fit_client", "fill":
            return .matchClient
        default:
            return .isolated
        }
    }
}

public enum VirtualDisplayPlacement: String, Codable, CaseIterable, Equatable, Sendable {
    case left
    case right
    case top
    case bottom

    public static func parse(_ raw: String?) -> VirtualDisplayPlacement {
        switch (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "left": return .left
        case "top", "above": return .top
        case "bottom", "below": return .bottom
        default: return .right
        }
    }

    public var cPlacement: Int32 {
        switch self {
        case .right: return Int32(NDDisplayPlacementRight.rawValue)
        case .left: return Int32(NDDisplayPlacementLeft.rawValue)
        case .top: return Int32(NDDisplayPlacementTop.rawValue)
        case .bottom: return Int32(NDDisplayPlacementBottom.rawValue)
        }
    }

    public var zhLabel: String {
        switch self {
        case .left: return "左侧"
        case .right: return "右侧"
        case .top: return "上方"
        case .bottom: return "下方"
        }
    }

    public var enLabel: String {
        switch self {
        case .left: return "Left"
        case .right: return "Right"
        case .top: return "Top"
        case .bottom: return "Bottom"
        }
    }
}

public struct HostDisplayInfo: Codable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let width: Int
    public let height: Int
    public let isVirtual: Bool
    public let isPrimary: Bool
    public let isBuiltin: Bool
    public let supportsBacklight: Bool

    enum CodingKeys: String, CodingKey {
        case id, name, width, height
        case isVirtual = "is_virtual"
        case isPrimary = "is_primary"
        case isBuiltin = "is_builtin"
        case supportsBacklight = "supports_backlight"
    }

    public init(
        id: String,
        name: String,
        width: Int,
        height: Int,
        isVirtual: Bool,
        isPrimary: Bool,
        isBuiltin: Bool,
        supportsBacklight: Bool
    ) {
        self.id = id
        self.name = name
        self.width = width
        self.height = height
        self.isVirtual = isVirtual
        self.isPrimary = isPrimary
        self.isBuiltin = isBuiltin
        self.supportsBacklight = supportsBacklight
    }
}

public struct DisplayPrivacyStatus: Codable, Equatable, Sendable {
    public let ok: Bool
    public let os: String
    public let privacyActive: Bool
    public let privacyMethod: String
    public let virtualDisplayActive: Bool
    public let virtualDisplaySupported: Bool
    public let virtualDisplayId: String
    public let virtualDisplayName: String
    public let virtualDisplayMode: String
    public let virtualDisplayPlacement: String
    public let virtualDisplayWidth: Int
    public let virtualDisplayHeight: Int
    public let virtualDisplayFps: Int
    public let virtualDisplayHiDPI: Bool
    public let virtualDisplayBackend: String
    public let displays: [HostDisplayInfo]
    public let message: String

    enum CodingKeys: String, CodingKey {
        case ok, os, displays, message
        case privacyActive = "privacy_active"
        case privacyMethod = "privacy_method"
        case virtualDisplayActive = "virtual_display_active"
        case virtualDisplaySupported = "virtual_display_supported"
        case virtualDisplayId = "virtual_display_id"
        case virtualDisplayName = "virtual_display_name"
        case virtualDisplayMode = "virtual_display_mode"
        case virtualDisplayPlacement = "virtual_display_placement"
        case virtualDisplayWidth = "virtual_display_width"
        case virtualDisplayHeight = "virtual_display_height"
        case virtualDisplayFps = "virtual_display_fps"
        case virtualDisplayHiDPI = "virtual_display_hidpi"
        case virtualDisplayBackend = "virtual_display_backend"
    }

    public init(
        ok: Bool,
        os: String = "macos",
        privacyActive: Bool,
        privacyMethod: String,
        virtualDisplayActive: Bool,
        virtualDisplaySupported: Bool,
        virtualDisplayId: String,
        virtualDisplayName: String,
        virtualDisplayMode: String = "none",
        virtualDisplayPlacement: String = "right",
        virtualDisplayWidth: Int = 0,
        virtualDisplayHeight: Int = 0,
        virtualDisplayFps: Int = 0,
        virtualDisplayHiDPI: Bool = true,
        virtualDisplayBackend: String = "cg_virtual_display",
        displays: [HostDisplayInfo],
        message: String
    ) {
        self.ok = ok
        self.os = os
        self.privacyActive = privacyActive
        self.privacyMethod = privacyMethod
        self.virtualDisplayActive = virtualDisplayActive
        self.virtualDisplaySupported = virtualDisplaySupported
        self.virtualDisplayId = virtualDisplayId
        self.virtualDisplayName = virtualDisplayName
        self.virtualDisplayMode = virtualDisplayMode
        self.virtualDisplayPlacement = virtualDisplayPlacement
        self.virtualDisplayWidth = virtualDisplayWidth
        self.virtualDisplayHeight = virtualDisplayHeight
        self.virtualDisplayFps = virtualDisplayFps
        self.virtualDisplayHiDPI = virtualDisplayHiDPI
        self.virtualDisplayBackend = virtualDisplayBackend
        self.displays = displays
        self.message = message
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ok = try c.decodeIfPresent(Bool.self, forKey: .ok) ?? false
        os = try c.decodeIfPresent(String.self, forKey: .os) ?? "unknown"
        privacyActive = try c.decodeIfPresent(Bool.self, forKey: .privacyActive) ?? false
        privacyMethod = try c.decodeIfPresent(String.self, forKey: .privacyMethod) ?? "none"
        virtualDisplayActive = try c.decodeIfPresent(Bool.self, forKey: .virtualDisplayActive) ?? false
        virtualDisplaySupported = try c.decodeIfPresent(Bool.self, forKey: .virtualDisplaySupported) ?? false
        virtualDisplayId = try c.decodeIfPresent(String.self, forKey: .virtualDisplayId) ?? ""
        virtualDisplayName = try c.decodeIfPresent(String.self, forKey: .virtualDisplayName) ?? ""
        virtualDisplayMode = try c.decodeIfPresent(String.self, forKey: .virtualDisplayMode) ?? (virtualDisplayActive ? "isolated" : "none")
        virtualDisplayPlacement = try c.decodeIfPresent(String.self, forKey: .virtualDisplayPlacement) ?? "right"
        virtualDisplayWidth = try c.decodeIfPresent(Int.self, forKey: .virtualDisplayWidth) ?? 0
        virtualDisplayHeight = try c.decodeIfPresent(Int.self, forKey: .virtualDisplayHeight) ?? 0
        virtualDisplayFps = try c.decodeIfPresent(Int.self, forKey: .virtualDisplayFps) ?? 0
        virtualDisplayHiDPI = try c.decodeIfPresent(Bool.self, forKey: .virtualDisplayHiDPI) ?? true
        virtualDisplayBackend = try c.decodeIfPresent(String.self, forKey: .virtualDisplayBackend) ?? "none"
        displays = try c.decodeIfPresent([HostDisplayInfo].self, forKey: .displays) ?? []
        message = try c.decodeIfPresent(String.self, forKey: .message) ?? ""
    }
}

/// Manages real macOS Privacy Screen (hardware backlight dimming via DisplayServices + physical display
/// privacy curtain when isolated virtual display is active) and zero-driver native Virtual Displays
/// (`CGVirtualDisplay`) for both Wireless Secondary Display (Extend mode) and Isolated Privacy mode.
public final class DisplayPrivacyManager: @unchecked Sendable {
    public static let shared = DisplayPrivacyManager()

    private let lock = NSLock()
    private let opsQueue = DispatchQueue(label: "io.nodedeck.displayprivacy.ops")
    private let watchdogQueue = DispatchQueue(label: "io.nodedeck.display-watchdog", qos: .utility)
    private var localWatchdogTimer: DispatchSourceTimer?
    private var operationGeneration: UInt64 = 0
    private var desiredVirtualDisplayEnabled: Bool = false
    private var hostBoundToVirtualDisplay: Bool = false
    private var savedBrightness: [UInt32: Float] = [:]
    private var privacyActive: Bool = false
    private var privacyMethod: String = "none"
    private var virtualDisplayName: String = ""
    private var virtualDisplayMode: String = "none"
    private var virtualDisplayPlacement: VirtualDisplayPlacement = .right
    private var virtualDisplayWidth: Int = 0
    private var virtualDisplayHeight: Int = 0
    private var virtualDisplayFps: Int = 0
    private var virtualDisplayHiDPI: Bool = true
    private var watchdogSawStream: Bool = false
    private var watchdogIdleTicks: Int = 0

    private init() {}

    internal var currentOperationGeneration: UInt64 {
        lock.withLock { operationGeneration }
    }

    public var isPrivacyActive: Bool {
        lock.withLock { privacyActive }
    }

    public var hasActivePrivacyOrVirtualDisplay: Bool {
        lock.withLock { privacyActive || desiredVirtualDisplayEnabled } || nd_vdisplay_current_id() != 0
    }

    /// Startup self-healing: if a prior crash left `output_name = <dead CGDirectDisplayID>` in `host.conf`,
    /// clear it immediately so `nodedeck-host` does not fail capture on next launch.
    public func cleanupOrphanedVirtualOutputOnBoot() {
        guard let configured = SunshineHostManager.shared.currentOutputName(),
              let configuredId = UInt32(configured) else {
            return
        }
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(16, &ids, &count) == .success else { return }
        let activeIds = Set(ids.prefix(Int(count)))
        if !activeIds.contains(configuredId) {
            try? SunshineHostManager.shared.setOutputName(nil, restartIfRunning: true)
        }
    }

    private func ensureLocalWatchdogRunningLocked() {
        guard localWatchdogTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: watchdogQueue)
        timer.schedule(deadline: .now() + .seconds(3), repeating: .seconds(3), leeway: .milliseconds(300))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let shouldReassertLut = self.lock.withLock { self.privacyActive }
            if shouldReassertLut {
                // Re-assert scan-out LUT so Night Shift / True Tone / display reconfiguration
                // can never silently unblank physical monitors while privacy screen is active.
                let vId = nd_vdisplay_current_id()
                _ = nd_display_set_blackout_lut(vId)
            }
            let port = Self.configuredHostPort()
            let busy = SunshineHostManager.shared.hasActiveStreamSession(port: port)
            self.watchdogTick(hasActiveStream: busy)
        }
        timer.resume()
        localWatchdogTimer = timer
    }

    private func stopLocalWatchdogIfIdleLocked() {
        let active = privacyActive || nd_vdisplay_current_id() != 0
        if !active, let timer = localWatchdogTimer {
            timer.cancel()
            localWatchdogTimer = nil
        }
    }

    public static func configuredHostPort() -> UInt16 {
        guard let raw = try? String(contentsOf: SunshineHostManager.hostConfigFileURL, encoding: .utf8) else {
            return 47989
        }
        for line in raw.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("port") else { continue }
            let parts = trimmed.split(separator: "=", maxSplits: 1)
            if parts.count == 2, let p = UInt16(parts[1].trimmingCharacters(in: .whitespacesAndNewlines)), p >= 1024 {
                return p
            }
        }
        return 47989
    }

    public func listDisplays() -> [HostDisplayInfo] {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(16, &ids, &count) == .success else {
            return []
        }

        let mainId = CGMainDisplayID()
        let activeVirtualId = nd_vdisplay_current_id()

        // Query NSScreen names on main thread safely if needed
        var screenNames: [UInt32: String] = [:]
        let collectNames = {
            for screen in NSScreen.screens {
                if let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber {
                    screenNames[num.uint32Value] = screen.localizedName
                }
            }
        }
        if Thread.isMainThread {
            collectNames()
        } else {
            DispatchQueue.main.sync(execute: collectNames)
        }

        var result: [HostDisplayInfo] = []
        for i in 0..<Int(count) {
            let did = ids[i]
            let isBuiltin = CGDisplayIsBuiltin(did) != 0
            let isVirtual = (activeVirtualId != 0 && did == activeVirtualId)
            var b: Float = -1
            let supportsBacklight = (!isVirtual && nd_display_get_brightness(did, &b) == 0)
            let name = screenNames[did] ?? (isVirtual ? "NodeDeck Virtual" : (isBuiltin ? "Built-in Display" : "Display \(did)"))
            result.append(HostDisplayInfo(
                id: String(did),
                name: name,
                width: CGDisplayPixelsWide(did),
                height: CGDisplayPixelsHigh(did),
                isVirtual: isVirtual,
                isPrimary: did == mainId,
                isBuiltin: isBuiltin,
                supportsBacklight: supportsBacklight
            ))
        }
        return result
    }

    public func currentStatus(ok: Bool = true, message: String = "") -> DisplayPrivacyStatus {
        let displays = listDisplays()
        let vId = nd_vdisplay_current_id()
        let (pActive, pMethod, vName, vMode, vPlace, vW, vH, vFps, vHiDPI) = lock.withLock {
            (
                privacyActive,
                privacyMethod,
                virtualDisplayName,
                virtualDisplayMode,
                virtualDisplayPlacement,
                virtualDisplayWidth,
                virtualDisplayHeight,
                virtualDisplayFps,
                virtualDisplayHiDPI
            )
        }
        let supported = nd_vdisplay_is_supported()
        return DisplayPrivacyStatus(
            ok: ok,
            os: "macos",
            privacyActive: pActive,
            privacyMethod: pMethod,
            virtualDisplayActive: vId != 0,
            virtualDisplaySupported: supported,
            virtualDisplayId: vId != 0 ? String(vId) : "",
            virtualDisplayName: vId != 0 ? (vName.isEmpty ? "NodeDeck Virtual" : vName) : "",
            virtualDisplayMode: vId != 0 ? vMode : "none",
            virtualDisplayPlacement: vPlace.rawValue,
            virtualDisplayWidth: vId != 0 ? vW : 0,
            virtualDisplayHeight: vId != 0 ? vH : 0,
            virtualDisplayFps: vId != 0 ? vFps : 0,
            virtualDisplayHiDPI: vHiDPI,
            virtualDisplayBackend: supported ? "cg_virtual_display" : "none",
            displays: displays,
            message: message
        )
    }

    /// Enables or disables real privacy screen on ALL physical displays (built-in & external).
    /// - Layer 1 (Universal): Zeroes the hardware scan-out gamma LUT (`CGSetDisplayTransferByFormula`)
    ///   on all online physical displays (built-in, external HDMI/DP/USB-C, standalone or mirrored).
    ///   ScreenCaptureKit captures BEFORE the hardware LUT, so Sunshine streams stay 100% bright
    ///   while physical monitors turn pitch black. WindowServer auto-restores ColorSync on crash.
    /// - Layer 2 (Apple Built-in / Studio Display): Dims hardware backlight to 0.0 via DisplayServices.
    /// - Layer 3 (Apple Silicon External DDC/CI): Dims VCP 0x10 backlight to 0 via IOAVService while
    ///   keeping the monitor powered on so EDID never disconnects.
    /// - Layer 4 (Isolated Virtual Display): Places a click-through black curtain on physical screens.
    public func setPrivacyScreen(enabled: Bool) -> DisplayPrivacyStatus {
        let outcome = opsQueue.sync {
            setPrivacyScreenOnOpsQueue(enabled: enabled)
        }
        return currentStatus(ok: outcome.ok, message: outcome.message)
    }

    private func setPrivacyScreenOnOpsQueue(enabled: Bool) -> (ok: Bool, message: String) {
        if !enabled {
            nd_privacy_unregister_escape_hotkey()
            let toRestore: [UInt32: Float] = lock.withLock {
                let copy = savedBrightness
                savedBrightness.removeAll()
                privacyActive = false
                privacyMethod = "none"
                stopLocalWatchdogIfIdleLocked()
                return copy
            }
            nd_display_restore_lut()
            for (did, level) in toRestore {
                _ = nd_display_set_brightness(did, level)
            }
            nd_ddc_restore_all_external()
            nd_privacy_curtain_hide()
            return (true, "隐私屏已关闭，显示器已恢复")
        }

        let activeVirtualId = nd_vdisplay_current_id()
        let activeVirtualMode = lock.withLock { virtualDisplayMode }
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        let physicalIds: [UInt32]
        // Use CGGetOnlineDisplayList so mirrored physical monitors (e.g. match_client mode) are included!
        if CGGetOnlineDisplayList(16, &ids, &count) == .success {
            physicalIds = ids.prefix(Int(count)).filter { activeVirtualId == 0 || $0 != activeVirtualId }
        } else {
            physicalIds = []
        }

        // Layer 1: Hardware scan-out LUT blackout on ALL physical displays (built-in + external).
        let lutBlankedCount = Int(nd_display_set_blackout_lut(activeVirtualId))

        // Layer 2: Hardware backlight = 0.0 on built-in / Apple displays (DisplayServices).
        var dimmedCount = 0
        var newlySaved: [UInt32: Float] = [:]
        for did in physicalIds {
            var currentVal: Float = 0.75
            if nd_display_get_brightness(did, &currentVal) == 0 {
                newlySaved[did] = max(0.05, currentVal)
                if nd_display_set_brightness(did, 0.0) == 0 {
                    dimmedCount += 1
                }
            }
        }

        // Layer 3: External monitor DDC/CI backlight = 0 (Apple Silicon IOAVService VCP 0x10).
        let ddcDimmedCount = Int(nd_ddc_dim_all_external())

        // Layer 4: Only show NSWindow black curtain when Isolated (non-mirrored) virtual display is active.
        var usedCurtain = false
        if activeVirtualId != 0 && activeVirtualMode == VirtualDisplayMode.isolated.rawValue {
            nd_privacy_curtain_show(activeVirtualId)
            usedCurtain = nd_privacy_curtain_is_active()
        }

        if lutBlankedCount > 0 || dimmedCount > 0 || ddcDimmedCount > 0 || usedCurtain {
            var methodParts: [String] = []
            if lutBlankedCount > 0 { methodParts.append("gamma_lut") }
            if dimmedCount > 0 { methodParts.append("backlight") }
            if ddcDimmedCount > 0 { methodParts.append("ddc_backlight") }
            if usedCurtain { methodParts.append("virtual_curtain") }
            let method = methodParts.joined(separator: "+")

            lock.withLock {
                for (k, v) in newlySaved where savedBrightness[k] == nil {
                    savedBrightness[k] = v
                }
                privacyActive = true
                privacyMethod = method
                watchdogSawStream = false
                watchdogIdleTicks = 0
                ensureLocalWatchdogRunningLocked()
            }
            nd_privacy_register_escape_hotkey {
                _ = DisplayPrivacyManager.shared.setPrivacyScreen(enabled: false)
            }
            let msg: String
            if usedCurtain {
                msg = "隐私屏已开启（隔离虚拟屏 + 物理显示器已彻底黑屏，按 Ctrl+Option+Shift+P 可本地退出）"
            } else if ddcDimmedCount > 0 || dimmedCount > 0 {
                msg = "隐私屏已开启（物理显示器已纯黑 + 背光归零，远程画面不受影响；按 Ctrl+Option+Shift+P 可本地退出）"
            } else {
                msg = "隐私屏已开启（物理显示器硬件输出已纯黑，远程画面不受影响；按 Ctrl+Option+Shift+P 可本地退出）"
            }
            return (true, msg)
        }

        if physicalIds.isEmpty && activeVirtualId != 0 {
            lock.withLock {
                privacyActive = true
                privacyMethod = "headless_no_physical_display"
                watchdogSawStream = false
                watchdogIdleTicks = 0
                ensureLocalWatchdogRunningLocked()
            }
            return (true, "当前 Mac 无物理显示器连接，画面仅向远程输出")
        }

        return (
            false,
            "未检测到可控制的物理显示器（主机可能处于无头模式）"
        )
    }

    private func isVirtualDisplayEnableStale(generation: UInt64) -> Bool {
        lock.withLock {
            operationGeneration != generation || !desiredVirtualDisplayEnabled
        }
    }

    private func abortStaleVirtualDisplayOnOpsQueue(rebindHost: Bool) {
        if rebindHost {
            try? SunshineHostManager.shared.setOutputName(nil, restartIfRunning: false)
        }
        if nd_vdisplay_current_id() != 0 {
            nd_vdisplay_destroy()
        }
        lock.withLock {
            virtualDisplayName = ""
            virtualDisplayMode = "none"
            virtualDisplayWidth = 0
            virtualDisplayHeight = 0
            virtualDisplayFps = 0
            stopLocalWatchdogIfIdleLocked()
        }
    }

    /// Creates, repositions, or destroys a native macOS `CGVirtualDisplay` and binds `nodedeck-host` to it.
    /// - `mode == .extend`: Wireless Secondary Display — keeps the host's physical monitor active and positions
    ///   the virtual display beside it (`left` / `right` / `top` / `bottom`) in non-mirrored Extended mode.
    /// - `mode == .isolated`: Isolated Privacy Display — suitable for pairing with physical blackout curtain.
    /// - Live repositioning: if a virtual display with the same `(width, height, fps, hiDPI)` is already active,
    ///   repositioning updates `CGConfigureDisplayOrigin` immediately WITHOUT restarting `nodedeck-host`.
    public func setVirtualDisplay(
        enabled: Bool,
        width: Int = 1920,
        height: Int = 1200,
        fps: Int = 60,
        hiDPI: Bool = true,
        mode: VirtualDisplayMode = .isolated,
        placement: VirtualDisplayPlacement = .right,
        rebindHost: Bool = true
    ) -> DisplayPrivacyStatus {
        guard nd_vdisplay_is_supported() else {
            return currentStatus(ok: false, message: "当前 macOS 版本不支持 CGVirtualDisplay")
        }

        // Immediately bump generation and desired state BEFORE waiting on `opsQueue.sync`,
        // so any in-flight `enabled: true` operation mid-create / mid-sleep / mid-port-poll
        // detects staleness and tears down cleanly instead of leaving a zombie virtual display.
        let myGen: UInt64 = lock.withLock {
            operationGeneration &+= 1
            desiredVirtualDisplayEnabled = enabled
            return operationGeneration
        }

        let outcome = opsQueue.sync {
            setVirtualDisplayOnOpsQueue(
                generation: myGen,
                enabled: enabled,
                width: width,
                height: height,
                fps: fps,
                hiDPI: hiDPI,
                mode: mode,
                placement: placement,
                rebindHost: rebindHost
            )
        }
        return currentStatus(ok: outcome.ok, message: outcome.message)
    }

    private func setVirtualDisplayOnOpsQueue(
        generation myGen: UInt64,
        enabled: Bool,
        width: Int,
        height: Int,
        fps: Int,
        hiDPI: Bool,
        mode: VirtualDisplayMode,
        placement: VirtualDisplayPlacement,
        rebindHost: Bool
    ) -> (ok: Bool, message: String) {
        if !enabled {
            let shouldRestorePrivacy = lock.withLock { privacyActive } || nd_privacy_curtain_is_active()
            if shouldRestorePrivacy {
                _ = setPrivacyScreenOnOpsQueue(enabled: false)
            }
            let hadVirtual = nd_vdisplay_current_id() != 0
            let hadOutputName = rebindHost && SunshineHostManager.shared.currentOutputName() != nil
            let wasHostBound = lock.withLock { hostBoundToVirtualDisplay }

            if rebindHost {
                try? SunshineHostManager.shared.setOutputName(nil, restartIfRunning: false)
            }
            nd_vdisplay_destroy()
            lock.withLock {
                virtualDisplayName = ""
                virtualDisplayMode = "none"
                virtualDisplayWidth = 0
                virtualDisplayHeight = 0
                virtualDisplayFps = 0
                stopLocalWatchdogIfIdleLocked()
            }
            let hostPort = Self.configuredHostPort()
            if rebindHost && (hadVirtual || hadOutputName || wasHostBound) {
                if SunshineHostManager.shared.currentState() == .running || SunshineHostManager.isLocalPortOpen(hostPort) {
                    SunshineHostManager.shared.stopHost()
                    usleep(350_000)
                    _ = try? SunshineHostManager.shared.startHost()
                }
                lock.withLock { hostBoundToVirtualDisplay = false }
            }
            return (true, "虚拟副屏已关闭，已切回默认物理显示器")
        }

        guard !isVirtualDisplayEnableStale(generation: myGen) else {
            return (false, "虚拟副屏开启请求已被取消")
        }

        let clampedW = max(800, min(width, 3840))
        let clampedH = max(600, min(height, 2160))
        let clampedFps = max(24, min(fps, 144))

        // Fast path: live in-place repositioning without tearing down or restarting Sunshine!
        let existingId = nd_vdisplay_current_id()
        let sameGeometry: Bool = lock.withLock {
            existingId != 0
                && virtualDisplayWidth == clampedW
                && virtualDisplayHeight == clampedH
                && virtualDisplayFps == clampedFps
                && virtualDisplayHiDPI == hiDPI
        }
        if sameGeometry {
            let posErr: Int32 = (mode == .matchClient)
                ? nd_vdisplay_mirror_primary(existingId)
                : nd_vdisplay_position(existingId, placement.cPlacement)
            if isVirtualDisplayEnableStale(generation: myGen) {
                abortStaleVirtualDisplayOnOpsQueue(rebindHost: rebindHost)
                return (false, "虚拟副屏开启请求已被取消")
            }
            lock.withLock {
                virtualDisplayMode = mode.rawValue
                virtualDisplayPlacement = placement
                ensureLocalWatchdogRunningLocked()
            }
            if (mode == .extend || mode == .matchClient) && nd_privacy_curtain_is_active() {
                nd_privacy_curtain_hide()
            }
            if lock.withLock({ privacyActive }) {
                _ = nd_display_set_blackout_lut(existingId)
            }
            let msg: String
            if posErr == 0 {
                switch mode {
                case .extend:
                    msg = "无线副屏已实时调整至主屏\(placement.zhLabel) (\(clampedW)×\(clampedH)@\(clampedFps)Hz)"
                case .matchClient:
                    msg = "已匹配客户端比例 (\(clampedW)×\(clampedH)@\(clampedFps)Hz)"
                case .isolated:
                    msg = "独立虚拟显示器已更新 (\(clampedW)×\(clampedH)@\(clampedFps)Hz)"
                }
            } else {
                msg = "虚拟副屏保持运行，但更新位置返回错误码 \(posErr)"
            }
            return (posErr == 0, msg)
        }

        if (mode == .extend || mode == .matchClient) && nd_privacy_curtain_is_active() {
            nd_privacy_curtain_hide()
        }

        let name: String
        switch mode {
        case .extend:
            name = "NodeDeck SideDisplay"
        case .matchClient:
            name = "NodeDeck MatchDisplay"
        case .isolated:
            name = "NodeDeck Virtual"
        }
        let did = nd_vdisplay_create(
            name,
            UInt32(clampedW),
            UInt32(clampedH),
            Double(clampedFps),
            hiDPI
        )
        guard did != 0 else {
            return (false, "创建 macOS 虚拟副屏失败")
        }

        if isVirtualDisplayEnableStale(generation: myGen) {
            abortStaleVirtualDisplayOnOpsQueue(rebindHost: rebindHost)
            return (false, "虚拟副屏开启请求已被取消")
        }

        // Wait briefly for WindowServer to publish the new display before arranging & binding,
        // checking staleness at short slices so a racing disable aborts promptly.
        for _ in 0..<7 {
            usleep(50_000)
            if isVirtualDisplayEnableStale(generation: myGen) {
                abortStaleVirtualDisplayOnOpsQueue(rebindHost: rebindHost)
                return (false, "虚拟副屏开启请求已被取消")
            }
        }

        if mode == .matchClient {
            _ = nd_vdisplay_mirror_primary(did)
        } else {
            _ = nd_vdisplay_position(did, placement.cPlacement)
        }
        if lock.withLock({ privacyActive }) {
            _ = nd_display_set_blackout_lut(did)
        }

        if isVirtualDisplayEnableStale(generation: myGen) {
            abortStaleVirtualDisplayOnOpsQueue(rebindHost: rebindHost)
            return (false, "虚拟副屏开启请求已被取消")
        }

        lock.withLock {
            virtualDisplayName = name
            virtualDisplayMode = mode.rawValue
            virtualDisplayPlacement = placement
            virtualDisplayWidth = clampedW
            virtualDisplayHeight = clampedH
            virtualDisplayFps = clampedFps
            virtualDisplayHiDPI = hiDPI
            watchdogSawStream = false
            watchdogIdleTicks = 0
            ensureLocalWatchdogRunningLocked()
        }

        if rebindHost {
            if isVirtualDisplayEnableStale(generation: myGen) {
                abortStaleVirtualDisplayOnOpsQueue(rebindHost: rebindHost)
                return (false, "虚拟副屏开启请求已被取消")
            }
            lock.withLock { hostBoundToVirtualDisplay = true }
            do {
                try SunshineHostManager.shared.setOutputName(String(did), restartIfRunning: true)
            } catch {
                return (false, "虚拟副屏已创建 (ID \(did))，但更新主机配置失败: \(error.localizedDescription)")
            }

            let port = Self.configuredHostPort()
            for _ in 0..<18 {
                if isVirtualDisplayEnableStale(generation: myGen) {
                    abortStaleVirtualDisplayOnOpsQueue(rebindHost: rebindHost)
                    return (false, "虚拟副屏开启请求已被取消")
                }
                if SunshineHostManager.isLocalPortOpen(port) {
                    break
                }
                usleep(250_000)
            }
            if isVirtualDisplayEnableStale(generation: myGen) {
                abortStaleVirtualDisplayOnOpsQueue(rebindHost: rebindHost)
                return (false, "虚拟副屏开启请求已被取消")
            }
        }

        let modeDesc: String
        switch mode {
        case .extend:
            modeDesc = "无线扩展副屏（主屏\(placement.zhLabel)）"
        case .matchClient:
            modeDesc = "客户端比例匹配虚拟屏"
        case .isolated:
            modeDesc = "独立虚拟显示器"
        }
        return (true, "\(modeDesc)已开启 (ID \(did), \(clampedW)×\(clampedH)@\(clampedFps)Hz)")
    }

    /// Host-side safety watchdog: automatically restores physical brightness / curtain and
    /// tears down virtual displays if the remote client crashes or disconnects abnormally.
    public func watchdogTick(hasActiveStream: Bool, rebindHost: Bool = true) {
        let shouldRestore: Bool = lock.withLock {
            let active = privacyActive || nd_vdisplay_current_id() != 0
            guard active else {
                watchdogSawStream = false
                watchdogIdleTicks = 0
                stopLocalWatchdogIfIdleLocked()
                return false
            }
            if hasActiveStream {
                watchdogSawStream = true
                watchdogIdleTicks = 0
                return false
            }
            watchdogIdleTicks += 1
            let threshold = watchdogSawStream ? 2 : 5
            if watchdogIdleTicks >= threshold {
                watchdogSawStream = false
                watchdogIdleTicks = 0
                return true
            }
            return false
        }
        if shouldRestore {
            _ = setPrivacyScreen(enabled: false)
            if nd_vdisplay_current_id() != 0 {
                _ = setVirtualDisplay(enabled: false, rebindHost: rebindHost)
            }
        }
    }

    /// Always restores physical brightness and removes virtual displays / curtains on app quit.
    public func restoreAllOnTerminate() {
        lock.withLock {
            operationGeneration &+= 1
            desiredVirtualDisplayEnabled = false
        }
        opsQueue.sync {
            _ = setPrivacyScreenOnOpsQueue(enabled: false)
            let hadVirtual = nd_vdisplay_current_id() != 0
            let hadOutputName = SunshineHostManager.shared.currentOutputName() != nil
            let wasHostBound = lock.withLock { hostBoundToVirtualDisplay }
            if hadVirtual || hadOutputName || wasHostBound {
                try? SunshineHostManager.shared.setOutputName(nil, restartIfRunning: false)
                nd_vdisplay_destroy()
                lock.withLock {
                    virtualDisplayName = ""
                    virtualDisplayMode = "none"
                    virtualDisplayWidth = 0
                    virtualDisplayHeight = 0
                    virtualDisplayFps = 0
                    hostBoundToVirtualDisplay = false
                    stopLocalWatchdogIfIdleLocked()
                }
                let hostPort = Self.configuredHostPort()
                if SunshineHostManager.shared.currentState() == .running || SunshineHostManager.isLocalPortOpen(hostPort) {
                    SunshineHostManager.shared.stopHost()
                    usleep(350_000)
                    _ = try? SunshineHostManager.shared.startHost()
                }
            }
        }
    }
}
