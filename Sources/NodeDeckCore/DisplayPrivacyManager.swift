import AppKit
import CNodeDeckDisplay
import CoreGraphics
import Foundation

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
        self.displays = displays
        self.message = message
    }
}

/// Manages real macOS Privacy Screen (hardware backlight dimming via DisplayServices + physical display
/// privacy curtain when isolated virtual display is active) and zero-driver native Isolated Virtual
/// Displays (`CGVirtualDisplay`) integrated directly with `nodedeck-host`.
public final class DisplayPrivacyManager: @unchecked Sendable {
    public static let shared = DisplayPrivacyManager()

    private let lock = NSLock()
    private var savedBrightness: [UInt32: Float] = [:]
    private var privacyActive: Bool = false
    private var privacyMethod: String = "none"
    private var virtualDisplayName: String = ""
    private var watchdogSawStream: Bool = false
    private var watchdogIdleTicks: Int = 0

    private init() {}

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
        let (pActive, pMethod, vName) = lock.withLock {
            (privacyActive, privacyMethod, virtualDisplayName)
        }
        return DisplayPrivacyStatus(
            ok: ok,
            os: "macos",
            privacyActive: pActive,
            privacyMethod: pMethod,
            virtualDisplayActive: vId != 0,
            virtualDisplaySupported: nd_vdisplay_is_supported(),
            virtualDisplayId: vId != 0 ? String(vId) : "",
            virtualDisplayName: vId != 0 ? (vName.isEmpty ? "NodeDeck Virtual" : vName) : "",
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

    /// Creates or destroys an isolated macOS `CGVirtualDisplay` and rebinds `nodedeck-host` to it.
    public func setVirtualDisplay(
        enabled: Bool,
        width: Int = 1920,
        height: Int = 1200,
        fps: Int = 60,
        hiDPI: Bool = true
    ) -> DisplayPrivacyStatus {
        guard nd_vdisplay_is_supported() else {
            return currentStatus(ok: false, message: "当前 macOS 版本不支持 CGVirtualDisplay")
        }

        if !enabled {
            // If privacy curtain was relying on virtual display isolation, lift it safely first.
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
            try? SunshineHostManager.shared.setOutputName(nil, restartIfRunning: false)
            nd_vdisplay_destroy()
            lock.withLock { virtualDisplayName = "" }
            if SunshineHostManager.shared.currentState() == .running {
                SunshineHostManager.shared.stopHost()
                usleep(350_000)
                _ = try? SunshineHostManager.shared.startHost()
            }
            return currentStatus(ok: true, message: "独立虚拟显示器已关闭，已切回默认物理显示器")
        }

        let name = "NodeDeck Virtual"
        let did = nd_vdisplay_create(
            name,
            UInt32(max(800, min(width, 3840))),
            UInt32(max(600, min(height, 2160))),
            Double(max(24, min(fps, 144))),
            hiDPI
        )
        guard did != 0 else {
            return currentStatus(ok: false, message: "创建 macOS 独立虚拟显示器失败")
        }

        lock.withLock {
            virtualDisplayName = name
            watchdogSawStream = false
            watchdogIdleTicks = 0
        }
        // Wait briefly for WindowServer to publish the new display before Sunshine binds to it
        usleep(350_000)
        do {
            try SunshineHostManager.shared.setOutputName(String(did), restartIfRunning: true)
        } catch {
            return currentStatus(ok: false, message: "虚拟显示器已创建 (ID \(did))，但更新主机配置失败: \(error.localizedDescription)")
        }

        // Wait up to 4.5s for nodedeck-host to finish restarting and listen on port 47989
        for _ in 0..<18 {
            if SunshineHostManager.isLocalPortOpen(47989) {
                break
            }
            usleep(250_000)
        }

        return currentStatus(ok: true, message: "独立虚拟显示器已开启 (ID \(did), \(width)×\(height)@\(fps)Hz)，远程桌面已自动隔离至该屏")
    }

    /// Host-side safety watchdog: automatically restores physical brightness / curtain and
    /// tears down isolated virtual display if the remote client crashes or disconnects abnormally.
    public func watchdogTick(hasActiveStream: Bool) {
        let shouldRestore: Bool = lock.withLock {
            let active = privacyActive || nd_vdisplay_current_id() != 0
            guard active else {
                watchdogSawStream = false
                watchdogIdleTicks = 0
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
            restoreAllOnTerminate()
        }
    }

    /// Always restores physical brightness and removes virtual displays / curtains on app quit.
    public func restoreAllOnTerminate() {
        _ = setPrivacyScreen(enabled: false)
        if nd_vdisplay_current_id() != 0 {
            try? SunshineHostManager.shared.setOutputName(nil, restartIfRunning: false)
            nd_vdisplay_destroy()
        }
    }
}
