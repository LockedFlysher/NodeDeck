import AppKit
import AVFoundation
import CMoonlightCommon
import SwiftUI

// MARK: - Interactive Backing-Layer NSView (AVSampleBufferDisplayLayer + Full Input)

final class StreamCanvasNSView: NSView {
    let displayLayer: AVSampleBufferDisplayLayer
    private var trackingAreaRef: NSTrackingArea?
    var videoAspectRatio: CGFloat = 16.0 / 9.0
    var fillScreen: Bool = false
    var swapCmdToCtrl: Bool = true {
        didSet {
            guard oldValue != swapCmdToCtrl else { return }
            releaseAllPressedKeys()
        }
    }
    var onRelativeMouseChange: ((Bool) -> Void)?
    var onToggleSwapCmdToCtrl: (() -> Void)?
    var onToggleFullscreen: (() -> Void)?
    var onRequestDisconnect: (() -> Void)?
    private var isCursorHidden = false
    var relativeMouseEnabled: Bool = false {
        didSet {
            guard oldValue != relativeMouseEnabled else { return }
            applyRelativeMouseState(relativeMouseEnabled)
        }
    }
    private var pressedKeys: Set<UInt16> = []
    private var keysPressedWithCommand: Set<UInt16> = []
    private var activeModifierVKs: Set<UInt16> = []
    private var lifecycleObservers: [NSObjectProtocol] = []

    init(displayLayer: AVSampleBufferDisplayLayer) {
        self.displayLayer = displayLayer
        super.init(frame: .zero)
        self.wantsLayer = true
        self.layerContentsRedrawPolicy = .duringViewResize
    }

    deinit {
        applyRelativeMouseState(false)
        for obs in lifecycleObservers {
            NotificationCenter.default.removeObserver(obs)
        }
    }

    private func applyRelativeMouseState(_ enabled: Bool) {
        if enabled {
            CGAssociateMouseAndMouseCursorPosition(boolean_t(0))
            if !isCursorHidden {
                NSCursor.hide()
                isCursorHidden = true
            }
        } else {
            CGAssociateMouseAndMouseCursorPosition(boolean_t(1))
            if isCursorHidden {
                NSCursor.unhide()
                isCursorHidden = false
            }
        }
    }

