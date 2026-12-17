import AVFoundation
import GameController
import SwiftUI
import UIKit
import UIKit.UIGestureRecognizerSubclass

private final class IndirectPointerGestureRecognizer: UIGestureRecognizer {
    var onPointerEvent: ((_ location: CGPoint, _ buttonMask: UIEvent.ButtonMask, _ allEnded: Bool) -> Void)?

    override init(target: Any?, action: Selector?) {
        super.init(target: target, action: action)
        allowedTouchTypes = [NSNumber(value: UITouch.TouchType.indirectPointer.rawValue)]
        cancelsTouchesInView = false
        delaysTouchesBegan = false
        delaysTouchesEnded = false
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        guard let touch = touches.first(where: { $0.type == .indirectPointer }) else { return }
        state = (state == .possible) ? .began : .changed
        let mask: UIEvent.ButtonMask = event.buttonMask.isEmpty ? .primary : event.buttonMask
        onPointerEvent?(touch.location(in: view), mask, false)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        guard let touch = touches.first(where: { $0.type == .indirectPointer }) else { return }
        state = .changed
        onPointerEvent?(touch.location(in: view), event.buttonMask, false)
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        guard let touch = touches.first(where: { $0.type == .indirectPointer }) else { return }
        let remaining = (event.allTouches ?? []).contains { t in
            t.type == .indirectPointer && !touches.contains(t) && (t.phase == .began || t.phase == .moved || t.phase == .stationary)
        }
        onPointerEvent?(touch.location(in: view), remaining ? event.buttonMask : [], !remaining)
        if !remaining { state = .ended }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        let loc = touches.first?.location(in: view) ?? .zero
        onPointerEvent?(loc, [], true)
        state = .cancelled
    }
}

/// SwiftUI wrapper hosting the hardware `AVSampleBufferDisplayLayer` plus
/// full iPadOS / iOS input: Hardware Mouse & Magic Keyboard Trackpad (zero-latency
/// Left/Right/Middle press+drag, hover, scroll, hidden duplicate iPadOS pointer),
/// Unified Touchscreen State Machine (Trackpad & Direct Touch with clean 2-finger Right Click),
/// Hardware Keyboard (`UIKey`), On-Screen Software Keyboard (`UIKeyInput`), and Game Controllers.
struct StreamSurfaceRepresentable: UIViewRepresentable {
    let displayLayer: AVSampleBufferDisplayLayer
    let videoWidth: Int
    let videoHeight: Int
    let inputMode: StreamInputMode
    let swapCmdToCtrl: Bool
    let relativeMouseEnabled: Bool
    let isStreaming: Bool
    let showShortcutBar: Bool
    @Binding var showSoftwareKeyboard: Bool

    func makeUIView(context: Context) -> StreamInputContainerView {
        let view = StreamInputContainerView(displayLayer: displayLayer)
        view.videoWidth = videoWidth
        view.videoHeight = videoHeight
        view.inputMode = inputMode
        view.swapCmdToCtrl = swapCmdToCtrl
        view.relativeMouseEnabled = relativeMouseEnabled
        view.isStreaming = isStreaming
        view.showShortcutBar = showShortcutBar
        view.onKeyboardDismissed = {
            DispatchQueue.main.async {
                showSoftwareKeyboard = false
            }
        }
        return view
    }

    func updateUIView(_ uiView: StreamInputContainerView, context: Context) {
        let layoutAffectingChanged = uiView.videoWidth != videoWidth
            || uiView.videoHeight != videoHeight
            || uiView.isStreaming != isStreaming
            || uiView.showShortcutBar != showShortcutBar
        uiView.videoWidth = videoWidth
        uiView.videoHeight = videoHeight
        uiView.inputMode = inputMode
        uiView.swapCmdToCtrl = swapCmdToCtrl
        uiView.relativeMouseEnabled = relativeMouseEnabled
        uiView.isStreaming = isStreaming
        uiView.showShortcutBar = showShortcutBar
        if layoutAffectingChanged {
            uiView.updateVideoLayerLayout(animated: true, duration: 0.22)
        }
        uiView.syncKeyboardVisibility(showSoftwareKeyboard)
    }
}

final class StreamInputContainerView: UIView, UIKeyInput, UIGestureRecognizerDelegate, UIPointerInteractionDelegate, UIPencilInteractionDelegate {
    private let videoLayer: AVSampleBufferDisplayLayer
    var videoWidth: Int = 1920
    var videoHeight: Int = 1080
    var inputMode: StreamInputMode = .trackpad
    var swapCmdToCtrl: Bool = true
    var relativeMouseEnabled: Bool = false
    var isStreaming: Bool = false
    var showShortcutBar: Bool = false
    var onKeyboardDismissed: (() -> Void)?

    private var pointerInteraction: UIPointerInteraction?
    private var pencilInteraction: UIPencilInteraction?
    private var softwareKeyboardWanted = false
    private var keyboardOverlapHeight: CGFloat = 0
    private let hiddenInputView = UIView(frame: .zero)
    private var activeModifierVKs: Set<UInt16> = []
    private var lastHardwareKeyTime: CFTimeInterval = 0
    private var activeControllers: [GCController] = []

    // Hardware Mouse / Magic Keyboard Trackpad state
    private var lastHoverPoint: CGPoint?
    private var lastPointerDragPoint: CGPoint?
    private var lastScrollPoint: CGPoint = .zero
    private var activePointerMask: UIEvent.ButtonMask = []
    private var mouseButtonPressTime: [Int32: CFTimeInterval] = [:]
    private var mouseButtonReleaseWork: [Int32: DispatchWorkItem] = [:]
    private var lastPointerSecondaryTime: CFTimeInterval = 0
    private var pointerRelAccumX: CGFloat = 0
    private var pointerRelAccumY: CGFloat = 0

