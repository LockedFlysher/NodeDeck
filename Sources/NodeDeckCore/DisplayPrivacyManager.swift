import AppKit
import CNodeDeckDisplay
import CoreGraphics
import Foundation

public enum VirtualDisplayMode: String, Codable, CaseIterable, Equatable, Sendable {
    case extend
    case isolated

    public static func parse(_ raw: String?) -> VirtualDisplayMode {
        switch (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "extend", "secondary", "wireless_secondary":
            return .extend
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
    private let watchdogQueue = DispatchQueue(label: "io.nodedeck.display-watchdog", qos: .utility)
    private var localWatchdogTimer: DispatchSourceTimer?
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
        timer.schedule(deadline: .now() + .seconds(8), repeating: .seconds(8), leeway: .seconds(1))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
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

    private static func configuredHostPort() -> UInt16 {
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

    /// Enables or disables real privacy screen on physical displays.
    /// - Built-in / Apple displays: dims physical hardware backlight to 0.0 (ScreenCaptureKit still captures full brightness).
    /// - External non-Apple monitors when Isolated Virtual Display is active: places a click-through pure black curtain
    ///   over every physical screen while Sunshine captures only the isolated virtual display.
    public func setPrivacyScreen(enabled: Bool) -> DisplayPrivacyStatus {
        if !enabled {
            let toRestore: [UInt32: Float] = lock.withLock {
                let copy = savedBrightness
                savedBrightness.removeAll()
                privacyActive = false
                privacyMethod = "none"
                stopLocalWatchdogIfIdleLocked()
                return copy
            }
            for (did, level) in toRestore {
                _ = nd_display_set_brightness(did, level)
            }
            nd_privacy_curtain_hide()
            return currentStatus(ok: true, message: "隐私屏已关闭，显示器已恢复")
        }

        let activeVirtualId = nd_vdisplay_current_id()
        let displays = listDisplays()
        var dimmedCount = 0
        var undimmedExternalCount = 0
        var newlySaved: [UInt32: Float] = [:]

        for d in displays {
            guard !d.isVirtual, let did = UInt32(d.id) else { continue }
            var currentVal: Float = 0.75
            if nd_display_get_brightness(did, &currentVal) == 0 {
                newlySaved[did] = max(0.05, currentVal)
                if nd_display_set_brightness(did, 0.0) == 0 {
                    dimmedCount += 1
                } else {
                    undimmedExternalCount += 1
                }
            } else {
                undimmedExternalCount += 1
            }
        }

        // If an isolated virtual display is active, we can safely place a black curtain over ALL
        // physical monitors (including external non-Apple monitors!) because Sunshine captures ONLY
        // the virtual display and never captures the physical screens.
        var usedCurtain = false
        if activeVirtualId != 0 {
            nd_privacy_curtain_show(activeVirtualId)
            usedCurtain = nd_privacy_curtain_is_active()
        }

        if dimmedCount > 0 || usedCurtain {
            let method: String
            if dimmedCount > 0 && usedCurtain {
                method = "backlight+virtual_curtain"
            } else if usedCurtain {
                method = "virtual_curtain"
            } else {
                method = "backlight"
            }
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
            let msg: String
            if usedCurtain {
                msg = "隐私屏已开启（隔离虚拟屏 + 物理显示器已黑屏）"
            } else if undimmedExternalCount > 0 {
                msg = "已关闭内屏背光，但有 \(undimmedExternalCount) 台外接显示器不支持硬件调暗（建议改用「独立虚拟显示器」彻底黑屏）"
            } else {
                msg = "隐私屏已开启（已关闭本机物理背光，串流画面不受影响）"
            }
            return currentStatus(ok: true, message: msg)
        }

        // Honest error on external-only Macs when virtual display is NOT active:
        // macOS 15+ ScreenCaptureKit ignores NSWindow.sharingType=.none on the captured display itself.
        return currentStatus(
            ok: false,
            message: "当前 Mac 仅连接了不支持硬件背光控制的外接显示器；请先开启「独立虚拟显示器」模式，即可彻底隔离并黑屏物理显示器。"
        )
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

        if !enabled {
            let hadCurtain = nd_privacy_curtain_is_active()
            if hadCurtain {
                nd_privacy_curtain_hide()
                lock.withLock {
                    if privacyMethod == "virtual_curtain" {
                        privacyActive = false
                        privacyMethod = "none"
                    }
                }
            }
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
            if rebindHost && SunshineHostManager.shared.currentState() == .running {
                SunshineHostManager.shared.stopHost()
                usleep(350_000)
                _ = try? SunshineHostManager.shared.startHost()
            }
            return currentStatus(ok: true, message: "虚拟副屏已关闭，已切回默认物理显示器")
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
            let posErr = nd_vdisplay_position(existingId, placement.cPlacement)
            lock.withLock {
                virtualDisplayMode = mode.rawValue
                virtualDisplayPlacement = placement
                ensureLocalWatchdogRunningLocked()
            }
            if mode == .extend && nd_privacy_curtain_is_active() {
                nd_privacy_curtain_hide()
            }
            let msg = posErr == 0
                ? "无线副屏已实时调整至主屏\(placement.zhLabel) (\(clampedW)×\(clampedH)@\(clampedFps)Hz)"
                : "虚拟副屏保持运行，但更新位置返回错误码 \(posErr)"
            return currentStatus(ok: posErr == 0, message: msg)
        }

        if mode == .extend && nd_privacy_curtain_is_active() {
            nd_privacy_curtain_hide()
        }

        let name = mode == .extend ? "NodeDeck SideDisplay" : "NodeDeck Virtual"
        let did = nd_vdisplay_create(
            name,
            UInt32(clampedW),
            UInt32(clampedH),
            Double(clampedFps),
            hiDPI
        )
        guard did != 0 else {
            return currentStatus(ok: false, message: "创建 macOS 虚拟副屏失败")
        }

        // Wait briefly for WindowServer to publish the new display before arranging & binding
        usleep(350_000)
        _ = nd_vdisplay_position(did, placement.cPlacement)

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
            do {
                try SunshineHostManager.shared.setOutputName(String(did), restartIfRunning: true)
            } catch {
                return currentStatus(ok: false, message: "虚拟副屏已创建 (ID \(did))，但更新主机配置失败: \(error.localizedDescription)")
            }

            let port = Self.configuredHostPort()
            for _ in 0..<18 {
                if SunshineHostManager.isLocalPortOpen(port) {
                    break
                }
                usleep(250_000)
            }
        }

        let modeDesc = mode == .extend ? "无线扩展副屏（主屏\(placement.zhLabel)）" : "独立虚拟显示器"
        return currentStatus(ok: true, message: "\(modeDesc)已开启 (ID \(did), \(clampedW)×\(clampedH)@\(clampedFps)Hz)")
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
            let threshold = watchdogSawStream ? 2 : 6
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
        _ = setPrivacyScreen(enabled: false)
        if nd_vdisplay_current_id() != 0 {
            try? SunshineHostManager.shared.setOutputName(nil, restartIfRunning: false)
            nd_vdisplay_destroy()
            lock.withLock {
                virtualDisplayName = ""
                virtualDisplayMode = "none"
                virtualDisplayWidth = 0
                virtualDisplayHeight = 0
                virtualDisplayFps = 0
                stopLocalWatchdogIfIdleLocked()
            }
        }
    }
}