    override func makeBackingLayer() -> CALayer {
        displayLayer
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        for obs in lifecycleObservers {
            NotificationCenter.default.removeObserver(obs)
        }
        lifecycleObservers.removeAll()
        if let win = window {
            win.acceptsMouseMovedEvents = true
            let resignKeyObs = NotificationCenter.default.addObserver(
                forName: NSWindow.didResignKeyNotification,
                object: win,
                queue: .main
            ) { [weak self] _ in
                self?.releaseAllPressedKeys()
                if self?.relativeMouseEnabled == true {
                    self?.relativeMouseEnabled = false
                    self?.onRelativeMouseChange?(false)
                }
            }
            let resignAppObs = NotificationCenter.default.addObserver(
                forName: NSApplication.didResignActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                self?.releaseAllPressedKeys()
                if self?.relativeMouseEnabled == true {
                    self?.relativeMouseEnabled = false
                    self?.onRelativeMouseChange?(false)
                }
            }
            let becomeKeyObs = NotificationCenter.default.addObserver(
                forName: NSWindow.didBecomeKeyNotification,
                object: win,
                queue: .main
            ) { [weak self] _ in
                guard let self else { return }
                self.releaseAllPressedKeys()
                self.syncModifiers(from: NSEvent.modifierFlags)
                self.window?.makeFirstResponder(self)
            }
            lifecycleObservers = [resignKeyObs, resignAppObs, becomeKeyObs]
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.window?.makeFirstResponder(self)
            }
        } else {
            applyRelativeMouseState(false)
        }
    }

    override func resignFirstResponder() -> Bool {
        releaseAllPressedKeys()
        if relativeMouseEnabled {
            relativeMouseEnabled = false
            onRelativeMouseChange?(false)
        }
        return super.resignFirstResponder()
    }

    func releaseAllPressedKeys() {
        for vk in pressedKeys {
            sendVK(vk, down: false, extended: Self.isExtendedVK(vk), modifiers: 0)
        }
        pressedKeys.removeAll()
        keysPressedWithCommand.removeAll()
        for vk in activeModifierVKs {
            sendVK(vk, down: false, extended: Self.isExtendedVK(vk), modifiers: 0)
        }
        activeModifierVKs.removeAll()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingAreaRef {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.activeInKeyWindow, .mouseMoved, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingAreaRef = area
    }

    private func videoContentRect() -> CGRect {
        let bw = bounds.width
        let bh = bounds.height
        guard bw > 0, bh > 0, videoAspectRatio > 0 else { return bounds }
        if fillScreen {
            return bounds
        }
        let viewAspect = bw / bh
        if viewAspect > videoAspectRatio {
            let w = bh * videoAspectRatio
            return CGRect(x: (bw - w) / 2.0, y: 0, width: w, height: bh)
        } else {
            let h = bw / videoAspectRatio
            return CGRect(x: 0, y: (bh - h) / 2.0, width: bw, height: h)
        }
    }

    private func sendMouseMotion(from event: NSEvent) {
        guard LimelightLifecycle.shared.isInputAllowed else { return }
        syncModifiers(from: event.modifierFlags)
        if relativeMouseEnabled {
            let dx = Int16(clamping: Int(event.deltaX.rounded()))
            let dy = Int16(clamping: Int(event.deltaY.rounded()))
            if dx != 0 || dy != 0 {
                LimelightLifecycle.shared.sendInput {
                    LiSendMouseMoveEvent(dx, dy)
                }
            }
            return
        }
        let pt = convert(event.locationInWindow, from: nil)
        let rect = videoContentRect()
        let w = max(1, Int(rect.width))
        let h = max(1, Int(rect.height))
        let relX = pt.x - rect.minX
        let relY = rect.maxY - pt.y
        let x = max(0, min(w - 1, Int(relX)))
        let y = max(0, min(h - 1, Int(relY)))
        LimelightLifecycle.shared.sendInput {
            _ = LiSendMousePositionEvent(
                Int16(clamping: x),
                Int16(clamping: y),
                Int16(clamping: w),
                Int16(clamping: h)
            )
        }
    }

    private func sendAbsolutePositionIfNeeded(from event: NSEvent) {
        if !relativeMouseEnabled {
            sendMouseMotion(from: event)
        } else {
            syncModifiers(from: event.modifierFlags)
        }
    }

    override func mouseMoved(with event: NSEvent) { sendMouseMotion(from: event) }
    override func mouseDragged(with event: NSEvent) { sendMouseMotion(from: event) }
    override func rightMouseDragged(with event: NSEvent) { sendMouseMotion(from: event) }
    override func otherMouseDragged(with event: NSEvent) { sendMouseMotion(from: event) }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        sendAbsolutePositionIfNeeded(from: event)
        LimelightLifecycle.shared.sendInput {
            LiSendMouseButtonEvent(Int8(BUTTON_ACTION_PRESS), Int32(BUTTON_LEFT))
        }
    }

    override func mouseUp(with event: NSEvent) {
        sendAbsolutePositionIfNeeded(from: event)
        LimelightLifecycle.shared.sendInput {
            LiSendMouseButtonEvent(Int8(BUTTON_ACTION_RELEASE), Int32(BUTTON_LEFT))
        }
    }

    override func rightMouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        sendAbsolutePositionIfNeeded(from: event)
        LimelightLifecycle.shared.sendInput {
            LiSendMouseButtonEvent(Int8(BUTTON_ACTION_PRESS), Int32(BUTTON_RIGHT))
        }
    }

    override func rightMouseUp(with event: NSEvent) {
        sendAbsolutePositionIfNeeded(from: event)
        LimelightLifecycle.shared.sendInput {
            LiSendMouseButtonEvent(Int8(BUTTON_ACTION_RELEASE), Int32(BUTTON_RIGHT))
        }
    }

    private func moonlightButton(for buttonNumber: Int) -> Int32 {
        switch buttonNumber {
        case 2: return Int32(BUTTON_MIDDLE)
        case 3: return Int32(BUTTON_X1)
        case 4: return Int32(BUTTON_X2)
        default: return Int32(BUTTON_MIDDLE)
        }
    }

    override func otherMouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        sendAbsolutePositionIfNeeded(from: event)
        let btn = moonlightButton(for: event.buttonNumber)
        LimelightLifecycle.shared.sendInput {
            LiSendMouseButtonEvent(Int8(BUTTON_ACTION_PRESS), btn)
        }
    }

    override func otherMouseUp(with event: NSEvent) {
        sendAbsolutePositionIfNeeded(from: event)
        let btn = moonlightButton(for: event.buttonNumber)
        LimelightLifecycle.shared.sendInput {
            LiSendMouseButtonEvent(Int8(BUTTON_ACTION_RELEASE), btn)
        }
    }

    override func scrollWheel(with event: NSEvent) {
        guard LimelightLifecycle.shared.isInputAllowed else { return }
        syncModifiers(from: event.modifierFlags)
        let dy = Int16(clamping: Int(event.scrollingDeltaY * (event.hasPreciseScrollingDeltas ? 2.0 : 120.0)))
        if dy != 0 {
            LimelightLifecycle.shared.sendInput {
                LiSendHighResScrollEvent(dy)
            }
        }
        let dx = Int16(clamping: Int(-event.scrollingDeltaX * (event.hasPreciseScrollingDeltas ? 2.0 : 120.0)))
        if dx != 0 {
            LimelightLifecycle.shared.sendInput {
                LiSendHighResHScrollEvent(dx)
            }
        }
    }

    private func sendVK(_ vk: UInt16, down: Bool, extended: Bool, modifiers: Int8) {
        var mods = modifiers
        if extended {
            mods |= Int8(MODIFIER_EXTENDED)
        }
        let encodedKey = Int16(bitPattern: 0x8000 | (vk & 0xFF))
        LimelightLifecycle.shared.sendInput {
            LiSendKeyboardEvent2(encodedKey, Int8(down ? KEY_ACTION_DOWN : KEY_ACTION_UP), mods, 0)
        }
    }

    private func currentModifierBits() -> Int8 {
        var bits: Int32 = 0
        if activeModifierVKs.contains(0xA0) || activeModifierVKs.contains(0xA1) { bits |= Int32(MODIFIER_SHIFT) }
        if activeModifierVKs.contains(0xA2) || activeModifierVKs.contains(0xA3) { bits |= Int32(MODIFIER_CTRL) }
        if activeModifierVKs.contains(0xA4) || activeModifierVKs.contains(0xA5) { bits |= Int32(MODIFIER_ALT) }
        if activeModifierVKs.contains(0x5B) || activeModifierVKs.contains(0x5C) { bits |= Int32(MODIFIER_META) }
        return Int8(bits)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard window?.isKeyWindow == true, window?.firstResponder === self else {
            return super.performKeyEquivalent(with: event)
        }
        if event.modifierFlags.contains(.command) && !swapCmdToCtrl {
            if event.keyCode == 4 || event.keyCode == 46 { // H (Hide) or M (Minimize)
                releaseAllPressedKeys()
                return super.performKeyEquivalent(with: event)
            }
        }
        handleKeyDown(event)
        return true
    }

    override func keyDown(with event: NSEvent) {
        handleKeyDown(event)
    }

    private func handleKeyDown(_ event: NSEvent) {
        if event.isARepeat { return }

        // Local stream control hotkeys: Ctrl + Option + Shift + (M / Z / K / F / Q)
        let comboFlags: NSEvent.ModifierFlags = [.control, .option, .shift]
        if event.modifierFlags.intersection([.control, .option, .shift]) == comboFlags {
            switch event.keyCode {
            case 46: // M: Toggle Relative Mouse
                let next = !relativeMouseEnabled
                releaseAllPressedKeys()
                relativeMouseEnabled = next
                onRelativeMouseChange?(next)
                return
            case 6: // Z: Release Mouse & All Held Keys
                releaseAllPressedKeys()
                LimelightLifecycle.shared.releaseAllRemoteModifiers()
                if relativeMouseEnabled {
                    relativeMouseEnabled = false
                    onRelativeMouseChange?(false)
                }
                return
            case 40: // K: Toggle Cmd -> Ctrl mapping
                releaseAllPressedKeys()
                onToggleSwapCmdToCtrl?()
                return
            case 3: // F: Toggle Fullscreen
                releaseAllPressedKeys()
                onToggleFullscreen?()
                return
            case 12: // Q: Disconnect
                releaseAllPressedKeys()
                onRequestDisconnect?()
                return
            default:
                break
            }
        }

        syncModifiers(from: event.modifierFlags)
        guard let mapped = Self.macKeyCodeToVK(event.keyCode) else { return }
        if pressedKeys.insert(mapped.vk).inserted {
            if event.modifierFlags.contains(.command) {
                keysPressedWithCommand.insert(mapped.vk)
            }
            sendVK(mapped.vk, down: true, extended: mapped.extended, modifiers: currentModifierBits())
        }
    }

    override func keyUp(with event: NSEvent) {
        syncModifiers(from: event.modifierFlags)
        guard let mapped = Self.macKeyCodeToVK(event.keyCode) else { return }
        pressedKeys.remove(mapped.vk)
        keysPressedWithCommand.remove(mapped.vk)
        sendVK(mapped.vk, down: false, extended: mapped.extended, modifiers: currentModifierBits())
    }

    override func flagsChanged(with event: NSEvent) {
        if event.keyCode == 57 { // Caps Lock toggle
            let mods = currentModifierBits()
            sendVK(0x14, down: true, extended: false, modifiers: mods)
            sendVK(0x14, down: false, extended: false, modifiers: mods)
            return
        }
        syncModifiers(from: event.modifierFlags)
    }

    private func syncModifiers(from flags: NSEvent.ModifierFlags) {
        let raw = flags.rawValue
        let shiftDown = flags.contains(.shift)
        let ctrlDown = flags.contains(.control)
        let altDown = flags.contains(.option)
        let cmdDown = flags.contains(.command)

        if !cmdDown && !keysPressedWithCommand.isEmpty {
            let mods = currentModifierBits()
            for vk in keysPressedWithCommand {
                pressedKeys.remove(vk)
                sendVK(vk, down: false, extended: Self.isExtendedVK(vk), modifiers: mods)
            }
            keysPressedWithCommand.removeAll()
        }

        let lShift = shiftDown && ((raw & UInt(NX_DEVICELSHIFTKEYMASK)) != 0 || (raw & UInt(NX_DEVICERSHIFTKEYMASK)) == 0)
        let rShift = shiftDown && (raw & UInt(NX_DEVICERSHIFTKEYMASK)) != 0
        let lCtrl  = ctrlDown  && ((raw & UInt(NX_DEVICELCTLKEYMASK)) != 0   || (raw & UInt(NX_DEVICERCTLKEYMASK)) == 0)
        let rCtrl  = ctrlDown  && (raw & UInt(NX_DEVICERCTLKEYMASK)) != 0
        let lAlt   = altDown   && ((raw & UInt(NX_DEVICELALTKEYMASK)) != 0   || (raw & UInt(NX_DEVICERALTKEYMASK)) == 0)
        let rAlt   = altDown   && (raw & UInt(NX_DEVICERALTKEYMASK)) != 0
        let lCmd   = cmdDown   && ((raw & UInt(NX_DEVICELCMDKEYMASK)) != 0   || (raw & UInt(NX_DEVICERCMDKEYMASK)) == 0)
        let rCmd   = cmdDown   && (raw & UInt(NX_DEVICERCMDKEYMASK)) != 0

        let effectiveLCtrl = swapCmdToCtrl ? (lCtrl || lCmd) : lCtrl
        let effectiveRCtrl = swapCmdToCtrl ? (rCtrl || rCmd) : rCtrl
        let effectiveLCmd  = swapCmdToCtrl ? false : lCmd
        let effectiveRCmd  = swapCmdToCtrl ? false : rCmd

        let desired: [(vk: UInt16, down: Bool, extended: Bool)] = [
            (0xA0, lShift, false),
            (0xA1, rShift, true),
            (0xA2, effectiveLCtrl, false),
            (0xA3, effectiveRCtrl, true),
            (0xA4, lAlt, false),
            (0xA5, rAlt, true),
            (0x5B, effectiveLCmd, true),
            (0x5C, effectiveRCmd, true)
        ]

        for item in desired {
            let wasDown = activeModifierVKs.contains(item.vk)
            if item.down && !wasDown {
                activeModifierVKs.insert(item.vk)
                sendVK(item.vk, down: true, extended: item.extended, modifiers: currentModifierBits())
            } else if !item.down && wasDown {
                activeModifierVKs.remove(item.vk)
                sendVK(item.vk, down: false, extended: item.extended, modifiers: currentModifierBits())
            }
        }
    }

    static func isExtendedVK(_ vk: UInt16) -> Bool {
        switch vk {
        case 0x21, 0x22, 0x23, 0x24, 0x25, 0x26, 0x27, 0x28, 0x2C, 0x2D, 0x2E,
             0x5B, 0x5C, 0x5D, 0xA1, 0xA3, 0xA5, 0x6F:
            return true
        default:
            return false
        }
    }

    static func macKeyCodeToVK(_ code: UInt16) -> (vk: UInt16, extended: Bool)? {
        switch code {
        // Letters A-Z (US ANSI hardware keycodes)
        case 0: return (0x41, false)
        case 11: return (0x42, false)
        case 8: return (0x43, false)
        case 2: return (0x44, false)
        case 14: return (0x45, false)
        case 3: return (0x46, false)
        case 5: return (0x47, false)
        case 4: return (0x48, false)
        case 34: return (0x49, false)
        case 38: return (0x4A, false)
        case 40: return (0x4B, false)
        case 37: return (0x4C, false)
        case 46: return (0x4D, false)
        case 45: return (0x4E, false)
        case 31: return (0x4F, false)
        case 35: return (0x50, false)
        case 12: return (0x51, false)
        case 15: return (0x52, false)
        case 1: return (0x53, false)
        case 17: return (0x54, false)
        case 32: return (0x55, false)
        case 9: return (0x56, false)
        case 13: return (0x57, false)
        case 7: return (0x58, false)
        case 16: return (0x59, false)
        case 6: return (0x5A, false)
        // Top-row digits 0-9
        case 29: return (0x30, false)
        case 18: return (0x31, false)
        case 19: return (0x32, false)
        case 20: return (0x33, false)
        case 21: return (0x34, false)
        case 23: return (0x35, false)
        case 22: return (0x36, false)
        case 26: return (0x37, false)
        case 28: return (0x38, false)
        case 25: return (0x39, false)
        // Core control keys
        case 36: return (0x0D, false)  // Return
        case 76: return (0x0D, true)   // Numpad Enter
        case 48: return (0x09, false)  // Tab
        case 49: return (0x20, false)  // Space
        case 51: return (0x08, false)  // Backspace
        case 53: return (0x1B, false)  // Escape
        case 117: return (0x2E, true)  // Forward Delete
        case 114: return (0x2D, true)  // Help / Insert
        // Navigation
        case 123: return (0x25, true)  // Left
        case 124: return (0x27, true)  // Right
        case 125: return (0x28, true)  // Down
        case 126: return (0x26, true)  // Up
        case 115: return (0x24, true)  // Home
        case 119: return (0x23, true)  // End
        case 116: return (0x21, true)  // PageUp
        case 121: return (0x22, true)  // PageDown
        // OEM Punctuation
        case 27: return (0xBD, false)  // - _
        case 24: return (0xBB, false)  // = +
        case 33: return (0xDB, false)  // [ {
        case 30: return (0xDD, false)  // ] }
        case 42: return (0xDC, false)  // \ |
        case 41: return (0xBA, false)  // ; :
        case 39: return (0xDE, false)  // ' "
        case 43: return (0xBC, false)  // , <
        case 47: return (0xBE, false)  // . >
        case 44: return (0xBF, false)  // / ?
        case 50: return (0xC0, false)  // ` ~
        // Function keys F1-F12
        case 122: return (0x70, false)
        case 120: return (0x71, false)
        case 99: return (0x72, false)
        case 118: return (0x73, false)
        case 96: return (0x74, false)
        case 97: return (0x75, false)
        case 98: return (0x76, false)
        case 100: return (0x77, false)
        case 101: return (0x78, false)
        case 109: return (0x79, false)
        case 103: return (0x7A, false)
        case 111: return (0x7B, false)
        // Numpad
        case 82: return (0x60, false)
        case 83: return (0x61, false)
        case 84: return (0x62, false)
        case 85: return (0x63, false)
        case 86: return (0x64, false)
        case 87: return (0x65, false)
        case 88: return (0x66, false)
        case 89: return (0x67, false)
        case 91: return (0x68, false)
        case 92: return (0x69, false)
        case 67: return (0x6A, false)  // Numpad *
        case 69: return (0x6B, false)  // Numpad +
        case 78: return (0x6D, false)  // Numpad -
        case 65: return (0x6E, false)  // Numpad .
        case 75: return (0x6F, true)   // Numpad /
        default: return nil
        }
    }
}