    // Unified Touchscreen (`direct` / `pencil`) state machine
    private var activeDirectTouches: Set<UITouch> = []
    private var maxDirectTouches: Int = 0
    private var touchDownTime: CFTimeInterval = 0
    private var touchStartPoint: CGPoint = .zero
    private var touchLastPoint: CGPoint = .zero
    private var touchMovedBeyondSlop: Bool = false
    private var touchRelAccumX: CGFloat = 0
    private var touchRelAccumY: CGFloat = 0

    private var lastTapEndTime: CFTimeInterval = 0
    private var tapThenDragArmed: Bool = false
    private var trackpadDraggingLeft: Bool = false
    private var trackpadLongPressWork: DispatchWorkItem?

    private var directLeftDownSent: Bool = false
    private var directPendingWork: DispatchWorkItem?

    private var twoFingerStartTime: CFTimeInterval = 0
    private var twoFingerInitialMid: CGPoint = .zero
    private var twoFingerLastMid: CGPoint = .zero
    private var twoFingerDidScroll: Bool = false
    private var twoFingerScrollRemY: CGFloat = 0
    private var twoFingerScrollRemX: CGFloat = 0
    private var suppressSingleUntilAllUp: Bool = false

    private let lightHaptic = UIImpactFeedbackGenerator(style: .light)

