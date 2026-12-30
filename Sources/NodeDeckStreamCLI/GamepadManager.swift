import Foundation
import GameController
import CMoonlightCommon

/// Bridges physical macOS game controllers (Xbox / DualSense / DualShock / Switch Pro / MFi)
/// straight into the Moonlight/Sunshine session via `LiSendControllerArrivalEvent` and
/// `LiSendMultiControllerEvent` (up to 4 simultaneous controllers).
final class GamepadManager: @unchecked Sendable {
    static let shared = GamepadManager()

    private let lock = NSLock()
    private var started = false
    private var slots: [ObjectIdentifier: UInt8] = [:]
    private var activeMask: UInt16 = 0
    private var connectObserver: NSObjectProtocol?
    private var disconnectObserver: NSObjectProtocol?

    private init() {}

    func start() {
        lock.lock()
        guard !started else {
            lock.unlock()
            return
        }
        started = true
        lock.unlock()

        GCController.shouldMonitorBackgroundEvents = true

        let nc = NotificationCenter.default
        connectObserver = nc.addObserver(
            forName: .GCControllerDidConnect,
            object: nil,
            queue: nil
        ) { [weak self] note in
            if let controller = note.object as? GCController {
                self?.attach(controller)
            }
        }
        disconnectObserver = nc.addObserver(
            forName: .GCControllerDidDisconnect,
            object: nil,
            queue: nil
        ) { [weak self] note in
            if let controller = note.object as? GCController {
                self?.detach(controller)
            }
        }

        for controller in GCController.controllers() {
            attach(controller)
        }
    }

    func stop() {
        let nc = NotificationCenter.default
        lock.lock()
        guard started else {
            lock.unlock()
            return
        }
        started = false
        let cObs = connectObserver
        let dObs = disconnectObserver
        connectObserver = nil
        disconnectObserver = nil
        let oldSlots = Array(slots.values)
        slots.removeAll()
        activeMask = 0
        lock.unlock()

        if let cObs { nc.removeObserver(cObs) }
        if let dObs { nc.removeObserver(dObs) }

        for controller in GCController.controllers() {
            controller.extendedGamepad?.valueChangedHandler = nil
        }

        for slot in oldSlots {
            LimelightLifecycle.shared.sendInput {
                _ = LiSendMultiControllerEvent(slot, 0, 0, 0, 0, 0, 0, 0, 0)
            }
        }
    }

    private func attach(_ controller: GCController) {
        guard let gamepad = controller.extendedGamepad else { return }
        let id = ObjectIdentifier(controller)

        let slot: UInt8
        let mask: UInt16
        lock.lock()
        guard started, slots[id] == nil else {
            lock.unlock()
            return
        }
        var chosen: UInt8?
        for candidate: UInt8 in 0..<4 {
            if (activeMask & (1 << candidate)) == 0 {
                chosen = candidate
                break
            }
        }
        guard let foundSlot = chosen else {
            lock.unlock()
            return
        }
        slot = foundSlot
        slots[id] = slot
        activeMask |= (1 << slot)
        mask = activeMask
        lock.unlock()

        let ctype = Self.detectControllerType(controller)
        let supportedFlags: UInt32 =
            UInt32(A_FLAG | B_FLAG | X_FLAG | Y_FLAG |
                   UP_FLAG | DOWN_FLAG | LEFT_FLAG | RIGHT_FLAG |
                   LB_FLAG | RB_FLAG | PLAY_FLAG | BACK_FLAG |
                   LS_CLK_FLAG | RS_CLK_FLAG | SPECIAL_FLAG)
        LimelightLifecycle.shared.sendInput {
            _ = LiSendControllerArrivalEvent(
                slot,
                mask,
                ctype,
                supportedFlags,
                UInt16(LI_CCAP_ANALOG_TRIGGERS)
            )
        }

        gamepad.valueChangedHandler = { [weak self] pad, _ in
            self?.sendState(slot: slot, pad: pad)
        }
        sendState(slot: slot, pad: gamepad)
    }

    private func detach(_ controller: GCController) {
        controller.extendedGamepad?.valueChangedHandler = nil
        let id = ObjectIdentifier(controller)

        let slot: UInt8
        let mask: UInt16
        lock.lock()
        guard let existingSlot = slots.removeValue(forKey: id) else {
            lock.unlock()
            return
        }
        slot = existingSlot
        activeMask &= ~(1 << slot)
        mask = activeMask
        lock.unlock()

        LimelightLifecycle.shared.sendInput {
            _ = LiSendMultiControllerEvent(slot, mask, 0, 0, 0, 0, 0, 0, 0)
        }
    }

    private func sendState(slot: UInt8, pad: GCExtendedGamepad) {
        let mask: UInt16
        lock.lock()
        guard started else {
            lock.unlock()
            return
        }
        mask = activeMask
        lock.unlock()

        var flags: Int32 = 0
        if pad.buttonA.isPressed { flags |= A_FLAG }
        if pad.buttonB.isPressed { flags |= B_FLAG }
        if pad.buttonX.isPressed { flags |= X_FLAG }
        if pad.buttonY.isPressed { flags |= Y_FLAG }
        if pad.dpad.up.isPressed { flags |= UP_FLAG }
        if pad.dpad.down.isPressed { flags |= DOWN_FLAG }
        if pad.dpad.left.isPressed { flags |= LEFT_FLAG }
        if pad.dpad.right.isPressed { flags |= RIGHT_FLAG }
        if pad.leftShoulder.isPressed { flags |= LB_FLAG }
        if pad.rightShoulder.isPressed { flags |= RB_FLAG }
        if pad.buttonMenu.isPressed { flags |= PLAY_FLAG }
        if pad.buttonOptions?.isPressed == true { flags |= BACK_FLAG }
        if pad.leftThumbstickButton?.isPressed == true { flags |= LS_CLK_FLAG }
        if pad.rightThumbstickButton?.isPressed == true { flags |= RS_CLK_FLAG }
        if pad.buttonHome?.isPressed == true { flags |= SPECIAL_FLAG }

        let lt = UInt8(clamping: Int((pad.leftTrigger.value * 255.0).rounded()))
        let rt = UInt8(clamping: Int((pad.rightTrigger.value * 255.0).rounded()))
        let lx = Self.axisToInt16(pad.leftThumbstick.xAxis.value)
        let ly = Self.axisToInt16(pad.leftThumbstick.yAxis.value)
        let rx = Self.axisToInt16(pad.rightThumbstick.xAxis.value)
        let ry = Self.axisToInt16(pad.rightThumbstick.yAxis.value)

        LimelightLifecycle.shared.sendInput {
            _ = LiSendMultiControllerEvent(slot, mask, flags, lt, rt, lx, ly, rx, ry)
        }
    }

    private static func axisToInt16(_ value: Float) -> Int16 {
        let clamped = max(-1.0, min(1.0, value))
        if clamped <= -1.0 { return Int16.min }
        return Int16(clamping: Int((clamped * 32767.0).rounded()))
    }

    private static func detectControllerType(_ controller: GCController) -> UInt8 {
        let name = (controller.vendorName ?? "").lowercased()
        if name.contains("dualshock") || name.contains("dualsense") || name.contains("playstation") {
            return UInt8(LI_CTYPE_PS)
        }
        if name.contains("switch") || name.contains("pro controller") || name.contains("joy-con") {
            return UInt8(LI_CTYPE_NINTENDO)
        }
        return UInt8(LI_CTYPE_XBOX)
    }
}