struct StreamCanvasView: NSViewRepresentable {
    let displayLayer: AVSampleBufferDisplayLayer
    let videoAspectRatio: CGFloat
    let fillScreen: Bool
    let swapCmdToCtrl: Bool
    let relativeMouseEnabled: Bool
    let onRelativeMouseChange: (Bool) -> Void
    let onToggleSwapCmdToCtrl: () -> Void
    let onToggleFullscreen: () -> Void
    let onRequestDisconnect: () -> Void

    func makeNSView(context: Context) -> StreamCanvasNSView {
        let view = StreamCanvasNSView(displayLayer: displayLayer)
        view.videoAspectRatio = videoAspectRatio
        view.fillScreen = fillScreen
        view.swapCmdToCtrl = swapCmdToCtrl
        view.relativeMouseEnabled = relativeMouseEnabled
        view.onRelativeMouseChange = onRelativeMouseChange
        view.onToggleSwapCmdToCtrl = onToggleSwapCmdToCtrl
        view.onToggleFullscreen = onToggleFullscreen
        view.onRequestDisconnect = onRequestDisconnect
        return view
    }

    func updateNSView(_ nsView: StreamCanvasNSView, context: Context) {
        nsView.videoAspectRatio = videoAspectRatio
        nsView.fillScreen = fillScreen
        nsView.swapCmdToCtrl = swapCmdToCtrl
        nsView.relativeMouseEnabled = relativeMouseEnabled
        nsView.onRelativeMouseChange = onRelativeMouseChange
        nsView.onToggleSwapCmdToCtrl = onToggleSwapCmdToCtrl
        nsView.onToggleFullscreen = onToggleFullscreen
        nsView.onRequestDisconnect = onRequestDisconnect
    }
}