    init(displayLayer: AVSampleBufferDisplayLayer) {
        self.videoLayer = displayLayer
        super.init(frame: .zero)
        backgroundColor = .black
        isMultipleTouchEnabled = true

        displayLayer.frame = bounds
        displayLayer.videoGravity = .resizeAspect
        layer.addSublayer(displayLayer)

        installPointerAndHardwareInput()
        installKeyboardFrameObservers()
        installGameControllerObservers()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) not implemented")
    }

    deinit {
        cancelPendingTouchTimers()
        for work in mouseButtonReleaseWork.values { work.cancel() }
        NotificationCenter.default.removeObserver(self)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        updateVideoLayerLayout(animated: false, duration: 0)
    }

    func updateVideoLayerLayout(animated: Bool, duration: TimeInterval) {
        let targetRect = renderedVideoRect()
        CATransaction.begin()
        if animated && duration > 0 {
            CATransaction.setAnimationDuration(duration)
            CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeOut))
        } else {
            CATransaction.setDisableActions(true)
        }
        videoLayer.frame = targetRect
        CATransaction.commit()
        pointerInteraction?.invalidate()
    }

    func invalidatePointerInteraction() {
        pointerInteraction?.invalidate()
    }

    private func installKeyboardFrameObservers() {
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleKeyboardWillChangeFrame(_:)),
            name: UIResponder.keyboardWillChangeFrameNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleKeyboardWillHide(_:)),
            name: UIResponder.keyboardWillHideNotification,
            object: nil
        )
    }

    @objc private func handleKeyboardWillChangeFrame(_ note: Notification) {
        guard let info = note.userInfo,
              let endFrameScreen = info[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect
        else { return }
        let duration = (info[UIResponder.keyboardAnimationDurationUserInfoKey] as? TimeInterval) ?? 0.25
        let endFrameInView = convert(endFrameScreen, from: nil)
        let overlap: CGFloat
        // Detect docked software keyboards in both Portrait and Landscape (ignore tiny floating keyboards on iPad)
        let isDockedWidth = bounds.width <= 0 || endFrameInView.width >= bounds.width * 0.72
        if bounds.intersects(endFrameInView) && endFrameInView.height > 40 && isDockedWidth {
            overlap = max(0, bounds.maxY - endFrameInView.minY)
        } else {
            overlap = 0
        }
        if abs(overlap - keyboardOverlapHeight) > 0.5 {
            keyboardOverlapHeight = overlap
            updateVideoLayerLayout(animated: true, duration: duration)
        }
    }

    @objc private func handleKeyboardWillHide(_ note: Notification) {
        let duration = (note.userInfo?[UIResponder.keyboardAnimationDurationUserInfoKey] as? TimeInterval) ?? 0.25
        if keyboardOverlapHeight != 0 {
            keyboardOverlapHeight = 0
            updateVideoLayerLayout(animated: true, duration: duration)
        }
        if softwareKeyboardWanted {
            softwareKeyboardWanted = false
            reloadInputViews()
            onKeyboardDismissed?()
        }
    }

    // MARK: - UIPointerInteractionDelegate (Hide Duplicate iPadOS Cursor Over Active Stream)

    func pointerInteraction(_ interaction: UIPointerInteraction, regionFor request: UIPointerRegionRequest, defaultRegion: UIPointerRegion) -> UIPointerRegion? {
        guard isStreaming else { return nil }
        let videoRect = renderedVideoRect()
        guard videoRect.width > 1, videoRect.height > 1 else { return nil }
        if videoRect.contains(request.location) {
            return UIPointerRegion(rect: videoRect, identifier: "nodedeck.stream.video")
        }
        return nil
    }

    func pointerInteraction(_ interaction: UIPointerInteraction, styleFor region: UIPointerRegion) -> UIPointerStyle? {
        guard isStreaming else { return nil }
        return UIPointerStyle.hidden()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil {
            inputAssistantItem.leadingBarButtonGroups = []
            inputAssistantItem.trailingBarButtonGroups = []
            DispatchQueue.main.async { [weak self] in
                guard let self, self.window != nil, !self.isFirstResponder else { return }
                self.becomeFirstResponder()
            }
        }
    }

    override var inputView: UIView? {
        softwareKeyboardWanted ? nil : hiddenInputView
    }

    // MARK: - First Responder & Software Keyboard (UIKeyInput)

    override var canBecomeFirstResponder: Bool { true }

    var hasText: Bool { true }

    var autocorrectionType: UITextAutocorrectionType {
        get { .no }
        set {}
    }

    var autocapitalizationType: UITextAutocapitalizationType {
        get { .none }
        set {}
    }

    var spellCheckingType: UITextSpellCheckingType {
        get { .no }
        set {}
    }

    var smartQuotesType: UITextSmartQuotesType {
        get { .no }
        set {}
    }

    var smartDashesType: UITextSmartDashesType {
        get { .no }
        set {}
    }

    var keyboardType: UIKeyboardType {
        get { .asciiCapable }
        set {}
    }

    func syncKeyboardVisibility(_ shouldShow: Bool) {
        guard shouldShow != softwareKeyboardWanted else { return }
        softwareKeyboardWanted = shouldShow
        if !isFirstResponder {
            becomeFirstResponder()
        }
        reloadInputViews()
    }

    func insertText(_ text: String) {
        // Avoid double-sending single ASCII chars already delivered by hardware pressesBegan
        if text.count == 1,
           let scalar = text.unicodeScalars.first,
           scalar.isASCII,
           CACurrentMediaTime() - lastHardwareKeyTime < 0.08 {
            return
        }
        LimelightLifecycle.shared.sendTypedText(text)
    }

    func deleteBackward() {
        if CACurrentMediaTime() - lastHardwareKeyTime < 0.08 {
            return
        }
        LimelightLifecycle.shared.tapKey(vk: 0x08) // VK_BACK
    }

    // MARK: - Hardware Keyboard (Magic Keyboard / Bluetooth Keyboard)

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        var handled = false
        for press in presses {
            if let key = press.key, let rawMapping = Self.win32VK(for: key.keyCode) {
                let mapping = remappedVK(rawMapping)
                if Self.isModifierVK(mapping.vk) {
                    activeModifierVKs.insert(mapping.vk)
                    let mods = currentModifierBits()
                    LimelightLifecycle.shared.sendKey(vk: mapping.vk, down: true, modifiers: mods, extended: mapping.extended)
                } else {
                    lastHardwareKeyTime = CACurrentMediaTime()
                    let mods = effectiveModifierBits(for: key.modifierFlags)
                    LimelightLifecycle.shared.sendKey(vk: mapping.vk, down: true, modifiers: mods, extended: mapping.extended)
                }
                handled = true
            }
        }
        if !handled {
            super.pressesBegan(presses, with: event)
        }
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        var handled = false
        for press in presses {
            if let key = press.key, let rawMapping = Self.win32VK(for: key.keyCode) {
                let mapping = remappedVK(rawMapping)
                if Self.isModifierVK(mapping.vk) {
                    activeModifierVKs.remove(mapping.vk)
                    let mods = currentModifierBits()
                    LimelightLifecycle.shared.sendKey(vk: mapping.vk, down: false, modifiers: mods, extended: mapping.extended)
                } else {
                    let mods = effectiveModifierBits(for: key.modifierFlags)
                    LimelightLifecycle.shared.sendKey(vk: mapping.vk, down: false, modifiers: mods, extended: mapping.extended)
                }
                handled = true
            }
        }
        if !handled {
            super.pressesEnded(presses, with: event)
        }
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        pressesEnded(presses, with: event)
    }

    private func remappedVK(_ m: (vk: UInt16, extended: Bool)) -> (vk: UInt16, extended: Bool) {
        guard swapCmdToCtrl else { return m }
        // Map Command (⌘) -> Ctrl for Windows/Linux copy-paste while keeping physical Control (⌃) as Ctrl
        // so terminal shortcuts like ⌃C / ⌃D / ⌃R never break.
        switch m.vk {
        case 0x5B: return (0xA2, false) // LCmd -> LCtrl
        case 0x5C: return (0xA3, true)  // RCmd -> RCtrl
        default: return m
        }
    }

    private static func isModifierVK(_ vk: UInt16) -> Bool {
        switch vk {
        case 0xA0, 0xA1, 0xA2, 0xA3, 0xA4, 0xA5, 0x5B, 0x5C:
            return true
        default:
            return false
        }
    }

    private func currentModifierBits() -> Int8 {
        var m: Int32 = 0
        if activeModifierVKs.contains(0xA0) || activeModifierVKs.contains(0xA1) { m |= MODIFIER_SHIFT }
        if activeModifierVKs.contains(0xA2) || activeModifierVKs.contains(0xA3) { m |= MODIFIER_CTRL }
        if activeModifierVKs.contains(0xA4) || activeModifierVKs.contains(0xA5) { m |= MODIFIER_ALT }
        if activeModifierVKs.contains(0x5B) || activeModifierVKs.contains(0x5C) { m |= MODIFIER_META }
        return Int8(m)
    }

    private func effectiveModifierBits(for flags: UIKeyModifierFlags) -> Int8 {
        if !activeModifierVKs.isEmpty {
            return currentModifierBits()
        }
        var m: Int32 = 0
        if flags.contains(.shift) { m |= MODIFIER_SHIFT }
        if flags.contains(.control) {
            m |= MODIFIER_CTRL
        }
        if flags.contains(.alternate) { m |= MODIFIER_ALT }
        if flags.contains(.command) {
            m |= swapCmdToCtrl ? MODIFIER_CTRL : MODIFIER_META
        }
        return Int8(m)
    }

    // MARK: - Hardware Mouse / Magic Keyboard Trackpad Input

    private func installPointerAndHardwareInput() {
        let pInteraction = UIPointerInteraction(delegate: self)
        addInteraction(pInteraction)
        self.pointerInteraction = pInteraction

        let indirectOnly = [NSNumber(value: UITouch.TouchType.indirectPointer.rawValue)]
        let pointerAndPencil = [
            NSNumber(value: UITouch.TouchType.indirectPointer.rawValue),
            NSNumber(value: UITouch.TouchType.pencil.rawValue)
        ]

        // Pointer & Apple Pencil hover (exact absolute position or relative delta)
        let hover = UIHoverGestureRecognizer(target: self, action: #selector(handleHover(_:)))
        hover.allowedTouchTypes = pointerAndPencil
        hover.delegate = self
        addGestureRecognizer(hover)

        // Apple Pencil Pro Squeeze -> Right-Click (iPadOS 17.5+)
        let pencil = UIPencilInteraction()
        pencil.delegate = self
        addInteraction(pencil)
        self.pencilInteraction = pencil

        // Direct hardware mouse/trackpad button + drag recognizer (Left, Right, Middle, X1, X2)
        let pointerGR = IndirectPointerGestureRecognizer(target: nil, action: nil)
        pointerGR.delegate = self
        pointerGR.onPointerEvent = { [weak self] location, buttonMask, allEnded in
            self?.handleIndirectPointerEvent(location: location, buttonMask: buttonMask, allEnded: allEnded)
        }
        addGestureRecognizer(pointerGR)

        // Secondary click fallback for iPadOS versions that route Magic Trackpad 2-finger clicks via buttonMaskRequired
        let secondaryTap = UITapGestureRecognizer(target: self, action: #selector(handleSecondaryFallbackTap(_:)))
        secondaryTap.allowedTouchTypes = indirectOnly
        secondaryTap.buttonMaskRequired = .secondary
        secondaryTap.cancelsTouchesInView = false
        secondaryTap.delaysTouchesBegan = false
        secondaryTap.delaysTouchesEnded = false
        secondaryTap.delegate = self
        addGestureRecognizer(secondaryTap)

        // Hardware mouse wheel & Magic Keyboard trackpad 2-finger scroll (never touches direct fingers)
        let hwScroll = UIPanGestureRecognizer(target: self, action: #selector(handleHardwareScroll(_:)))
        hwScroll.allowedTouchTypes = []
        hwScroll.allowedScrollTypesMask = .all
        hwScroll.cancelsTouchesInView = false
        hwScroll.delegate = self
        addGestureRecognizer(hwScroll)
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        true
    }

    @objc private func handleHover(_ gr: UIHoverGestureRecognizer) {
        let pt = gr.location(in: self)
        if relativeMouseEnabled {
            switch gr.state {
            case .began:
                lastHoverPoint = pt
                pointerRelAccumX = 0
                pointerRelAccumY = 0
            case .changed:
                if let prev = lastHoverPoint {
                    sendAccumulatedRelativePointer(dx: (pt.x - prev.x) * 1.5, dy: (pt.y - prev.y) * 1.5)
                }
                lastHoverPoint = pt
            default:
                lastHoverPoint = nil
                pointerRelAccumX = 0
                pointerRelAccumY = 0
            }
        } else {
            switch gr.state {
            case .began, .changed:
                lastHoverPoint = pt
                sendAbsoluteCursor(at: pt)
            default:
                lastHoverPoint = nil
            }
        }
    }

    private func handleIndirectPointerEvent(location pt: CGPoint, buttonMask newMask: UIEvent.ButtonMask, allEnded: Bool) {
        if relativeMouseEnabled {
            if let prev = lastPointerDragPoint {
                sendAccumulatedRelativePointer(dx: (pt.x - prev.x) * 1.5, dy: (pt.y - prev.y) * 1.5)
            }
            lastPointerDragPoint = allEnded ? nil : pt
        } else {
            sendAbsoluteCursor(at: pt)
            lastPointerDragPoint = nil
        }

        let mapping: [(UIEvent.ButtonMask, Int32)] = [
            (.primary, Int32(BUTTON_LEFT)),
            (.secondary, Int32(BUTTON_RIGHT)),
            (UIEvent.ButtonMask(rawValue: 1 << 2), Int32(BUTTON_MIDDLE)),
            (UIEvent.ButtonMask(rawValue: 1 << 3), Int32(BUTTON_X1)),
            (UIEvent.ButtonMask(rawValue: 1 << 4), Int32(BUTTON_X2))
        ]

        let prevMask = activePointerMask
        let now = CACurrentMediaTime()

        for (bit, btn) in mapping {
            let wasDown = prevMask.contains(bit)
            let isDown = !allEnded && newMask.contains(bit)
            if !wasDown && isDown {
                mouseButtonReleaseWork[btn]?.cancel()
                mouseButtonReleaseWork[btn] = nil
                mouseButtonPressTime[btn] = now
                if bit == .secondary {
                    lastPointerSecondaryTime = now
                }
                LimelightLifecycle.shared.sendMouseButton(button: btn, pressed: true)
            } else if wasDown && !isDown {
                if bit == .secondary {
                    lastPointerSecondaryTime = now
                }
                let elapsed = now - (mouseButtonPressTime[btn] ?? 0)
                if elapsed < 0.016 {
                    let delay = 0.016 - elapsed
                    let work = DispatchWorkItem { [weak self] in
                        self?.mouseButtonReleaseWork[btn] = nil
                        LimelightLifecycle.shared.sendMouseButton(button: btn, pressed: false)
                    }
                    mouseButtonReleaseWork[btn] = work
                    DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
                } else {
                    LimelightLifecycle.shared.sendMouseButton(button: btn, pressed: false)
                }
            }
        }

        activePointerMask = allEnded ? [] : newMask
    }

    @objc private func handleSecondaryFallbackTap(_ gr: UITapGestureRecognizer) {
        let now = CACurrentMediaTime()
        guard now - lastPointerSecondaryTime > 0.25 else { return }
        lastPointerSecondaryTime = now
        if !relativeMouseEnabled {
            sendAbsoluteCursor(at: gr.location(in: self))
        }
        pulseMouseButton(Int32(BUTTON_RIGHT), duration: 0.036)
    }

    @available(iOS 17.5, *)
    func pencilInteraction(_ interaction: UIPencilInteraction, didReceiveSqueeze squeeze: UIPencilInteraction.Squeeze) {
        guard isStreaming, squeeze.phase == .ended else { return }
        let now = CACurrentMediaTime()
        guard now - lastPointerSecondaryTime > 0.18 else { return }
        lastPointerSecondaryTime = now

        if !relativeMouseEnabled {
            if let pose = squeeze.hoverPose {
                sendAbsoluteCursor(at: pose.location)
            } else if let hoverPt = lastHoverPoint {
                sendAbsoluteCursor(at: hoverPt)
            }
        }
        lightHaptic.impactOccurred()
        pulseMouseButton(Int32(BUTTON_RIGHT), duration: 0.036)
    }

    @objc private func handleHardwareScroll(_ gr: UIPanGestureRecognizer) {
        let pt = gr.translation(in: self)
        switch gr.state {
        case .began:
            lastScrollPoint = pt
        case .changed:
            let dy = pt.y - lastScrollPoint.y
            let dx = pt.x - lastScrollPoint.x
            lastScrollPoint = pt
            let vScroll = Int16(clamping: Int((dy * 3.5).rounded()))
            let hScroll = Int16(clamping: Int((-dx * 3.5).rounded()))
            if vScroll != 0 {
                LimelightLifecycle.shared.sendScroll(deltaY: vScroll)
            }
            if hScroll != 0 {
                LimelightLifecycle.shared.sendHorizontalScroll(deltaX: hScroll)
            }
        default:
            break
        }
    }

    private func sendAccumulatedRelativePointer(dx: CGFloat, dy: CGFloat) {
        pointerRelAccumX += dx
        pointerRelAccumY += dy
        let ix = Int16(clamping: Int(pointerRelAccumX.rounded(.towardZero)))
        let iy = Int16(clamping: Int(pointerRelAccumY.rounded(.towardZero)))
        if ix != 0 || iy != 0 {
            pointerRelAccumX -= CGFloat(ix)
            pointerRelAccumY -= CGFloat(iy)
            LimelightLifecycle.shared.sendRelativeMouseMove(dx: ix, dy: iy)
        }
    }

    // MARK: - Unified Touchscreen State Machine (`direct` & `pencil` ONLY)

    private func isDirectTouch(_ touch: UITouch) -> Bool {
        touch.type != .indirectPointer
    }

    private func cancelPendingTouchTimers() {
        trackpadLongPressWork?.cancel()
        trackpadLongPressWork = nil
        directPendingWork?.cancel()
        directPendingWork = nil
    }

    private func midpoint(of touches: Set<UITouch>) -> CGPoint {
        guard !touches.isEmpty else { return .zero }
        var sx: CGFloat = 0
        var sy: CGFloat = 0
        for t in touches {
            let p = t.location(in: self)
            sx += p.x
            sy += p.y
        }
        let c = CGFloat(touches.count)
        return CGPoint(x: sx / c, y: sy / c)
    }

    private func pulseMouseButton(_ button: Int32, duration: TimeInterval = 0.032) {
        LimelightLifecycle.shared.sendMouseButton(button: button, pressed: true)
        DispatchQueue.main.asyncAfter(deadline: .now() + duration) {
            LimelightLifecycle.shared.sendMouseButton(button: button, pressed: false)
        }
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        let direct = touches.filter { isDirectTouch($0) }
        guard !direct.isEmpty else { return }

        let wasEmpty = activeDirectTouches.isEmpty
        for t in direct { activeDirectTouches.insert(t) }
        let count = activeDirectTouches.count
        maxDirectTouches = max(maxDirectTouches, count)

        let now = CACurrentMediaTime()

        if wasEmpty && count == 1, let first = activeDirectTouches.first {
            let pt = first.location(in: self)
            touchDownTime = now
            touchStartPoint = pt
            touchLastPoint = pt
            touchMovedBeyondSlop = false
            touchRelAccumX = 0
            touchRelAccumY = 0
            trackpadDraggingLeft = false
            directLeftDownSent = false
            twoFingerDidScroll = false
            suppressSingleUntilAllUp = false
            cancelPendingTouchTimers()

            if inputMode == .trackpad {
                // Tap-then-drag armed if second touch lands within 280ms of a tap
                tapThenDragArmed = (now - lastTapEndTime) < 0.28
                let lp = DispatchWorkItem { [weak self] in
                    guard let self,
                          self.activeDirectTouches.count == 1,
                          self.maxDirectTouches == 1,
                          !self.touchMovedBeyondSlop,
                          !self.suppressSingleUntilAllUp
                    else { return }
                    self.trackpadDraggingLeft = true
                    self.tapThenDragArmed = false
                    self.lightHaptic.impactOccurred()
                    LimelightLifecycle.shared.sendMouseButton(button: Int32(BUTTON_LEFT), pressed: true)
                }
                trackpadLongPressWork = lp
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.38, execute: lp)
            } else {
                // Direct Touch: defer Left-Down by 75ms so a 2-finger Right Click never fires a stray Left Click first
                let pending = DispatchWorkItem { [weak self] in
                    guard let self,
                          self.activeDirectTouches.count == 1,
                          self.maxDirectTouches == 1,
                          !self.directLeftDownSent,
                          !self.suppressSingleUntilAllUp,
                          let cur = self.activeDirectTouches.first
                    else { return }
                    self.sendAbsoluteCursor(at: cur.location(in: self))
                    LimelightLifecycle.shared.sendMouseButton(button: Int32(BUTTON_LEFT), pressed: true)
                    self.directLeftDownSent = true
                }
                directPendingWork = pending
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.075, execute: pending)
            }
        } else if count == 2 {
            // Entered 2-finger gesture (Right Click or Scroll) -> cancel any single-finger pending click/drag
            cancelPendingTouchTimers()
            tapThenDragArmed = false
            suppressSingleUntilAllUp = true
            if directLeftDownSent {
                LimelightLifecycle.shared.sendMouseButton(button: Int32(BUTTON_LEFT), pressed: false)
                directLeftDownSent = false
            }
            if trackpadDraggingLeft {
                LimelightLifecycle.shared.sendMouseButton(button: Int32(BUTTON_LEFT), pressed: false)
                trackpadDraggingLeft = false
            }
            let mid = midpoint(of: activeDirectTouches)
            twoFingerStartTime = now
            twoFingerInitialMid = mid
            twoFingerLastMid = mid
            twoFingerDidScroll = false
            twoFingerScrollRemY = 0
            twoFingerScrollRemX = 0
        } else if count >= 3 {
            cancelPendingTouchTimers()
            tapThenDragArmed = false
            suppressSingleUntilAllUp = true
        }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        let direct = touches.filter { isDirectTouch($0) }
        guard !direct.isEmpty else { return }

        let count = activeDirectTouches.count
        if count == 2 {
            let mid = midpoint(of: activeDirectTouches)
            let totalDist = hypot(mid.x - twoFingerInitialMid.x, mid.y - twoFingerInitialMid.y)
            if !twoFingerDidScroll && totalDist >= 10 {
                twoFingerDidScroll = true
            }
            if twoFingerDidScroll {
                let dy = mid.y - twoFingerLastMid.y
                let dx = mid.x - twoFingerLastMid.x
                twoFingerScrollRemY += dy * 3.5
                twoFingerScrollRemX += -dx * 3.5
                let vInt = Int(twoFingerScrollRemY.rounded(.towardZero))
                let hInt = Int(twoFingerScrollRemX.rounded(.towardZero))
                if vInt != 0 {
                    twoFingerScrollRemY -= CGFloat(vInt)
                    LimelightLifecycle.shared.sendScroll(deltaY: Int16(clamping: vInt))
                }
                if hInt != 0 {
                    twoFingerScrollRemX -= CGFloat(hInt)
                    LimelightLifecycle.shared.sendHorizontalScroll(deltaX: Int16(clamping: hInt))
                }
            }
            twoFingerLastMid = mid
            return
        }

        guard count == 1, !suppressSingleUntilAllUp, maxDirectTouches == 1, let first = activeDirectTouches.first else {
            return
        }

        let pt = first.location(in: self)
        let distFromStart = hypot(pt.x - touchStartPoint.x, pt.y - touchStartPoint.y)

        if inputMode == .trackpad {
            if !touchMovedBeyondSlop && distFromStart >= 6 {
                touchMovedBeyondSlop = true
                trackpadLongPressWork?.cancel()
                trackpadLongPressWork = nil
                if tapThenDragArmed && !trackpadDraggingLeft {
                    tapThenDragArmed = false
                    trackpadDraggingLeft = true
                    lightHaptic.impactOccurred()
                    LimelightLifecycle.shared.sendMouseButton(button: Int32(BUTTON_LEFT), pressed: true)
                }
            }
            if touchMovedBeyondSlop || trackpadDraggingLeft {
                let sensitivity: CGFloat = 1.65
                touchRelAccumX += (pt.x - touchLastPoint.x) * sensitivity
                touchRelAccumY += (pt.y - touchLastPoint.y) * sensitivity
                let ix = Int16(clamping: Int(touchRelAccumX.rounded(.towardZero)))
                let iy = Int16(clamping: Int(touchRelAccumY.rounded(.towardZero)))
                if ix != 0 || iy != 0 {
                    touchRelAccumX -= CGFloat(ix)
                    touchRelAccumY -= CGFloat(iy)
                    LimelightLifecycle.shared.sendRelativeMouseMove(dx: ix, dy: iy)
                }
            }
            touchLastPoint = pt
        } else {
            // Direct Touch mode
            if !directLeftDownSent && distFromStart >= 7 {
                directPendingWork?.cancel()
                directPendingWork = nil
                sendAbsoluteCursor(at: touchStartPoint)
                LimelightLifecycle.shared.sendMouseButton(button: Int32(BUTTON_LEFT), pressed: true)
                directLeftDownSent = true
            }
            if directLeftDownSent {
                sendAbsoluteCursor(at: pt)
            }
            touchLastPoint = pt
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        handleDirectTouchesFinished(touches, cancelled: false)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        handleDirectTouchesFinished(touches, cancelled: true)
    }

    private func handleDirectTouchesFinished(_ touches: Set<UITouch>, cancelled: Bool) {
        let direct = touches.filter { isDirectTouch($0) }
        guard !direct.isEmpty else { return }

        let lastLiftedPoint = direct.first?.location(in: self) ?? touchLastPoint
        for t in direct { activeDirectTouches.remove(t) }

        if !activeDirectTouches.isEmpty {
            // Still fingers on screen (e.g., 1 of 2 fingers lifted) -> suppress stray 1-finger actions
            suppressSingleUntilAllUp = true
            cancelPendingTouchTimers()
            return
        }

        // All direct fingers have now lifted
        cancelPendingTouchTimers()
        let now = CACurrentMediaTime()

        if !cancelled {
            if maxDirectTouches == 2 && !twoFingerDidScroll && (now - twoFingerStartTime) < 0.34 {
                // Clean 2-finger Right Click with tactile feedback
                if inputMode == .directTouch {
                    sendAbsoluteCursor(at: twoFingerInitialMid)
                }
                lightHaptic.impactOccurred()
                pulseMouseButton(Int32(BUTTON_RIGHT), duration: 0.036)
            } else if maxDirectTouches == 1 && !suppressSingleUntilAllUp {
                if inputMode == .trackpad {
                    if trackpadDraggingLeft {
                        LimelightLifecycle.shared.sendMouseButton(button: Int32(BUTTON_LEFT), pressed: false)
                    } else if !touchMovedBeyondSlop && (now - touchDownTime) < 0.28 {
                        pulseMouseButton(Int32(BUTTON_LEFT), duration: 0.030)
                        lastTapEndTime = now
                    }
                } else {
                    if directLeftDownSent {
                        sendAbsoluteCursor(at: lastLiftedPoint)
                        LimelightLifecycle.shared.sendMouseButton(button: Int32(BUTTON_LEFT), pressed: false)
                    } else {
                        // Quick single tap lifted before 75ms delay -> exact Left Click at tap spot
                        sendAbsoluteCursor(at: lastLiftedPoint)
                        pulseMouseButton(Int32(BUTTON_LEFT), duration: 0.030)
                    }
                }
            } else {
                releaseAnyActiveDirectDrag()
            }
        } else {
            releaseAnyActiveDirectDrag()
        }

        trackpadDraggingLeft = false
        directLeftDownSent = false
        tapThenDragArmed = false
        twoFingerDidScroll = false
        suppressSingleUntilAllUp = false
        maxDirectTouches = 0
    }

    private func releaseAnyActiveDirectDrag() {
        if trackpadDraggingLeft {
            LimelightLifecycle.shared.sendMouseButton(button: Int32(BUTTON_LEFT), pressed: false)
            trackpadDraggingLeft = false
        }
        if directLeftDownSent {
            LimelightLifecycle.shared.sendMouseButton(button: Int32(BUTTON_LEFT), pressed: false)
            directLeftDownSent = false
        }
    }

    // MARK: - Exact Video Rect & Coordinate Mapping

    private func sendAbsoluteCursor(at point: CGPoint) {
        let rect = renderedVideoRect()
        guard rect.width > 1, rect.height > 1 else { return }
        let normX = min(max((point.x - rect.minX) / rect.width, 0), 1)
        let normY = min(max((point.y - rect.minY) / rect.height, 0), 1)
        let refW = Int16(clamping: max(1, videoWidth))
        let refH = Int16(clamping: max(1, videoHeight))
        let maxX = max(0, Int(refW) - 1)
        let maxY = max(0, Int(refH) - 1)
        let rx = Int16(clamping: min(maxX, max(0, Int((normX * CGFloat(maxX)).rounded()))))
        let ry = Int16(clamping: min(maxY, max(0, Int((normY * CGFloat(maxY)).rounded()))))
        LimelightLifecycle.shared.sendAbsoluteMousePosition(x: rx, y: ry, refWidth: refW, refHeight: refH)
    }

    private func renderedVideoRect() -> CGRect {
        let vw = CGFloat(max(1, videoWidth))
        let vh = CGFloat(max(1, videoHeight))
        let viewW = bounds.width
        let viewH = bounds.height
        guard viewW > 0, viewH > 0 else { return bounds }

        let videoAspect = vw / vh

        // Whenever a docked software keyboard or bottom shortcut bar is visible (both Portrait & Landscape),
        // smoothly fit and center the remote video in the unobstructed upper viewport with zero occlusion.
        let shortcutInset: CGFloat = showShortcutBar ? 58 : 0
        let bottomOverlap = (keyboardOverlapHeight > 40 ? keyboardOverlapHeight : 0) + shortcutInset
        if bottomOverlap > 0 {
            let safeTop = safeAreaInsets.top
            let bottomLimit = max(safeTop + 120, viewH - bottomOverlap)
            let availH = max(1, bottomLimit - safeTop)
            let availAspect = viewW / availH
            let drawW: CGFloat
            let drawH: CGFloat
            if availAspect > videoAspect {
                drawH = availH
                drawW = drawH * videoAspect
            } else {
                drawW = viewW
                drawH = drawW / videoAspect
            }
            let originX = (viewW - drawW) * 0.5
            let originY = safeTop + (availH - drawH) * 0.5
            return CGRect(x: originX, y: originY, width: drawW, height: drawH)
        }

        let viewAspect = viewW / viewH
        if viewAspect > videoAspect {
            let drawH = viewH
            let drawW = drawH * videoAspect
            return CGRect(x: (viewW - drawW) * 0.5, y: 0, width: drawW, height: drawH)
        } else {
            let drawW = viewW
            let drawH = drawW / videoAspect
            return CGRect(x: 0, y: (viewH - drawH) * 0.5, width: drawW, height: drawH)
        }
    }

    // MARK: - Game Controllers (Xbox / PlayStation / MFi)

    private func installGameControllerObservers() {
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(refreshGameControllers),
            name: .GCControllerDidConnect,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(refreshGameControllers),
            name: .GCControllerDidDisconnect,
            object: nil
        )
        refreshGameControllers()
    }

    @objc private func refreshGameControllers() {
        activeControllers = Array(GCController.controllers().prefix(4))
        let activeMask: UInt16 = UInt16((1 << activeControllers.count) - 1)
        for (idx, controller) in activeControllers.enumerated() {
            guard let gp = controller.extendedGamepad else { continue }
            gp.valueChangedHandler = { gamepad, _ in
                var buttons: Int32 = 0
                if gamepad.buttonA.isPressed { buttons |= A_FLAG }
                if gamepad.buttonB.isPressed { buttons |= B_FLAG }
                if gamepad.buttonX.isPressed { buttons |= X_FLAG }
                if gamepad.buttonY.isPressed { buttons |= Y_FLAG }
                if gamepad.dpad.up.isPressed { buttons |= UP_FLAG }
                if gamepad.dpad.down.isPressed { buttons |= DOWN_FLAG }
                if gamepad.dpad.left.isPressed { buttons |= LEFT_FLAG }
                if gamepad.dpad.right.isPressed { buttons |= RIGHT_FLAG }
                if gamepad.leftShoulder.isPressed { buttons |= LB_FLAG }
                if gamepad.rightShoulder.isPressed { buttons |= RB_FLAG }
                if gamepad.leftThumbstickButton?.isPressed == true { buttons |= LS_CLK_FLAG }
                if gamepad.rightThumbstickButton?.isPressed == true { buttons |= RS_CLK_FLAG }
                if gamepad.buttonMenu.isPressed { buttons |= PLAY_FLAG }
                if gamepad.buttonOptions?.isPressed == true { buttons |= BACK_FLAG }
                if gamepad.buttonHome?.isPressed == true { buttons |= SPECIAL_FLAG }

                let lt = UInt8(clamping: Int((gamepad.leftTrigger.value * 255.0).rounded()))
                let rt = UInt8(clamping: Int((gamepad.rightTrigger.value * 255.0).rounded()))
                let lx = Int16(clamping: Int((gamepad.leftThumbstick.xAxis.value * 32767.0).rounded()))
                let ly = Int16(clamping: Int((gamepad.leftThumbstick.yAxis.value * 32767.0).rounded()))
                let rx = Int16(clamping: Int((gamepad.rightThumbstick.xAxis.value * 32767.0).rounded()))
                let ry = Int16(clamping: Int((gamepad.rightThumbstick.yAxis.value * 32767.0).rounded()))

                LimelightLifecycle.shared.sendInput {
                    LiSendMultiControllerEvent(UInt8(idx), activeMask, buttons, lt, rt, lx, ly, rx, ry)
                }
            }
        }
    }

    // MARK: - HID KeyCode -> Win32 VK Map

    private static func win32VK(for code: UIKeyboardHIDUsage) -> (vk: UInt16, extended: Bool)? {
        switch code {
        case .keyboardA: return (0x41, false)
        case .keyboardB: return (0x42, false)
        case .keyboardC: return (0x43, false)
        case .keyboardD: return (0x44, false)
        case .keyboardE: return (0x45, false)
        case .keyboardF: return (0x46, false)
        case .keyboardG: return (0x47, false)
        case .keyboardH: return (0x48, false)
        case .keyboardI: return (0x49, false)
        case .keyboardJ: return (0x4A, false)
        case .keyboardK: return (0x4B, false)
        case .keyboardL: return (0x4C, false)
        case .keyboardM: return (0x4D, false)
        case .keyboardN: return (0x4E, false)
        case .keyboardO: return (0x4F, false)
        case .keyboardP: return (0x50, false)
        case .keyboardQ: return (0x51, false)
        case .keyboardR: return (0x52, false)
        case .keyboardS: return (0x53, false)
        case .keyboardT: return (0x54, false)
        case .keyboardU: return (0x55, false)
        case .keyboardV: return (0x56, false)
        case .keyboardW: return (0x57, false)
        case .keyboardX: return (0x58, false)
        case .keyboardY: return (0x59, false)
        case .keyboardZ: return (0x5A, false)
        case .keyboard1: return (0x31, false)
        case .keyboard2: return (0x32, false)
        case .keyboard3: return (0x33, false)
        case .keyboard4: return (0x34, false)
        case .keyboard5: return (0x35, false)
        case .keyboard6: return (0x36, false)
        case .keyboard7: return (0x37, false)
        case .keyboard8: return (0x38, false)
        case .keyboard9: return (0x39, false)
        case .keyboard0: return (0x30, false)
        case .keyboardReturnOrEnter: return (0x0D, false)
        case .keyboardEscape: return (0x1B, false)
        case .keyboardDeleteOrBackspace: return (0x08, false)
        case .keyboardTab: return (0x09, false)
        case .keyboardSpacebar: return (0x20, false)
        case .keyboardHyphen: return (0xBD, false)
        case .keyboardEqualSign: return (0xBB, false)
        case .keyboardOpenBracket: return (0xDB, false)
        case .keyboardCloseBracket: return (0xDD, false)
        case .keyboardBackslash: return (0xDC, false)
        case .keyboardSemicolon: return (0xBA, false)
        case .keyboardQuote: return (0xDE, false)
        case .keyboardGraveAccentAndTilde: return (0xC0, false)
        case .keyboardComma: return (0xBC, false)
        case .keyboardPeriod: return (0xBE, false)
        case .keyboardSlash: return (0xBF, false)
        case .keyboardCapsLock: return (0x14, false)
        case .keyboardF1: return (0x70, false)
        case .keyboardF2: return (0x71, false)
        case .keyboardF3: return (0x72, false)
        case .keyboardF4: return (0x73, false)
        case .keyboardF5: return (0x74, false)
        case .keyboardF6: return (0x75, false)
        case .keyboardF7: return (0x76, false)
        case .keyboardF8: return (0x77, false)
        case .keyboardF9: return (0x78, false)
        case .keyboardF10: return (0x79, false)
        case .keyboardF11: return (0x7A, false)
        case .keyboardF12: return (0x7B, false)
        case .keyboardInsert: return (0x2D, true)
        case .keyboardHome: return (0x24, true)
        case .keyboardPageUp: return (0x21, true)
        case .keyboardDeleteForward: return (0x2E, true)
        case .keyboardEnd: return (0x23, true)
        case .keyboardPageDown: return (0x22, true)
        case .keyboardRightArrow: return (0x27, true)
        case .keyboardLeftArrow: return (0x25, true)
        case .keyboardDownArrow: return (0x28, true)
        case .keyboardUpArrow: return (0x26, true)
        case .keyboardLeftControl: return (0xA2, false)
        case .keyboardLeftShift: return (0xA0, false)
        case .keyboardLeftAlt: return (0xA4, false)
        case .keyboardLeftGUI: return (0x5B, true)
        case .keyboardRightControl: return (0xA3, true)
        case .keyboardRightShift: return (0xA1, true)
        case .keyboardRightAlt: return (0xA5, true)
        case .keyboardRightGUI: return (0x5C, true)
        default: return nil
        }
    }
}
