import AVFoundation
import CoreMedia
import Foundation
import SwiftUI
import UIKit
import VideoToolbox

// MARK: - Singleton Active Session Bridge & Serialized Limelight Lifecycle

private final class ActiveMoonlightBridge: @unchecked Sendable {
    static let shared = ActiveMoonlightBridge()
    let lock = NSLock()
    weak var session: MoonlightStreamSession?
    weak var pipeline: MoonlightMediaPipeline?
    var generation: UInt64 = 0
}

final class LimelightLifecycle: @unchecked Sendable {
    static let shared = LimelightLifecycle()

    private let lifecycleQueue = DispatchQueue(label: "com.nodedeck.ios.limelight.lifecycle", qos: .userInitiated)
    private let keySequenceQueue = DispatchQueue(label: "com.nodedeck.ios.limelight.keys", qos: .userInteractive)
    private let inputLock = NSLock()
    private var inputAllowed = false
    private var hasActiveConnection = false

    private let generationLock = NSLock()
    private var currentGeneration: UInt64 = 0

    func nextGeneration() -> UInt64 {
        generationLock.withLock {
            currentGeneration &+= 1
            return currentGeneration
        }
    }

    func isCurrent(generation: UInt64) -> Bool {
        generationLock.withLock { currentGeneration == generation }
    }

    func setInputAllowed(_ allowed: Bool) {
        inputLock.withLock { inputAllowed = allowed }
    }

    func interruptAndDisableInput() {
        setInputAllowed(false)
        LiInterruptConnection()
    }

    func sendInput(_ body: () -> Void) {
        inputLock.lock()
        defer { inputLock.unlock() }
        guard inputAllowed else { return }
        body()
    }

    func releaseAllRemoteModifiers() {
        let modifierVKs: [(vk: UInt16, extended: Bool)] = [
            (0xA0, false), (0xA1, true),
            (0xA2, false), (0xA3, true),
            (0xA4, false), (0xA5, true),
            (0x5B, true),  (0x5C, true)
        ]
        sendInput {
            for item in modifierVKs {
                let encodedKey = Int16(bitPattern: 0x8000 | (item.vk & 0xFF))
                let mods: Int8 = item.extended ? Int8(MODIFIER_EXTENDED) : 0
                LiSendKeyboardEvent2(encodedKey, Int8(KEY_ACTION_UP), mods, 0)
            }
            LiSendMouseButtonEvent(Int8(BUTTON_ACTION_RELEASE), Int32(BUTTON_LEFT))
            LiSendMouseButtonEvent(Int8(BUTTON_ACTION_RELEASE), Int32(BUTTON_RIGHT))
            LiSendMouseButtonEvent(Int8(BUTTON_ACTION_RELEASE), Int32(BUTTON_MIDDLE))
        }
    }

    func stopConnection() async {
        interruptAndDisableInput()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            lifecycleQueue.async {
                self.setInputAllowed(false)
                if self.hasActiveConnection {
                    LiStopConnection()
                    self.hasActiveConnection = false
                }
                continuation.resume()
            }
        }
    }

    func startConnection(
        generation: UInt64,
        beforeStart: @escaping @Sendable () -> Void,
        startBlock: @escaping @Sendable () -> Int32
    ) async -> Int32? {
        await withCheckedContinuation { (continuation: CheckedContinuation<Int32?, Never>) in
            lifecycleQueue.async {
                self.setInputAllowed(false)
                if self.hasActiveConnection {
                    LiStopConnection()
                    self.hasActiveConnection = false
                }
                guard self.isCurrent(generation: generation) else {
                    continuation.resume(returning: nil)
                    return
                }
                beforeStart()
                self.hasActiveConnection = true
                let rc = startBlock()
                if rc == 0 {
                    if self.isCurrent(generation: generation) {
                        self.setInputAllowed(true)
                        self.releaseAllRemoteModifiers()
                        continuation.resume(returning: 0)
                    } else {
                        self.setInputAllowed(false)
                        LiStopConnection()
                        self.hasActiveConnection = false
                        continuation.resume(returning: nil)
                    }
                } else {
                    self.setInputAllowed(false)
                    self.hasActiveConnection = false
                    continuation.resume(returning: rc)
                }
            }
        }
    }

    // MARK: - Input Helpers

    func sendRelativeMouseMove(dx: Int16, dy: Int16) {
        guard dx != 0 || dy != 0 else { return }
        sendInput {
            LiSendMouseMoveEvent(dx, dy)
        }
    }

    func sendAbsoluteMousePosition(x: Int16, y: Int16, refWidth: Int16, refHeight: Int16) {
        guard refWidth > 0 && refHeight > 0 else { return }
        sendInput {
            LiSendMousePositionEvent(x, y, refWidth, refHeight)
        }
    }

    func sendMouseButton(button: Int32, pressed: Bool) {
        sendInput {
            LiSendMouseButtonEvent(Int8(pressed ? BUTTON_ACTION_PRESS : BUTTON_ACTION_RELEASE), button)
        }
    }

    func sendScroll(deltaY: Int16) {
        guard deltaY != 0 else { return }
        sendInput {
            LiSendHighResScrollEvent(deltaY)
        }
    }

    func sendHorizontalScroll(deltaX: Int16) {
        guard deltaX != 0 else { return }
        sendInput {
            LiSendHighResHScrollEvent(deltaX)
        }
    }

    func sendKey(vk: UInt16, down: Bool, modifiers: Int8 = 0, extended: Bool = false) {
        let encodedKey = Int16(bitPattern: 0x8000 | (vk & 0xFF))
        let flags: Int8 = extended ? (modifiers | Int8(MODIFIER_EXTENDED)) : modifiers
        sendInput {
            LiSendKeyboardEvent2(encodedKey, Int8(down ? KEY_ACTION_DOWN : KEY_ACTION_UP), flags, 0)
        }
    }

    func tapKey(vk: UInt16, modifiers: Int8 = 0, extended: Bool = false) {
        sendKey(vk: vk, down: true, modifiers: modifiers, extended: extended)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.035) {
            self.sendKey(vk: vk, down: false, modifiers: modifiers, extended: extended)
        }
    }

    func tapCombo(
        modifierVK: UInt16,
        modifierBit: Int8,
        modifierExtended: Bool = false,
        keyVK: UInt16,
        keyExtended: Bool = false
    ) {
        sendKey(vk: modifierVK, down: true, modifiers: modifierBit, extended: modifierExtended)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.015) {
            self.sendKey(vk: keyVK, down: true, modifiers: modifierBit, extended: keyExtended)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.035) {
                self.sendKey(vk: keyVK, down: false, modifiers: modifierBit, extended: keyExtended)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.015) {
                    self.sendKey(vk: modifierVK, down: false, modifiers: 0, extended: modifierExtended)
                }
            }
        }
    }

    func sendUTF8Text(_ text: String) {
        guard !text.isEmpty else { return }
        let bytes = Array(text.utf8)
        sendInput {
            bytes.withUnsafeBufferPointer { ptr in
                guard let base = ptr.baseAddress else { return }
                base.withMemoryRebound(to: CChar.self, capacity: bytes.count) { cPtr in
                    LiSendUtf8TextEvent(cPtr, UInt32(bytes.count))
                }
            }
        }
    }

    /// Sends typed text using genuine Win32 VK keystrokes for all ASCII characters
    /// (working reliably on Linux X11/Wayland, Windows, and macOS hosts without
    /// triggering broken Linux Ctrl+Shift+U Unicode injection), falling back to
    /// `LiSendUtf8TextEvent` only for non-ASCII characters (e.g. CJK / emoji).
    func sendTypedText(_ text: String) {
        guard !text.isEmpty else { return }
        keySequenceQueue.async {
            var nonAsciiBuffer = ""
            func flushNonAscii() {
                guard !nonAsciiBuffer.isEmpty else { return }
                self.sendUTF8Text(nonAsciiBuffer)
                nonAsciiBuffer.removeAll(keepingCapacity: true)
            }

            for ch in text {
                if let mapped = Self.asciiToWin32VK(ch) {
                    flushNonAscii()
                    if mapped.shifted {
                        self.sendKey(vk: 0xA0, down: true, modifiers: Int8(MODIFIER_SHIFT), extended: false)
                        usleep(6_000)
                        self.sendKey(vk: mapped.vk, down: true, modifiers: Int8(MODIFIER_SHIFT), extended: false)
                        usleep(10_000)
                        self.sendKey(vk: mapped.vk, down: false, modifiers: Int8(MODIFIER_SHIFT), extended: false)
                        usleep(6_000)
                        self.sendKey(vk: 0xA0, down: false, modifiers: 0, extended: false)
                        usleep(6_000)
                    } else {
                        self.sendKey(vk: mapped.vk, down: true, modifiers: 0, extended: false)
                        usleep(10_000)
                        self.sendKey(vk: mapped.vk, down: false, modifiers: 0, extended: false)
                        usleep(6_000)
                    }
                } else {
                    nonAsciiBuffer.append(ch)
                }
            }
            flushNonAscii()
        }
    }

    private static func asciiToWin32VK(_ ch: Character) -> (vk: UInt16, shifted: Bool)? {
        guard let scalar = ch.unicodeScalars.first, ch.unicodeScalars.count == 1, scalar.isASCII else {
            return nil
        }
        let v = scalar.value
        if v >= 0x61 && v <= 0x7A { // a-z
            return (UInt16(0x41 + (v - 0x61)), false)
        }
        if v >= 0x41 && v <= 0x5A { // A-Z
            return (UInt16(v), true)
        }
        if v >= 0x30 && v <= 0x39 { // 0-9
            return (UInt16(v), false)
        }
        switch ch {
        case " ": return (0x20, false)
        case "\n", "\r": return (0x0D, false)
        case "\t": return (0x09, false)
        case "-": return (0xBD, false)
        case "=": return (0xBB, false)
        case "[": return (0xDB, false)
        case "]": return (0xDD, false)
        case "\\": return (0xDC, false)
        case ";": return (0xBA, false)
        case "'": return (0xDE, false)
        case "`": return (0xC0, false)
        case ",": return (0xBC, false)
        case ".": return (0xBE, false)
        case "/": return (0xBF, false)
        case "!": return (0x31, true)
        case "@": return (0x32, true)
        case "#": return (0x33, true)
        case "$": return (0x34, true)
        case "%": return (0x35, true)
        case "^": return (0x36, true)
        case "&": return (0x37, true)
        case "*": return (0x38, true)
        case "(": return (0x39, true)
        case ")": return (0x30, true)
        case "_": return (0xBD, true)
        case "+": return (0xBB, true)
        case "{": return (0xDB, true)
        case "}": return (0xDD, true)
        case "|": return (0xDC, true)
        case ":": return (0xBA, true)
        case "\"": return (0xDE, true)
        case "~": return (0xC0, true)
        case "<": return (0xBC, true)
        case ">": return (0xBE, true)
        case "?": return (0xBF, true)
        default: return nil
        }
    }
}

// MARK: - Media Pipeline (VideoToolbox + AVSampleBufferDisplayLayer + libopus + AVAudioEngine)

private final class MoonlightMediaPipeline: @unchecked Sendable {
    let displayLayer = AVSampleBufferDisplayLayer()

    private let renderLock = NSLock()
    private var formatDescription: CMVideoFormatDescription?
    private var videoFormat: Int32 = 0
    private var vpsData: Data?
    private var spsData: Data?
    private var ppsData: Data?
    private var hasSubmittedKeyframe = false
    private var consecutiveBackpressureFrames = 0
    private var frameCounter = 0
    private var bytesCounter = 0
    private var lastHostLatencySumMs: Double = 0
    private var lastHostLatencyCount = 0
    private var lastFPSCheck: CFTimeInterval = CACurrentMediaTime()
    private var lastDecodedFrameTime: CFTimeInterval = CACurrentMediaTime()
    private var hasReceivedAnyFrame = false
    private var lastRendererStatus = "Ready"

    private var decodeFailedObserver: NSObjectProtocol?
    private var becameActiveObserver: NSObjectProtocol?

    private var opusDecoder: NDOpusDecoder?
    private var audioEngine: AVAudioEngine?
    private var audioPlayerNode: AVAudioPlayerNode?
    private var audioChannels = 2
    private var audioSampleRate = 48000
    private var audioSamplesPerFrame = 240
    private var pcmScratch: [Float] = []
    private var pendingAudioBuffers = 0

    private var lastReportedVideoWidth: Int = 0
    private var lastReportedVideoHeight: Int = 0

    struct PipelineHealthSnapshot: Sendable {
        let secondsSinceLastFrame: Double
        let hasReceivedAnyFrame: Bool
        let rendererNeedsFlush: Bool
    }

    var onStatsUpdate: (@Sendable (StreamPerformanceStats) -> Void)?
    var onVideoDimensionsChanged: (@Sendable (Int, Int) -> Void)?
    var onDecoderStallFlush: (@Sendable (String) -> Void)?

    init() {
        displayLayer.videoGravity = .resizeAspect
        displayLayer.backgroundColor = UIColor.black.cgColor
        displayLayer.preventsDisplaySleepDuringVideoPlayback = true

        decodeFailedObserver = NotificationCenter.default.addObserver(
            forName: .AVSampleBufferDisplayLayerFailedToDecode,
            object: displayLayer,
            queue: .main
        ) { [weak self] _ in
            self?.forceFlushAndRequestIDR(reason: "AVSampleBufferDisplayLayer decode error")
        }

        becameActiveObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            let renderer = self.displayLayer.sampleBufferRenderer
            if renderer.requiresFlushToResumeDecoding || renderer.status == .failed {
                self.forceFlushAndRequestIDR(reason: "Foreground resume flush")
            }
        }
    }

    deinit {
        if let obs = decodeFailedObserver {
            NotificationCenter.default.removeObserver(obs)
        }
        if let obs = becameActiveObserver {
            NotificationCenter.default.removeObserver(obs)
        }
    }

    func healthSnapshot() -> PipelineHealthSnapshot {
        renderLock.lock()
        let sinceLast = max(0, CACurrentMediaTime() - lastDecodedFrameTime)
        let gotFrame = hasReceivedAnyFrame
        renderLock.unlock()
        let renderer = displayLayer.sampleBufferRenderer
        let needsFlush = renderer.requiresFlushToResumeDecoding || renderer.status == .failed
        return PipelineHealthSnapshot(
            secondsSinceLastFrame: sinceLast,
            hasReceivedAnyFrame: gotFrame,
            rendererNeedsFlush: needsFlush
        )
    }

    func forceFlushAndRequestIDR(reason: String) {
        renderLock.lock()
        hasSubmittedKeyframe = false
        consecutiveBackpressureFrames = 0
        lastRendererStatus = "Recovering…"
        renderLock.unlock()

        DispatchQueue.main.async { [weak self] in
            self?.displayLayer.sampleBufferRenderer.flush()
        }
        LiRequestIdrFrame()
        onDecoderStallFlush?(reason)
    }

    func resetVideoState() {
        renderLock.lock()
        formatDescription = nil
        vpsData = nil
        spsData = nil
        ppsData = nil
        hasSubmittedKeyframe = false
        consecutiveBackpressureFrames = 0
        frameCounter = 0
        bytesCounter = 0
        hasReceivedAnyFrame = false
        lastDecodedFrameTime = CACurrentMediaTime()
        lastRendererStatus = "Ready"
        renderLock.unlock()

        DispatchQueue.main.async { [weak self] in
            self?.displayLayer.sampleBufferRenderer.flush(removingDisplayedImage: true, completionHandler: nil)
        }
    }

    func handleVideoSetup(videoFormat: Int32, width: Int32, height: Int32) -> Int32 {
        renderLock.lock()
        self.videoFormat = videoFormat
        self.formatDescription = nil
        self.vpsData = nil
        self.spsData = nil
        self.ppsData = nil
        self.hasSubmittedKeyframe = false
        self.frameCounter = 0
        self.bytesCounter = 0
        self.hasReceivedAnyFrame = false
        let now = CACurrentMediaTime()
        self.lastFPSCheck = now
        self.lastDecodedFrameTime = now
        let isHEVC = (videoFormat & Int32(VIDEO_FORMAT_MASK_H265)) != 0
        let codec = isHEVC ? "HEVC (HW)" : "H.264 (HW)"
        let resolution = "\(width)×\(height)"
        let aspect = (width > 0 && height > 0) ? (Double(width) / Double(height)) : (16.0 / 9.0)
        self.lastReportedVideoWidth = Int(width)
        self.lastReportedVideoHeight = Int(height)
        renderLock.unlock()

        if width > 0 && height > 0 {
            onVideoDimensionsChanged?(Int(width), Int(height))
        }

        onStatsUpdate?(StreamPerformanceStats(
            codec: codec,
            resolution: resolution,
            videoAspectRatio: aspect,
            fps: 0,
            bitrateMbps: 0,
            hostLatencyMs: 0,
            networkRttMs: 0,
            networkJitterMs: 0,
            rendererStatus: "Initialized"
        ))
        return 0
    }

    func handleSubmitDecodeUnit(_ duPtr: PDECODE_UNIT?) -> Int32 {
        autoreleasepool {
            handleSubmitDecodeUnitBody(duPtr)
        }
    }

    private func handleSubmitDecodeUnitBody(_ duPtr: PDECODE_UNIT?) -> Int32 {
        guard let du = duPtr?.pointee else { return Int32(DR_OK) }

        renderLock.lock()
        let isHEVC = (videoFormat & Int32(VIDEO_FORMAT_MASK_H265)) != 0
        let isIDR = (du.frameType == Int32(FRAME_TYPE_IDR))
        var rawPicData = Data(capacity: Int(du.fullLength))
        var paramsUpdated = false

        var entryPtr = du.bufferList
        while let entry = entryPtr?.pointee {
            if let rawBuf = entry.data, entry.length > 0 {
                let bytes = Data(bytes: rawBuf, count: Int(entry.length))
                switch entry.bufferType {
                case Int32(BUFFER_TYPE_VPS):
                    vpsData = Self.stripAnnexBStartCode(bytes)
                    paramsUpdated = true
                case Int32(BUFFER_TYPE_SPS):
                    spsData = Self.stripAnnexBStartCode(bytes)
                    paramsUpdated = true
                case Int32(BUFFER_TYPE_PPS):
                    ppsData = Self.stripAnnexBStartCode(bytes)
                    paramsUpdated = true
                default:
                    rawPicData.append(bytes)
                }
            }
            entryPtr = entry.next
        }

        var avccData = Data(capacity: rawPicData.count + 64)
        if !rawPicData.isEmpty {
            Self.appendAnnexBAsAVCC(rawPicData, to: &avccData)
        }

        var dimsChangedTo: (Int, Int)? = nil
        if paramsUpdated || formatDescription == nil {
            if isHEVC, let vps = vpsData, let sps = spsData, let pps = ppsData {
                formatDescription = Self.createHEVCFormatDescription(vps: vps, sps: sps, pps: pps)
            } else if !isHEVC, let sps = spsData, let pps = ppsData {
                formatDescription = Self.createH264FormatDescription(sps: sps, pps: pps)
            }
            if let desc = formatDescription {
                let pres = CMVideoFormatDescriptionGetPresentationDimensions(desc, usePixelAspectRatio: true, useCleanAperture: true)
                let pw = Int(pres.width.rounded())
                let ph = Int(pres.height.rounded())
                if pw > 0 && ph > 0 && (pw != lastReportedVideoWidth || ph != lastReportedVideoHeight) {
                    lastReportedVideoWidth = pw
                    lastReportedVideoHeight = ph
                    dimsChangedTo = (pw, ph)
                }
            }
        }
        if let changed = dimsChangedTo {
            onVideoDimensionsChanged?(changed.0, changed.1)
        }

        guard let fmtDesc = formatDescription, !avccData.isEmpty else {
            renderLock.unlock()
            return isIDR ? Int32(DR_NEED_IDR) : Int32(DR_OK)
        }

        if !isIDR && !hasSubmittedKeyframe {
            renderLock.unlock()
            return Int32(DR_NEED_IDR)
        }
        if isIDR {
            hasSubmittedKeyframe = true
        }

        frameCounter += 1
        bytesCounter += Int(du.fullLength)
        if du.frameHostProcessingLatency > 0 {
            lastHostLatencySumMs += Double(du.frameHostProcessingLatency) / 10.0
            lastHostLatencyCount += 1
        }

        let enqueueResult = enqueueAVCCFrame(avccData, formatDescription: fmtDesc, isIDR: isIDR)
        if !enqueueResult.ok {
            hasSubmittedKeyframe = false
        } else {
            lastDecodedFrameTime = CACurrentMediaTime()
            hasReceivedAnyFrame = true
        }
        lastRendererStatus = enqueueResult.statusText
        let stallFlushReason: String? = enqueueResult.didFlushStall ? enqueueResult.statusText : nil

        let now = CACurrentMediaTime()
        let elapsed = now - lastFPSCheck
        if elapsed >= 1.0 {
            let measuredFPS = Int(round(Double(frameCounter) / elapsed))
            let mbps = (Double(bytesCounter) * 8.0) / (elapsed * 1_000_000.0)
            let avgHostMs = lastHostLatencyCount > 0 ? (lastHostLatencySumMs / Double(lastHostLatencyCount)) : 0
            let codec = isHEVC ? "HEVC (HW)" : "H.264 (HW)"
            let dims = CMVideoFormatDescriptionGetDimensions(fmtDesc)
            let res = "\(dims.width)×\(dims.height)"
            let aspect = (dims.width > 0 && dims.height > 0) ? (Double(dims.width) / Double(dims.height)) : (16.0 / 9.0)
            let statusStr = lastRendererStatus
            var rttVal: UInt32 = 0
            var rttVar: UInt32 = 0
            _ = LiGetEstimatedRttInfo(&rttVal, &rttVar)

            frameCounter = 0
            bytesCounter = 0
            lastHostLatencySumMs = 0
            lastHostLatencyCount = 0
            lastFPSCheck = now
            renderLock.unlock()

            if let stallFlushReason {
                onDecoderStallFlush?(stallFlushReason)
            }
            onStatsUpdate?(StreamPerformanceStats(
                codec: codec,
                resolution: res,
                videoAspectRatio: aspect,
                fps: measuredFPS,
                bitrateMbps: mbps,
                hostLatencyMs: avgHostMs,
                networkRttMs: Int(rttVal),
                networkJitterMs: Int(rttVar),
                rendererStatus: statusStr
            ))
            return enqueueResult.ok ? Int32(DR_OK) : Int32(DR_NEED_IDR)
        }

        renderLock.unlock()
        if let stallFlushReason {
            onDecoderStallFlush?(stallFlushReason)
        }
        return enqueueResult.ok ? Int32(DR_OK) : Int32(DR_NEED_IDR)
    }

    private func enqueueAVCCFrame(
        _ data: Data,
        formatDescription: CMVideoFormatDescription,
        isIDR: Bool
    ) -> (ok: Bool, statusText: String, didFlushStall: Bool) {
        let count = data.count
        var blockBuffer: CMBlockBuffer?
        let status1 = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: count,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: count,
            flags: 0,
            blockBufferOut: &blockBuffer
        )
        guard status1 == kCMBlockBufferNoErr, let block = blockBuffer else {
            return (false, "BlockBuf err \(status1)", false)
        }

        let status2 = data.withUnsafeBytes { rawPtr in
            CMBlockBufferReplaceDataBytes(
                with: rawPtr.baseAddress!,
                blockBuffer: block,
                offsetIntoDestination: 0,
                dataLength: count
            )
        }
        guard status2 == kCMBlockBufferNoErr else {
            return (false, "Copy err \(status2)", false)
        }

        var sampleSize = count
        var sampleBuffer: CMSampleBuffer?
        let status3 = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: block,
            formatDescription: formatDescription,
            sampleCount: 1,
            sampleTimingEntryCount: 0,
            sampleTimingArray: nil,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBuffer
        )
        guard status3 == noErr, let sb = sampleBuffer else {
            return (false, "SampleBuf err \(status3)", false)
        }

        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: true) {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(
                dict,
                Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()
            )
            if !isIDR {
                CFDictionarySetValue(
                    dict,
                    Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque(),
                    Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()
                )
            }
        }

        let renderer = displayLayer.sampleBufferRenderer
        // Critical iOS/iPadOS anti-freeze guard: Control Center, Stage Manager, Slide Over,
        // or momentary VideoToolbox hiccups set `requiresFlushToResumeDecoding = true` while
        // status stays `.rendering` — silently freezing the screen forever unless flushed + IDR.
        if renderer.requiresFlushToResumeDecoding || renderer.status == .failed {
            let errDesc = renderer.error?.localizedDescription ?? "Decoder flush required"
            renderer.flush()
            consecutiveBackpressureFrames = 0
            return (false, "Recovered: \(errDesc)", true)
        }
        if !renderer.isReadyForMoreMediaData {
            consecutiveBackpressureFrames += 1
            if isIDR {
                renderer.flush()
                consecutiveBackpressureFrames = 0
            } else if consecutiveBackpressureFrames >= 2 {
                // Latency-first: never build up stale decode queue on iOS
                renderer.flush()
                consecutiveBackpressureFrames = 0
                return (false, "Flushed backpressure", true)
            }
        } else {
            consecutiveBackpressureFrames = 0
        }
        renderer.enqueue(sb)
        if renderer.status == .failed || renderer.requiresFlushToResumeDecoding {
            let errDesc = renderer.error?.localizedDescription ?? "Enqueue failed"
            renderer.flush()
            consecutiveBackpressureFrames = 0
            return (false, "Failed: \(errDesc)", true)
        }
        return (true, "Rendering", false)
    }

    private static func stripAnnexBStartCode(_ data: Data) -> Data {
        if data.count >= 4 && data[0] == 0 && data[1] == 0 && data[2] == 0 && data[3] == 1 {
            return data.subdata(in: 4..<data.count)
        }
        if data.count >= 3 && data[0] == 0 && data[1] == 0 && data[2] == 1 {
            return data.subdata(in: 3..<data.count)
        }
        return data
    }

    private static func appendAnnexBAsAVCC(_ data: Data, to output: inout Data) {
        let bytes = [UInt8](data)
        let n = bytes.count
        var i = 0
        var naluStart = -1

        func emitNALU(start: Int, end: Int) {
            let length = end - start
            guard length > 0 else { return }
            var bigLen = UInt32(length).bigEndian
            withUnsafeBytes(of: &bigLen) { output.append(contentsOf: $0) }
            output.append(contentsOf: bytes[start..<end])
        }

        while i < n {
            if i + 3 < n && bytes[i] == 0 && bytes[i + 1] == 0 && bytes[i + 2] == 0 && bytes[i + 3] == 1 {
                if naluStart >= 0 { emitNALU(start: naluStart, end: i) }
                i += 4
                naluStart = i
            } else if i + 2 < n && bytes[i] == 0 && bytes[i + 1] == 0 && bytes[i + 2] == 1 {
                if naluStart >= 0 { emitNALU(start: naluStart, end: i) }
                i += 3
                naluStart = i
            } else {
                i += 1
            }
        }
        if naluStart >= 0 && naluStart < n {
            emitNALU(start: naluStart, end: n)
        } else if naluStart == -1 && n > 0 {
            emitNALU(start: 0, end: n)
        }
    }

    private static func createH264FormatDescription(sps: Data, pps: Data) -> CMVideoFormatDescription? {
        var desc: CMVideoFormatDescription?
        let status = sps.withUnsafeBytes { spsPtr in
            pps.withUnsafeBytes { ppsPtr in
                let ptrs: [UnsafePointer<UInt8>] = [
                    spsPtr.bindMemory(to: UInt8.self).baseAddress!,
                    ppsPtr.bindMemory(to: UInt8.self).baseAddress!
                ]
                let sizes: [Int] = [sps.count, pps.count]
                return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: kCFAllocatorDefault,
                    parameterSetCount: 2,
                    parameterSetPointers: ptrs,
                    parameterSetSizes: sizes,
                    nalUnitHeaderLength: 4,
                    formatDescriptionOut: &desc
                )
            }
        }
        return status == noErr ? desc : nil
    }

    private static func createHEVCFormatDescription(vps: Data, sps: Data, pps: Data) -> CMVideoFormatDescription? {
        var desc: CMVideoFormatDescription?
        let status = vps.withUnsafeBytes { vpsPtr in
            sps.withUnsafeBytes { spsPtr in
                pps.withUnsafeBytes { ppsPtr in
                    let ptrs: [UnsafePointer<UInt8>] = [
                        vpsPtr.bindMemory(to: UInt8.self).baseAddress!,
                        spsPtr.bindMemory(to: UInt8.self).baseAddress!,
                        ppsPtr.bindMemory(to: UInt8.self).baseAddress!
                    ]
                    let sizes: [Int] = [vps.count, sps.count, pps.count]
                    return CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                        allocator: kCFAllocatorDefault,
                        parameterSetCount: 3,
                        parameterSetPointers: ptrs,
                        parameterSetSizes: sizes,
                        nalUnitHeaderLength: 4,
                        extensions: nil,
                        formatDescriptionOut: &desc
                    )
                }
            }
        }
        return status == noErr ? desc : nil
    }

    // MARK: - Audio Decode Path (libopus + AVAudioEngine)

    func handleAudioInit(_ opusConfigPtr: POPUS_MULTISTREAM_CONFIGURATION?) -> Int32 {
        guard let cfg = opusConfigPtr?.pointee else { return -1 }

        do {
            let audioSession = AVAudioSession.sharedInstance()
            try audioSession.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try audioSession.setPreferredIOBufferDuration(0.005)
            try audioSession.setActive(true)
        } catch {
            // Continue even if audio session tuning fails
        }

        var mapping = [UInt8](repeating: 0, count: 8)
        withUnsafeBytes(of: cfg.mapping) { src in
            for i in 0..<min(8, src.count) { mapping[i] = src[i] }
        }

        let decoder = mapping.withUnsafeBufferPointer { mapPtr in
            nd_opus_create(
                cfg.sampleRate,
                cfg.channelCount,
                cfg.streams,
                cfg.coupledStreams,
                mapPtr.baseAddress
            )
        }
        guard let decoder else { return -2 }

        let channels = Int(cfg.channelCount)
        let sampleRate = Int(cfg.sampleRate)
        let samplesPerFrame = Int(cfg.samplesPerFrame)

        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        engine.attach(player)
        if let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: Double(sampleRate),
            channels: AVAudioChannelCount(channels),
            interleaved: false
        ) {
            engine.connect(player, to: engine.mainMixerNode, format: format)
            try? engine.start()
            player.play()
        }

        renderLock.lock()
        let mutedNow = self.audioMuted
        self.opusDecoder = decoder
        self.audioEngine = engine
        self.audioPlayerNode = player
        player.volume = mutedNow ? 0.0 : 1.0
        self.audioChannels = channels
        self.audioSampleRate = sampleRate
        self.audioSamplesPerFrame = samplesPerFrame
        self.pcmScratch = [Float](repeating: 0, count: samplesPerFrame * channels * 2)
        renderLock.unlock()

        return 0
    }

    private var audioMuted: Bool = false

    func setAudioMuted(_ muted: Bool) {
        renderLock.lock()
        self.audioMuted = muted
        let player = self.audioPlayerNode
        renderLock.unlock()
        player?.volume = muted ? 0.0 : 1.0
    }

    func handleAudioDecodeAndPlay(_ sampleData: UnsafeMutablePointer<CChar>?, length: Int32) {
        autoreleasepool {
            guard let sampleData, length > 0 else { return }
            renderLock.lock()
            guard let decoder = opusDecoder, let player = audioPlayerNode else {
                renderLock.unlock()
                return
            }
            // Cap queued audio buffers (~20ms) so bursty packets never build audio lag
            if pendingAudioBuffers >= 4 {
                renderLock.unlock()
                return
            }
            let channels = audioChannels
            let sampleRate = audioSampleRate
            let maxFrames = audioSamplesPerFrame
            let decodedFrames: Int32 = pcmScratch.withUnsafeMutableBufferPointer { outPtr in
                sampleData.withMemoryRebound(to: UInt8.self, capacity: Int(length)) { inPtr in
                    nd_opus_decode_float(decoder, inPtr, length, outPtr.baseAddress, Int32(maxFrames))
                }
            }
            guard decodedFrames > 0,
                  let format = AVAudioFormat(
                      commonFormat: .pcmFormatFloat32,
                      sampleRate: Double(sampleRate),
                      channels: AVAudioChannelCount(channels),
                      interleaved: false
                  ),
                  let pcmBuffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(decodedFrames))
            else {
                renderLock.unlock()
                return
            }

            pcmBuffer.frameLength = AVAudioFrameCount(decodedFrames)
            if let chData = pcmBuffer.floatChannelData {
                let frames = Int(decodedFrames)
                for f in 0..<frames {
                    for ch in 0..<channels {
                        chData[ch][f] = pcmScratch[f * channels + ch]
                    }
                }
            }
            pendingAudioBuffers += 1
            renderLock.unlock()
            player.scheduleBuffer(pcmBuffer) { [weak self] in
                guard let self else { return }
                self.renderLock.lock()
                self.pendingAudioBuffers = max(0, self.pendingAudioBuffers - 1)
                self.renderLock.unlock()
            }
        }
    }

    func cleanupAudio() {
        renderLock.lock()
        let dec = opusDecoder
        let eng = audioEngine
        let ply = audioPlayerNode
        opusDecoder = nil
        audioEngine = nil
        audioPlayerNode = nil
        pendingAudioBuffers = 0
        renderLock.unlock()

        ply?.stop()
        eng?.stop()
        if let dec {
            nd_opus_destroy(dec)
        }
    }
}

// MARK: - Stream Session Controller

@MainActor
final class MoonlightStreamSession: ObservableObject {
    enum ConnectionState: Equatable {
        case idle
        case connecting(String)
        case streaming
        case disconnected(String?)
    }

    @Published var state: ConnectionState = .idle
    @Published var streamTitle: String = ""
    @Published var stats = StreamPerformanceStats()
    @Published var targetWidth: Int = 1920
    @Published var targetHeight: Int = 1080
    @Published var actualVideoWidth: Int = 1920
    @Published var actualVideoHeight: Int = 1080
    @Published var targetFPS: Int = 60
    @Published var targetBitrateKbps: Int = 20_000
    @Published var targetCodec: StreamCodecPreference = .auto
    struct PendingQualityDowngrade: Equatable {
        let reason: String
        let width: Int
        let height: Int
        let fps: Int
        let bitrateKbps: Int
        let shortLabel: String
    }

    @Published var inputMode: StreamInputMode = .trackpad
    @Published var isMuted: Bool = false {
        didSet {
            pipeline.setAudioMuted(isMuted)
        }
    }
    @Published var swapCmdToCtrl: Bool = true
    @Published var relativeMouseEnabled: Bool = false
    @Published var showPerformanceHUD: Bool = false
    @Published var autoQualityAdaptEnabled: Bool = true
    private static let autoDowngradeNoPromptKey = "nodedeck.ios.autoDowngradeWithoutAsking"
    @Published var autoDowngradeWithoutAsking: Bool = UserDefaults.standard.bool(forKey: "nodedeck.ios.autoDowngradeWithoutAsking") {
        didSet {
            UserDefaults.standard.set(autoDowngradeWithoutAsking, forKey: Self.autoDowngradeNoPromptKey)
        }
    }
    @Published var pendingQualityDowngrade: PendingQualityDowngrade? = nil
    private var downgradePromptSuppressedUntil: CFTimeInterval = 0
    @Published var adaptiveQualityNotice: String?
    @Published var isPrivacyScreenEnabled: Bool = false
    @Published var isTogglingPrivacyScreen: Bool = false
    @Published var isExtendedSecondaryDisplay: Bool = false
    @Published var secondaryDisplayPlacement: SecondaryDisplayPlacement = .right
    @Published var isUpdatingPlacement: Bool = false
    private var isVirtualDisplaySession: Bool = false
    private var virtualDisplayMode: String = "none"
    private var virtualDisplayRequested: Bool = false
    private var privacyScreenRequested: Bool = false
    private var hasInitiatedFinalTeardown: Bool = false
    private var privacyEnableTask: Task<Void, Never>?
    private var inFlightTeardownTask: Task<Void, Never>?
    private static let clipboardAutoSyncKey = "nodedeck.ios.clipboardAutoSync"
    @Published var clipboardAutoSync: Bool = {
        if UserDefaults.standard.object(forKey: "nodedeck.ios.clipboardAutoSync") == nil {
            return true
        }
        return UserDefaults.standard.bool(forKey: "nodedeck.ios.clipboardAutoSync")
    }() {
        didSet {
            UserDefaults.standard.set(clipboardAutoSync, forKey: Self.clipboardAutoSyncKey)
            updateClipboardAutoSyncTask()
        }
    }
    @Published var clipboardStatusMessage: String?

    private let pipeline = MoonlightMediaPipeline()
    var displayLayer: AVSampleBufferDisplayLayer { pipeline.displayLayer }

    private var activeLaunchSession: SunshineLaunchSession?
    private var currentHostAlias: String = ""
    private var currentAddress: String = ""
    private var currentHTTPPort: Int = 47989
    private var currentHTTPSPort: Int = 47984
    private var currentAppTitle: String = "Desktop"
    private var currentIsMeshTunnel: Bool = false
    private var currentIsRelayRoute: Bool = false
    private var sshHost: String = ""
    private var sshPort: Int = 22
    private var sshUser: String = ""
    private var sshPassword: String = ""
    private var sshPrivateKeyName: String?
    private var sshKeyPassphrase: String = ""
    private var preferredDisplay: String = ""
    private var peerClipboardHost: String = ""
    private var peerClipboardPort: Int = PeerFileClient.defaultPort
    private var peerClipboardToken: String = ""
    private var peerClientToken: String = ""
    @Published var routeLabel: String = "Direct"
    private var launchTask: Task<Void, Never>?
    private var healthWatchdogTask: Task<Void, Never>?
    private var noticeDismissTask: Task<Void, Never>?
    private var clipboardPollTask: Task<Void, Never>?
    private var foregroundObserver: NSObjectProtocol?
    private var streamStartedAt: CFTimeInterval = 0
    private var lastAdaptiveStepAt: CFTimeInterval = 0
    private var lastIdrRecoveryAt: CFTimeInterval = 0
    private var recentStallTimes: [CFTimeInterval] = []
    private var consecutiveHighRttSeconds: Int = 0
    private var consecutiveLowFpsSeconds: Int = 0
    private var consecutiveNoFrameSeconds: Int = 0
    private var isClipboardSyncInFlight = false
    private var lastSyncedChangeCount: Int = -1
    private var lastSyncedHash: String = ""
    private var lastRemoteHash: String = ""
    private var hasInitializedRemoteClipboardBaseline = false
    private var peerClipboardUnavailableUntil: Date = .distantPast
    private var activeGeneration: UInt64 = 0
    private var isStopping = false
    private var hasSentCancelForCurrentSession = false
    private var hasActiveOrLaunchingSession = false

    private var hasPeerClipboardEndpoint: Bool {
        !peerClipboardHost.isEmpty && peerClipboardPort > 0 && !peerClipboardToken.isEmpty
    }

    private var hasSSHClipboardFallback: Bool {
        !sshHost.isEmpty && !sshUser.isEmpty
    }

    var canSyncClipboard: Bool {
        hasPeerClipboardEndpoint || hasSSHClipboardFallback
    }

    var canTogglePrivacyScreen: Bool {
        hasPeerClipboardEndpoint || hasSSHClipboardFallback
    }

    var hasPendingDisplayOrSessionTeardown: Bool {
        guard !hasInitiatedFinalTeardown else { return false }
        return hasActiveOrLaunchingSession
            || activeLaunchSession != nil
            || isPrivacyScreenEnabled
            || privacyScreenRequested
            || isVirtualDisplaySession
            || virtualDisplayRequested
            || inFlightTeardownTask != nil
    }

    init() {
        pipeline.onStatsUpdate = { [weak self] newStats in
            Task { @MainActor in
                guard let self else { return }
                var s = newStats
                s.transportRoute = self.routeLabel
                self.stats = s
            }
        }
        pipeline.onVideoDimensionsChanged = { [weak self] w, h in
            Task { @MainActor in
                guard let self, w > 0, h > 0 else { return }
                self.actualVideoWidth = w
                self.actualVideoHeight = h
            }
        }
        pipeline.onDecoderStallFlush = { [weak self] _ in
            Task { @MainActor in
                guard let self, self.state == .streaming else { return }
                let now = CACurrentMediaTime()
                self.recentStallTimes.append(now)
                self.recentStallTimes.removeAll { now - $0 > 18.0 }
            }
        }
    }

    func showAdaptiveNotice(_ message: String) {
        adaptiveQualityNotice = message
        noticeDismissTask?.cancel()
        noticeDismissTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 4_200_000_000)
            guard !Task.isCancelled else { return }
            self?.adaptiveQualityNotice = nil
        }
    }

    func start(target: ActiveStreamTarget) {
        hasInitiatedFinalTeardown = false
        privacyEnableTask?.cancel()
        privacyEnableTask = nil

        inputMode = target.inputMode
        currentIsMeshTunnel = target.isMeshTunnel
        currentIsRelayRoute = target.isRelayRoute
        autoQualityAdaptEnabled = target.autoAdaptQuality
        routeLabel = target.routeLabel
        sshHost = target.sshHost
        sshPort = target.sshPort
        sshUser = target.sshUser
        sshPassword = target.sshPassword
        sshPrivateKeyName = target.privateKeyName
        sshKeyPassphrase = target.privateKeyPassphrase ?? ""
        preferredDisplay = target.preferredDisplay ?? ""
        peerClipboardHost = target.peerClipboardHost ?? ""
        peerClipboardPort = target.peerClipboardPort
        peerClipboardToken = target.peerClipboardToken
        peerClientToken = target.peerClientToken
        isPrivacyScreenEnabled = false
        privacyScreenRequested = false
        isVirtualDisplaySession = target.enableVirtualDisplay
        virtualDisplayRequested = target.enableVirtualDisplay
        virtualDisplayMode = target.virtualDisplayMode
        isExtendedSecondaryDisplay = target.enableVirtualDisplay && target.virtualDisplayMode == "extend"
        secondaryDisplayPlacement = target.virtualDisplayPlacement
        hasInitializedRemoteClipboardBaseline = false
        lastSyncedHash = ""
        lastRemoteHash = ""
        peerClipboardUnavailableUntil = .distantPast
        lastSyncedChangeCount = UIPasteboard.general.changeCount

        currentHTTPSPort = target.host.httpsPort > 0 ? target.host.httpsPort : max(1, target.httpPort - 5)

        start(
            hostAlias: target.host.alias,
            address: target.address,
            httpPort: target.httpPort,
            preferredAppTitle: target.appTitle,
            width: target.width,
            height: target.height,
            fps: target.fps,
            bitrateKbps: target.bitrateKbps,
            codec: target.codec
        )

        if let notice = target.initialAdaptNotice, !notice.isEmpty {
            showAdaptiveNotice(notice)
        }

        if target.enablePrivacyScreen && canTogglePrivacyScreen {
            privacyScreenRequested = true
            let enableGen = activeGeneration
            privacyEnableTask = Task { [weak self] in
                guard let self,
                      !Task.isCancelled,
                      LimelightLifecycle.shared.isCurrent(generation: enableGen),
                      !self.hasInitiatedFinalTeardown
                else { return }
                await self.setPrivacyScreen(enabled: true)
            }
        }
        updateClipboardAutoSyncTask()
    }

    func updateSecondaryDisplayPlacement(_ newPlacement: SecondaryDisplayPlacement) {
        guard isVirtualDisplaySession, !peerClipboardHost.isEmpty, !peerClipboardToken.isEmpty, !isUpdatingPlacement else { return }
        isUpdatingPlacement = true
        let h = peerClipboardHost
        let p = peerClipboardPort
        let t = peerClipboardToken
        let ct = peerClientToken
        let w = targetWidth
        let hh = targetHeight
        let f = targetFPS
        Task { [weak self] in
            guard let self else { return }
            defer { self.isUpdatingPlacement = false }
            do {
                let st = try await PeerFileClient.shared.setVirtualDisplay(
                    host: h,
                    port: p,
                    token: t,
                    clientToken: ct,
                    enabled: true,
                    width: w,
                    height: hh,
                    fps: f,
                    hiDPI: UIScreen.main.scale >= 1.5,
                    mode: "extend",
                    placement: newPlacement.rawValue
                )
                if st.ok {
                    self.secondaryDisplayPlacement = newPlacement
                    self.showAdaptiveNotice(L("Secondary display moved to \(newPlacement.label)", "无线副屏已移至主屏\(newPlacement.label)"))
                }
            } catch {
                self.showAdaptiveNotice(L("Failed to move display: \(error.localizedDescription)", "调整副屏方位失败"))
            }
        }
    }

    func start(
        hostAlias: String,
        address: String,
        httpPort: Int,
        preferredAppTitle: String,
        width: Int,
        height: Int,
        fps: Int,
        bitrateKbps: Int,
        codec: StreamCodecPreference
    ) {
        stop(quitRemoteApp: false, isInternalRestart: true)
        let myGen = LimelightLifecycle.shared.nextGeneration()
        activeGeneration = myGen
        isStopping = false
        hasSentCancelForCurrentSession = false
        hasActiveOrLaunchingSession = true

        currentHostAlias = hostAlias
        currentAddress = address
        currentHTTPPort = httpPort
        if currentHTTPSPort <= 0 {
            currentHTTPSPort = max(1, httpPort - 5)
        }
        currentAppTitle = preferredAppTitle
        targetWidth = width
        targetHeight = height
        actualVideoWidth = width
        actualVideoHeight = height
        targetFPS = fps
        targetBitrateKbps = bitrateKbps
        targetCodec = codec

        let now = CACurrentMediaTime()
        streamStartedAt = now
        lastAdaptiveStepAt = now
        lastIdrRecoveryAt = 0
        recentStallTimes.removeAll()
        consecutiveHighRttSeconds = 0
        consecutiveLowFpsSeconds = 0
        consecutiveNoFrameSeconds = 0

        streamTitle = "\(hostAlias) · \(preferredAppTitle)"
        stats = StreamPerformanceStats(
            codec: "Connecting…",
            resolution: "\(width)×\(height)",
            videoAspectRatio: Double(width) / Double(max(1, height)),
            fps: 0,
            rendererStatus: "Negotiating"
        )
        state = .connecting(L("Negotiating with Sunshine (\(address):\(httpPort))…", "正在与 Sunshine (\(address):\(httpPort)) 协商…"))

        launchTask = Task { [weak self] in
            guard let self else { return }
            await LimelightLifecycle.shared.stopConnection()
            guard !Task.isCancelled, LimelightLifecycle.shared.isCurrent(generation: myGen) else { return }

            do {
                let launched = try await SunshineClient.shared.launchStream(
                    address: address,
                    httpPort: httpPort,
                    preferredAppTitle: preferredAppTitle,
                    width: width,
                    height: height,
                    fps: fps
                )
                guard !Task.isCancelled, LimelightLifecycle.shared.isCurrent(generation: myGen) else { return }

                self.activeLaunchSession = launched
                self.streamTitle = "\(hostAlias) · \(launched.appTitle)"
                self.state = .connecting(L("Starting Moonlight stream (\(width)×\(height) @ \(fps)Hz)…", "正在启动硬件串流 (\(width)×\(height) @ \(fps)Hz)…"))

                let started = try await self.startLimelightConnection(
                    generation: myGen,
                    session: launched,
                    width: width,
                    height: height,
                    fps: fps,
                    bitrateKbps: bitrateKbps,
                    codec: codec
                )
                guard started, !Task.isCancelled, LimelightLifecycle.shared.isCurrent(generation: myGen) else { return }
                self.startHealthWatchdog(generation: myGen)
            } catch {
                guard !Task.isCancelled, LimelightLifecycle.shared.isCurrent(generation: myGen) else { return }
                let msg = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                // Immediately tear down Sunshine session, privacy screen, and virtual display on launch failure
                // without waiting for the user to tap Close.
                self.triggerImmediateErrorTeardown(shouldCancelRemote: true)
                self.state = .disconnected(msg)
            }
        }
    }

    /// Independent 1-second watchdog that recovers frozen AVSampleBufferDisplayLayer frames
    /// and automatically steps down resolution/FPS/bitrate under congestion (latency-first).
    private func startHealthWatchdog(generation: UInt64) {
        healthWatchdogTask?.cancel()
        healthWatchdogTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                if Task.isCancelled { break }
                guard let self, LimelightLifecycle.shared.isCurrent(generation: generation) else { break }
                guard self.state == .streaming else { continue }

                let now = CACurrentMediaTime()
                let health = self.pipeline.healthSnapshot()

                var rttVal: UInt32 = 0
                var rttVar: UInt32 = 0
                _ = LiGetEstimatedRttInfo(&rttVal, &rttVar)
                if rttVal > 0 {
                    self.stats.networkRttMs = Int(rttVal)
                    self.stats.networkJitterMs = Int(rttVar)
                }

                // 1. Immediate decoder freeze recovery (flushes AVSampleBufferDisplayLayer + requests IDR)
                if health.rendererNeedsFlush {
                    if now - self.lastIdrRecoveryAt >= 1.5 {
                        self.lastIdrRecoveryAt = now
                        self.pipeline.forceFlushAndRequestIDR(reason: "Renderer flush required")
                        self.stats.rendererStatus = "Recovering IDR…"
                    }
                    self.consecutiveNoFrameSeconds += 1
                } else if health.secondsSinceLastFrame >= 2.2 {
                    // Distinguish genuine stall/freeze from a static idle desktop:
                    // - No initial frame decoded yet
                    // - Elevated RTT (>= 80ms) or relay route
                    // - Extended silence >= 4.5s (trigger a gentle IDR refresh, only count as congestion stall if RTT/relay)
                    let likelyCongested = !health.hasReceivedAnyFrame || rttVal >= 80 || self.currentIsRelayRoute
                    if likelyCongested || health.secondsSinceLastFrame >= 4.5 {
                        if now - self.lastIdrRecoveryAt >= 2.5 {
                            self.lastIdrRecoveryAt = now
                            self.pipeline.forceFlushAndRequestIDR(reason: "Stall recovery")
                            self.stats.rendererStatus = "Recovering IDR…"
                        }
                    }
                    if likelyCongested {
                        self.consecutiveNoFrameSeconds += 1
                    } else {
                        self.consecutiveNoFrameSeconds = 0
                    }
                } else {
                    self.consecutiveNoFrameSeconds = 0
                }

                // 2. Latency-first automatic quality step-down under sustained congestion/stalls
                guard self.autoQualityAdaptEnabled else { continue }
                guard now - self.streamStartedAt >= 6.0, now - self.lastAdaptiveStepAt >= 15.0 else { continue }

                self.recentStallTimes.removeAll { now - $0 > 18.0 }

                let highRtt = rttVal >= 115 || (rttVal >= 85 && rttVar >= 35)
                self.consecutiveHighRttSeconds = highRtt ? (self.consecutiveHighRttSeconds + 1) : 0

                let activeLoadMbps = max(0.7, Double(self.targetBitrateKbps) / 1000.0 * 0.25)
                let lowFpsUnderLoad = health.hasReceivedAnyFrame
                    && self.stats.fps > 0
                    && self.stats.fps < max(12, self.targetFPS * 45 / 100)
                    && self.stats.bitrateMbps >= activeLoadMbps
                self.consecutiveLowFpsSeconds = lowFpsUnderLoad ? (self.consecutiveLowFpsSeconds + 1) : 0

                let downgradeReason: String? = {
                    if self.recentStallTimes.count >= 2 || self.consecutiveNoFrameSeconds >= 5 {
                        return L("frame stall", "画面卡顿")
                    }
                    if self.consecutiveHighRttSeconds >= 4 {
                        return L("RTT \(rttVal)ms", "高延迟 \(rttVal)ms")
                    }
                    if self.consecutiveLowFpsSeconds >= 4 {
                        return L("\(self.stats.fps) FPS drop", "帧率骤降")
                    }
                    return nil
                }()

                if let reason = downgradeReason,
                   let next = StreamQualityMath.nextLowerLatencyStep(
                       width: self.targetWidth,
                       height: self.targetHeight,
                       fps: self.targetFPS,
                       bitrateKbps: self.targetBitrateKbps
                   ) {
                    self.lastAdaptiveStepAt = now
                    self.recentStallTimes.removeAll()
                    self.consecutiveHighRttSeconds = 0
                    self.consecutiveLowFpsSeconds = 0
                    self.consecutiveNoFrameSeconds = 0

                    if self.autoDowngradeWithoutAsking {
                        self.showAdaptiveNotice(
                            L(
                                "Latency-first (\(reason)): adapted to \(next.shortLabel)",
                                "延迟优先（\(reason)）：自动降画质为 \(next.shortLabel)"
                            )
                        )
                        self.start(
                            hostAlias: self.currentHostAlias,
                            address: self.currentAddress,
                            httpPort: self.currentHTTPPort,
                            preferredAppTitle: self.currentAppTitle,
                            width: next.width,
                            height: next.height,
                            fps: next.fps,
                            bitrateKbps: next.bitrateKbps,
                            codec: self.targetCodec
                        )
                        break
                    } else if now >= self.downgradePromptSuppressedUntil && self.pendingQualityDowngrade == nil {
                        self.pendingQualityDowngrade = PendingQualityDowngrade(
                            reason: reason,
                            width: next.width,
                            height: next.height,
                            fps: next.fps,
                            bitrateKbps: next.bitrateKbps,
                            shortLabel: next.shortLabel
                        )
                    }
                }
            }
        }
    }

    func acceptPendingDowngrade(alwaysAuto: Bool = false) {
        guard let pending = pendingQualityDowngrade else { return }
        pendingQualityDowngrade = nil
        if alwaysAuto {
            autoDowngradeWithoutAsking = true
        }
        showAdaptiveNotice(
            L(
                "Adapted to \(pending.shortLabel)",
                "已降级画质为 \(pending.shortLabel)"
            )
        )
        start(
            hostAlias: currentHostAlias,
            address: currentAddress,
            httpPort: currentHTTPPort,
            preferredAppTitle: currentAppTitle,
            width: pending.width,
            height: pending.height,
            fps: pending.fps,
            bitrateKbps: pending.bitrateKbps,
            codec: targetCodec
        )
    }

    func declinePendingDowngrade() {
        pendingQualityDowngrade = nil
        downgradePromptSuppressedUntil = CACurrentMediaTime() + 90.0
    }

    func reconnect() {
        guard !currentAddress.isEmpty else { return }
        hasInitiatedFinalTeardown = false
        start(
            hostAlias: currentHostAlias,
            address: currentAddress,
            httpPort: currentHTTPPort,
            preferredAppTitle: currentAppTitle,
            width: targetWidth,
            height: targetHeight,
            fps: targetFPS,
            bitrateKbps: targetBitrateKbps,
            codec: targetCodec
        )
    }

    func switchResolution(_ preset: StreamResolutionPreset) {
        let d = preset.dimensions
        let bitrate = StreamQualityMath.recommendedBitrateKbps(width: d.width, height: d.height, fps: targetFPS)
        start(
            hostAlias: currentHostAlias,
            address: currentAddress,
            httpPort: currentHTTPPort,
            preferredAppTitle: currentAppTitle,
            width: d.width,
            height: d.height,
            fps: targetFPS,
            bitrateKbps: bitrate,
            codec: targetCodec
        )
    }

    func switchRefreshRate(_ rate: StreamRefreshRate) {
        let bitrate = StreamQualityMath.recommendedBitrateKbps(width: targetWidth, height: targetHeight, fps: rate.fps)
        start(
            hostAlias: currentHostAlias,
            address: currentAddress,
            httpPort: currentHTTPPort,
            preferredAppTitle: currentAppTitle,
            width: targetWidth,
            height: targetHeight,
            fps: rate.fps,
            bitrateKbps: bitrate,
            codec: targetCodec
        )
    }

    private final class BackgroundTaskGuard: @unchecked Sendable {
        private let lock = NSLock()
        private var id: UIBackgroundTaskIdentifier = .invalid

        @MainActor
        func begin(name: String) {
            let taskId = UIApplication.shared.beginBackgroundTask(withName: name) { [weak self] in
                self?.end()
            }
            lock.withLock { self.id = taskId }
        }

        func end() {
            let toEnd: UIBackgroundTaskIdentifier = lock.withLock {
                let current = self.id
                self.id = .invalid
                return current
            }
            guard toEnd != .invalid else { return }
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    UIApplication.shared.endBackgroundTask(toEnd)
                }
            } else {
                DispatchQueue.main.async {
                    UIApplication.shared.endBackgroundTask(toEnd)
                }
            }
        }
    }

    private struct TeardownPlan: Sendable {
        let stopLimelight: Bool
        let shouldCancelRemote: Bool
        let cancelAddress: String
        let cancelHttpsPort: Int
        let restorePrivacy: Bool
        let restoreVirtual: Bool
        let canPeer: Bool
        let canSSH: Bool
        let peerHost: String
        let peerPort: Int
        let peerToken: String
        let peerClientToken: String
        let sshHost: String
        let sshPort: Int
        let sshUser: String
        let sshPassword: String
        let sshPrivateKeyName: String?
        let sshKeyPassphrase: String
        let afterRestore: (@Sendable () async -> Void)?
    }

    /// Executes the entire teardown chain inside a SINGLE `NodeDeckStreamTeardown` UIApplication background task
    /// in strict sequential order:
    /// 1. `LiStopConnection()`
    /// 2. `SunshineClient.shared.cancelSession(...)` (if active/launching)
    /// 3. `PeerFileClient.shared.setPrivacyScreen(..., enabled: false)` (if `restorePrivacy`)
    /// 4. `PeerFileClient.shared.setVirtualDisplay(..., enabled: false)` (with 1 retry on failure, if `restoreVirtual`)
    /// 5. `afterRestore?()` (e.g. `store.revokeEphemeralHostAuthAsync` — guaranteed to run LAST)
    /// 6. End background task.
    @discardableResult
    private func enqueueBackgroundSafeTeardown(plan: TeardownPlan) -> Task<Void, Never> {
        let previousTask = inFlightTeardownTask
        let bgGuard = BackgroundTaskGuard()
        bgGuard.begin(name: "NodeDeckStreamTeardown")

        let task = Task.detached(priority: .userInitiated) {
            defer { bgGuard.end() }

            if let previousTask {
                await previousTask.value
            }

            if plan.stopLimelight {
                await LimelightLifecycle.shared.stopConnection()
            }

            if plan.shouldCancelRemote && !plan.cancelAddress.isEmpty && plan.cancelHttpsPort > 0 {
                await SunshineClient.shared.cancelSession(
                    address: plan.cancelAddress,
                    httpsPort: plan.cancelHttpsPort
                )
            }

            if plan.restorePrivacy {
                if plan.canPeer {
                    _ = try? await PeerFileClient.shared.setPrivacyScreen(
                        host: plan.peerHost,
                        port: plan.peerPort,
                        token: plan.peerToken,
                        clientToken: plan.peerClientToken,
                        enabled: false
                    )
                } else if plan.canSSH {
                    _ = await SSHClient.shared.setPrivacyScreen(
                        enabled: false,
                        host: plan.sshHost,
                        port: plan.sshPort,
                        username: plan.sshUser,
                        password: plan.sshPassword,
                        privateKeyName: plan.sshPrivateKeyName,
                        keyPassphrase: plan.sshKeyPassphrase
                    )
                }
            }

            if plan.restoreVirtual && plan.canPeer {
                var disabled = false
                do {
                    let st = try await PeerFileClient.shared.setVirtualDisplay(
                        host: plan.peerHost,
                        port: plan.peerPort,
                        token: plan.peerToken,
                        clientToken: plan.peerClientToken,
                        enabled: false,
                        timeout: 8.0
                    )
                    disabled = st.ok || !st.virtualDisplayActive
                } catch {
                    disabled = false
                }
                if !disabled {
                    try? await Task.sleep(nanoseconds: 450_000_000)
                    _ = try? await PeerFileClient.shared.setVirtualDisplay(
                        host: plan.peerHost,
                        port: plan.peerPort,
                        token: plan.peerToken,
                        clientToken: plan.peerClientToken,
                        enabled: false,
                        timeout: 8.0
                    )
                }
            }

            if let afterRestore = plan.afterRestore {
                await afterRestore()
            }
        }

        inFlightTeardownTask = task
        Task { @MainActor [weak self] in
            await task.value
            if self?.inFlightTeardownTask == task {
                self?.inFlightTeardownTask = nil
            }
        }
        return task
    }

    private func triggerImmediateErrorTeardown(shouldCancelRemote: Bool) {
        privacyEnableTask?.cancel()
        privacyEnableTask = nil
        healthWatchdogTask?.cancel()
        healthWatchdogTask = nil
        clipboardPollTask?.cancel()
        clipboardPollTask = nil
        if let obs = foregroundObserver {
            NotificationCenter.default.removeObserver(obs)
            foregroundObserver = nil
        }

        let restorePrivacy = isPrivacyScreenEnabled || privacyScreenRequested
        let restoreVirtual = isVirtualDisplaySession || virtualDisplayRequested
        isPrivacyScreenEnabled = false
        privacyScreenRequested = false
        isVirtualDisplaySession = false
        virtualDisplayRequested = false
        isExtendedSecondaryDisplay = false

        let launched = activeLaunchSession
        activeLaunchSession = nil
        let hadSession = hasActiveOrLaunchingSession || launched != nil
        hasActiveOrLaunchingSession = false

        let willCancel = shouldCancelRemote && hadSession && !hasSentCancelForCurrentSession
        let cancelAddr = launched?.address ?? currentAddress
        let cancelHttpsPort = launched?.httpsPort ?? (currentHTTPSPort > 0 ? currentHTTPSPort : max(1, currentHTTPPort - 5))
        if willCancel && !cancelAddr.isEmpty && cancelHttpsPort > 0 {
            hasSentCancelForCurrentSession = true
        }

        if !willCancel && !restorePrivacy && !restoreVirtual && inFlightTeardownTask != nil {
            pipeline.cleanupAudio()
            pipeline.resetVideoState()
            return
        }

        let plan = TeardownPlan(
            stopLimelight: true,
            shouldCancelRemote: willCancel,
            cancelAddress: cancelAddr,
            cancelHttpsPort: cancelHttpsPort,
            restorePrivacy: restorePrivacy,
            restoreVirtual: restoreVirtual,
            canPeer: hasPeerClipboardEndpoint,
            canSSH: hasSSHClipboardFallback,
            peerHost: peerClipboardHost,
            peerPort: peerClipboardPort,
            peerToken: peerClipboardToken,
            peerClientToken: peerClientToken,
            sshHost: sshHost,
            sshPort: sshPort,
            sshUser: sshUser,
            sshPassword: sshPassword,
            sshPrivateKeyName: sshPrivateKeyName,
            sshKeyPassphrase: sshKeyPassphrase,
            afterRestore: nil
        )
        _ = enqueueBackgroundSafeTeardown(plan: plan)
        pipeline.cleanupAudio()
        pipeline.resetVideoState()
    }

    func stopAndWait(quitRemoteApp: Bool = true, afterRestore: (@Sendable () async -> Void)? = nil) async {
        stop(quitRemoteApp: quitRemoteApp, isInternalRestart: false, afterRestore: afterRestore)
        if let task = inFlightTeardownTask {
            await task.value
        }
    }

    func stop(quitRemoteApp: Bool = true, isInternalRestart: Bool = false, afterRestore: (@Sendable () async -> Void)? = nil) {
        if !isInternalRestart {
            guard !hasInitiatedFinalTeardown else { return }
            hasInitiatedFinalTeardown = true
        }
        guard !isStopping else { return }
        isStopping = true
        defer { isStopping = false }

        pendingQualityDowngrade = nil
        _ = LimelightLifecycle.shared.nextGeneration()
        LimelightLifecycle.shared.interruptAndDisableInput()
        launchTask?.cancel()
        launchTask = nil
        healthWatchdogTask?.cancel()
        healthWatchdogTask = nil
        privacyEnableTask?.cancel()
        privacyEnableTask = nil
        if !isInternalRestart {
            clipboardPollTask?.cancel()
            clipboardPollTask = nil
            if let obs = foregroundObserver {
                NotificationCenter.default.removeObserver(obs)
                foregroundObserver = nil
            }
        }

        // P0-1: NEVER tear down remote virtual display or privacy screen during internal restarts
        // (start(target:) -> start(hostAlias:...), switchResolution, switchRefreshRate, reconnect, acceptPendingDowngrade).
        let restorePrivacy = !isInternalRestart && (isPrivacyScreenEnabled || privacyScreenRequested)
        let restoreVirtual = !isInternalRestart && (isVirtualDisplaySession || virtualDisplayRequested)
        if !isInternalRestart {
            isPrivacyScreenEnabled = false
            privacyScreenRequested = false
            isVirtualDisplaySession = false
            virtualDisplayRequested = false
            isExtendedSecondaryDisplay = false
            virtualDisplayMode = "none"
        }

        let launched = activeLaunchSession
        activeLaunchSession = nil
        let hadSession = hasActiveOrLaunchingSession || launched != nil
        hasActiveOrLaunchingSession = false

        ActiveMoonlightBridge.shared.lock.withLock {
            if ActiveMoonlightBridge.shared.session === self {
                ActiveMoonlightBridge.shared.session = nil
                ActiveMoonlightBridge.shared.pipeline = nil
            }
        }

        let shouldCancelRemote = quitRemoteApp && !isInternalRestart && hadSession && !hasSentCancelForCurrentSession
        let cancelAddr = launched?.address ?? currentAddress
        let cancelHttpsPort = launched?.httpsPort ?? (currentHTTPSPort > 0 ? currentHTTPSPort : max(1, currentHTTPPort - 5))
        if shouldCancelRemote && !cancelAddr.isEmpty && cancelHttpsPort > 0 {
            hasSentCancelForCurrentSession = true
        }

        if isInternalRestart {
            Task.detached(priority: .userInitiated) {
                await LimelightLifecycle.shared.stopConnection()
            }
        } else {
            let plan = TeardownPlan(
                stopLimelight: true,
                shouldCancelRemote: shouldCancelRemote,
                cancelAddress: cancelAddr,
                cancelHttpsPort: cancelHttpsPort,
                restorePrivacy: restorePrivacy,
                restoreVirtual: restoreVirtual,
                canPeer: hasPeerClipboardEndpoint,
                canSSH: hasSSHClipboardFallback,
                peerHost: peerClipboardHost,
                peerPort: peerClipboardPort,
                peerToken: peerClipboardToken,
                peerClientToken: peerClientToken,
                sshHost: sshHost,
                sshPort: sshPort,
                sshUser: sshUser,
                sshPassword: sshPassword,
                sshPrivateKeyName: sshPrivateKeyName,
                sshKeyPassphrase: sshKeyPassphrase,
                afterRestore: afterRestore
            )
            _ = enqueueBackgroundSafeTeardown(plan: plan)
        }

        pipeline.cleanupAudio()
        pipeline.resetVideoState()
        state = .disconnected(nil)
    }

    func handleStageFailed(stageName: String, errorCode: Int32) {
        let gen = activeGeneration
        guard LimelightLifecycle.shared.isCurrent(generation: gen) else { return }
        LimelightLifecycle.shared.setInputAllowed(false)
        triggerImmediateErrorTeardown(shouldCancelRemote: true)
        state = .disconnected("\(stageName) failed (\(errorCode))")
    }

    func handleRemoteTermination(errorCode: Int32) {
        let gen = activeGeneration
        guard LimelightLifecycle.shared.isCurrent(generation: gen) else { return }
        LimelightLifecycle.shared.setInputAllowed(false)
        let msg: String
        switch errorCode {
        case 0:
            msg = L(
                "Remote session ended by host (another device may have taken over the session, or the remote host stopped/restarted).",
                "远程桌面会话已被远端结束（可能被其他设备接管连接，或远端桌面服务已停止/重启）。"
            )
        case -1:
            msg = L(
                "Lost control connection to host (network drop, mesh reconnect, or session taken over by another device).",
                "与远端主机的控制通道已断开（可能是网络波动、组网重连，或会话被其他设备抢占）。"
            )
        case -100:
            msg = L(
                "No video traffic received (UDP 47998 blocked or severe packet loss, error -100).",
                "未收到远端视频流数据（UDP 47998 可能被防火墙拦截或丢包严重，错误码 -100）。"
            )
        case -101:
            msg = L(
                "No decodable video frame received (relay congestion or remote display/encoder issue, error -101). Try lowering resolution or FPS.",
                "未能解出完整视频帧（中继拥塞或远端无可用显示器/编码器异常，错误码 -101）。建议降低分辨率或帧率后重试。"
            )
        case -102:
            msg = L(
                "Host unexpectedly terminated the stream right after start (encoder error, no display, or preempted, error -102).",
                "远端主机在建立画面后意外中止了串流（编码器异常、无可用屏幕或会话被抢占，错误码 -102）。"
            )
        case -103:
            msg = L(
                "Stream stopped because the host is displaying DRM-protected content (error -103).",
                "远端正在播放受 DRM 版权保护的内容，系统禁止捕获该画面（错误码 -103）。"
            )
        case -104:
            msg = L(
                "Remote host failed to convert video frame format (try changing encoder or disabling HDR, error -104).",
                "远端视频帧格式/色彩空间转换失败（建议在远端切换编码器或关闭 HDR，错误码 -104）。"
            )
        default:
            msg = L(
                "Remote desktop connection terminated unexpectedly (error \(errorCode)). Check network or host status and reconnect.",
                "远程桌面连接意外中断（错误码 \(errorCode)），请检查网络或远端主机状态后重连。"
            )
        }
        state = .disconnected(msg)
        if errorCode == 0 {
            // Host intentionally closed or another device took over (preempted) — do not cancel replacement session
            // or immediately tear down another controller's display.
            privacyEnableTask?.cancel()
            privacyEnableTask = nil
            healthWatchdogTask?.cancel()
            healthWatchdogTask = nil
            hasSentCancelForCurrentSession = true
            activeLaunchSession = nil
            hasActiveOrLaunchingSession = false
            Task.detached(priority: .userInitiated) {
                await LimelightLifecycle.shared.stopConnection()
            }
        } else {
            // Not preempted: immediately tear down Limelight, Sunshine session (when not ambiguous -1 control drop),
            // privacy screen, and virtual display without waiting for the user to tap Close.
            triggerImmediateErrorTeardown(shouldCancelRemote: errorCode != -1)
        }
    }

    func sendCtrlAltDel() {
        let mods = Int8(MODIFIER_CTRL | MODIFIER_ALT)
        LimelightLifecycle.shared.sendInput {
            LiSendKeyboardEvent(0x2E, Int8(KEY_ACTION_DOWN), mods)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            LimelightLifecycle.shared.sendInput {
                LiSendKeyboardEvent(0x2E, Int8(KEY_ACTION_UP), mods)
            }
        }
    }

    // MARK: - Privacy Screen & Bidirectional Clipboard Sync

    func togglePrivacyScreen() {
        Task { await setPrivacyScreen(enabled: !isPrivacyScreenEnabled) }
    }

    func setPrivacyScreen(enabled: Bool) async {
        guard canTogglePrivacyScreen, !isTogglingPrivacyScreen else { return }
        if enabled && hasInitiatedFinalTeardown { return }
        isTogglingPrivacyScreen = true
        defer { isTogglingPrivacyScreen = false }

        if enabled {
            privacyScreenRequested = true
        }

        if hasPeerClipboardEndpoint {
            do {
                let st = try await PeerFileClient.shared.setPrivacyScreen(
                    host: peerClipboardHost,
                    port: peerClipboardPort,
                    token: peerClipboardToken,
                    clientToken: peerClientToken,
                    enabled: enabled
                )
                if enabled && hasInitiatedFinalTeardown { return }
                isPrivacyScreenEnabled = st.privacyActive
                if !enabled && !st.privacyActive {
                    privacyScreenRequested = false
                }
                if !st.message.isEmpty {
                    showAdaptiveNotice(st.message)
                }
                return
            } catch {
                if enabled && hasInitiatedFinalTeardown { return }
                showAdaptiveNotice(L("Privacy control failed: \(error.localizedDescription)", "隐私屏控制失败：\(error.localizedDescription)"))
            }
        }

        guard hasSSHClipboardFallback, !(enabled && hasInitiatedFinalTeardown) else { return }
        let ok = await SSHClient.shared.setPrivacyScreen(
            enabled: enabled,
            host: sshHost,
            port: sshPort,
            username: sshUser,
            password: sshPassword,
            privateKeyName: sshPrivateKeyName,
            keyPassphrase: sshKeyPassphrase
        )
        if enabled && hasInitiatedFinalTeardown { return }
        if ok {
            isPrivacyScreenEnabled = enabled
            if !enabled {
                privacyScreenRequested = false
            }
            showAdaptiveNotice(enabled ? L("Privacy Screen On", "隐私屏已开启") : L("Privacy Screen Off", "隐私屏已关闭"))
        }
    }

    private func shouldTryPeerClipboard() -> Bool {
        hasPeerClipboardEndpoint && Date() >= peerClipboardUnavailableUntil
    }

    private func pushClipboardText(_ text: String) async throws -> String {
        if shouldTryPeerClipboard() {
            do {
                return try await PeerFileClient.shared.setClipboard(
                    host: peerClipboardHost,
                    port: peerClipboardPort,
                    token: peerClipboardToken,
                    clientToken: peerClientToken,
                    text: text
                )
            } catch {
                peerClipboardUnavailableUntil = Date().addingTimeInterval(30)
                if !hasSSHClipboardFallback {
                    throw error
                }
            }
        }
        guard hasSSHClipboardFallback else {
            throw PeerFileError.serverError("Peer clipboard unavailable")
        }
        try await SSHClient.shared.pushClipboard(
            text: text,
            host: sshHost,
            port: sshPort,
            username: sshUser,
            password: sshPassword,
            privateKeyName: sshPrivateKeyName,
            keyPassphrase: sshKeyPassphrase,
            preferredDisplay: preferredDisplay
        )
        return PeerFileClient.clipboardHash(text)
    }

    private func pullClipboardText(sinceHash: String?) async throws -> PeerClipboardSnapshot {
        if shouldTryPeerClipboard() {
            do {
                return try await PeerFileClient.shared.getClipboard(
                    host: peerClipboardHost,
                    port: peerClipboardPort,
                    token: peerClipboardToken,
                    clientToken: peerClientToken,
                    sinceHash: sinceHash
                )
            } catch {
                peerClipboardUnavailableUntil = Date().addingTimeInterval(30)
                if !hasSSHClipboardFallback {
                    throw error
                }
            }
        }
        guard hasSSHClipboardFallback else {
            throw PeerFileError.serverError("Peer clipboard unavailable")
        }
        let remoteText = try await SSHClient.shared.pullClipboard(
            host: sshHost,
            port: sshPort,
            username: sshUser,
            password: sshPassword,
            privateKeyName: sshPrivateKeyName,
            keyPassphrase: sshKeyPassphrase,
            preferredDisplay: preferredDisplay
        )
        guard !remoteText.isEmpty else {
            return PeerClipboardSnapshot(changed: false, text: "", hash: "", empty: true)
        }
        let hash = PeerFileClient.clipboardHash(remoteText)
        if let since = sinceHash, !since.isEmpty, since == hash {
            return PeerClipboardSnapshot(changed: false, text: nil, hash: hash, empty: false)
        }
        return PeerClipboardSnapshot(changed: true, text: remoteText, hash: hash, empty: false)
    }

    private func syncLocalClipboardIfChanged(forceIfUnsynced: Bool = false) async {
        guard state == .streaming, clipboardAutoSync, !isClipboardSyncInFlight else { return }
        let count = UIPasteboard.general.changeCount
        guard forceIfUnsynced || count != lastSyncedChangeCount else { return }
        lastSyncedChangeCount = count
        guard let txt = UIPasteboard.general.string,
              !txt.isEmpty,
              txt.utf8.count <= PeerFileClient.maxClipboardBytes
        else { return }
        let hash = PeerFileClient.clipboardHash(txt)
        guard hash != lastSyncedHash else { return }

        isClipboardSyncInFlight = true
        defer { isClipboardSyncInFlight = false }
        if let remoteHash = try? await pushClipboardText(txt) {
            lastSyncedHash = hash
            lastRemoteHash = remoteHash.isEmpty ? hash : remoteHash
            hasInitializedRemoteClipboardBaseline = true
            clipboardStatusMessage = L("Synced to host (\(txt.count) chars)", "已无感同步到远端 (\(txt.count) 字)")
        }
    }

    private func syncRemoteClipboardIfChanged() async {
        guard state == .streaming, clipboardAutoSync, !isClipboardSyncInFlight else { return }
        isClipboardSyncInFlight = true
        defer { isClipboardSyncInFlight = false }

        let since = hasInitializedRemoteClipboardBaseline ? (lastRemoteHash.isEmpty ? nil : lastRemoteHash) : nil
        guard let snap = try? await pullClipboardText(sinceHash: since) else { return }
        if snap.empty {
            hasInitializedRemoteClipboardBaseline = true
            lastRemoteHash = ""
            return
        }
        if !hasInitializedRemoteClipboardBaseline {
            hasInitializedRemoteClipboardBaseline = true
            lastRemoteHash = snap.hash
            return
        }
        guard snap.changed, let remoteText = snap.text, !remoteText.isEmpty,
              remoteText.utf8.count <= PeerFileClient.maxClipboardBytes
        else {
            if !snap.hash.isEmpty { lastRemoteHash = snap.hash }
            return
        }
        let hash = snap.hash.isEmpty ? PeerFileClient.clipboardHash(remoteText) : snap.hash
        guard hash != lastRemoteHash, hash != lastSyncedHash else {
            lastRemoteHash = hash
            return
        }
        UIPasteboard.general.string = remoteText
        lastSyncedChangeCount = UIPasteboard.general.changeCount
        lastSyncedHash = hash
        lastRemoteHash = hash
        clipboardStatusMessage = L("Synced to device (\(remoteText.count) chars)", "已无感同步到本机 (\(remoteText.count) 字)")
    }

    private func updateClipboardAutoSyncTask() {
        clipboardPollTask?.cancel()
        clipboardPollTask = nil
        if let obs = foregroundObserver {
            NotificationCenter.default.removeObserver(obs)
            foregroundObserver = nil
        }
        guard clipboardAutoSync, canSyncClipboard else {
            clipboardStatusMessage = nil
            return
        }
        lastSyncedChangeCount = UIPasteboard.general.changeCount
        clipboardStatusMessage = L("Active · Seamless bidirectional sync", "已开启 · 双向无感同步")

        foregroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.syncLocalClipboardIfChanged(forceIfUnsynced: true)
            }
        }

        clipboardPollTask = Task { [weak self] in
            guard let self else { return }
            var tick = 0
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 550_000_000)
                if Task.isCancelled { break }
                guard self.state == .streaming, self.clipboardAutoSync else { continue }
                await self.syncLocalClipboardIfChanged()
                tick += 1
                let useFastPeer = self.shouldTryPeerClipboard()
                if useFastPeer || (tick % 4 == 0) {
                    guard !Task.isCancelled, self.state == .streaming, self.clipboardAutoSync else { continue }
                    await self.syncRemoteClipboardIfChanged()
                }
            }
        }
    }

    // MARK: - Limelight Connection Setup

    private func startLimelightConnection(
        generation: UInt64,
        session: SunshineLaunchSession,
        width: Int,
        height: Int,
        fps: Int,
        bitrateKbps: Int,
        codec: StreamCodecPreference
    ) async throws -> Bool {
        let pipelineRef = pipeline
        let videoFormats: Int32 = {
            switch codec {
            case .auto: return Int32(VIDEO_FORMAT_H265 | VIDEO_FORMAT_H264)
            case .hevc: return Int32(VIDEO_FORMAT_H265)
            case .h264: return Int32(VIDEO_FORMAT_H264)
            }
        }()

        let isMesh = currentIsMeshTunnel || session.address == "127.0.0.1" || session.address.hasPrefix("10.99.") || session.address.hasPrefix("10.100.")
        let packetSize: Int32 = isMesh ? 1024 : 1392
        let remoteFlag: Int32 = isMesh ? Int32(STREAM_CFG_REMOTE) : Int32(STREAM_CFG_LOCAL)

        let rc = await LimelightLifecycle.shared.startConnection(
            generation: generation,
            beforeStart: { [weak self] in
                ActiveMoonlightBridge.shared.lock.withLock {
                    ActiveMoonlightBridge.shared.session = self
                    ActiveMoonlightBridge.shared.pipeline = pipelineRef
                    ActiveMoonlightBridge.shared.generation = generation
                }
            },
            startBlock: {
                var serverInfo = SERVER_INFORMATION()
                LiInitializeServerInformation(&serverInfo)

                var streamConfig = STREAM_CONFIGURATION()
                LiInitializeStreamConfiguration(&streamConfig)
                streamConfig.width = Int32(width)
                streamConfig.height = Int32(height)
                streamConfig.fps = Int32(fps)
                streamConfig.clientRefreshRateX100 = Int32(fps * 100)
                streamConfig.bitrate = Int32(bitrateKbps)
                streamConfig.packetSize = packetSize
                streamConfig.streamingRemotely = remoteFlag
                streamConfig.audioConfiguration = 0x000302CA // Stereo 48kHz Opus
                streamConfig.supportedVideoFormats = videoFormats
                streamConfig.colorSpace = COLORSPACE_REC_709
                streamConfig.colorRange = COLOR_RANGE_LIMITED

                withUnsafeMutableBytes(of: &streamConfig.remoteInputAesKey) { dst in
                    session.rikey.withUnsafeBytes { src in
                        let count = min(dst.count, src.count)
                        dst.copyMemory(from: UnsafeRawBufferPointer(start: src.baseAddress, count: count))
                    }
                }

                var bigKeyId = UInt32(bitPattern: session.rikeyId).bigEndian
                withUnsafeMutableBytes(of: &streamConfig.remoteInputAesIv) { dst in
                    withUnsafeBytes(of: &bigKeyId) { src in
                        dst.copyMemory(from: UnsafeRawBufferPointer(start: src.baseAddress, count: 4))
                    }
                }

                var drCallbacks = DECODER_RENDERER_CALLBACKS()
                LiInitializeVideoCallbacks(&drCallbacks)
                drCallbacks.setup = iosMoonlightVideoSetup
                drCallbacks.cleanup = iosMoonlightVideoCleanup
                drCallbacks.submitDecodeUnit = iosMoonlightSubmitDecodeUnit
                drCallbacks.capabilities = Int32(CAPABILITY_DIRECT_SUBMIT)

                var arCallbacks = AUDIO_RENDERER_CALLBACKS()
                LiInitializeAudioCallbacks(&arCallbacks)
                arCallbacks.`init` = iosMoonlightAudioInit
                arCallbacks.cleanup = iosMoonlightAudioCleanup
                arCallbacks.decodeAndPlaySample = iosMoonlightAudioDecodeAndPlay
                arCallbacks.capabilities = Int32(CAPABILITY_DIRECT_SUBMIT)

                var clCallbacks = CONNECTION_LISTENER_CALLBACKS()
                LiInitializeConnectionCallbacks(&clCallbacks)
                clCallbacks.stageStarting = iosMoonlightStageStarting
                clCallbacks.stageFailed = iosMoonlightStageFailed
                clCallbacks.connectionStarted = iosMoonlightConnectionStarted
                clCallbacks.connectionTerminated = iosMoonlightConnectionTerminated

                return session.address.withCString { addrCStr in
                    session.appVersion.withCString { appVerCStr in
                        session.gfeVersion.withCString { gfeVerCStr in
                            session.rtspSessionURL.withCString { rtspCStr in
                                serverInfo.address = addrCStr
                                serverInfo.serverInfoAppVersion = appVerCStr
                                serverInfo.serverInfoGfeVersion = gfeVerCStr
                                serverInfo.rtspSessionUrl = rtspCStr
                                serverInfo.serverCodecModeSupport = Int32(session.serverCodecModeSupport)

                                return LiStartConnection(
                                    &serverInfo,
                                    &streamConfig,
                                    &clCallbacks,
                                    &drCallbacks,
                                    &arCallbacks,
                                    nil,
                                    0,
                                    nil,
                                    0
                                )
                            }
                        }
                    }
                }
            }
        )

        guard let rc else { return false }
        guard rc == 0 else {
            throw SunshineError.launchFailed("LiStartConnection failed (code \(rc)).")
        }
        return true
    }
}

// MARK: - C Callback Bridges

private func iosMoonlightVideoSetup(
    _ videoFormat: Int32,
    _ width: Int32,
    _ height: Int32,
    _ redrawRate: Int32,
    _ context: UnsafeMutableRawPointer?,
    _ drFlags: Int32
) -> Int32 {
    let pipe = ActiveMoonlightBridge.shared.lock.withLock { ActiveMoonlightBridge.shared.pipeline }
    return pipe?.handleVideoSetup(videoFormat: videoFormat, width: width, height: height) ?? 0
}

private func iosMoonlightVideoCleanup() {
    let pipe = ActiveMoonlightBridge.shared.lock.withLock { ActiveMoonlightBridge.shared.pipeline }
    pipe?.resetVideoState()
}

private func iosMoonlightSubmitDecodeUnit(_ decodeUnit: PDECODE_UNIT?) -> Int32 {
    let pipe = ActiveMoonlightBridge.shared.lock.withLock { ActiveMoonlightBridge.shared.pipeline }
    return pipe?.handleSubmitDecodeUnit(decodeUnit) ?? Int32(DR_OK)
}

private func iosMoonlightAudioInit(
    _ audioConfiguration: Int32,
    _ opusConfig: POPUS_MULTISTREAM_CONFIGURATION?,
    _ context: UnsafeMutableRawPointer?,
    _ arFlags: Int32
) -> Int32 {
    let pipe = ActiveMoonlightBridge.shared.lock.withLock { ActiveMoonlightBridge.shared.pipeline }
    return pipe?.handleAudioInit(opusConfig) ?? 0
}

private func iosMoonlightAudioCleanup() {
    let pipe = ActiveMoonlightBridge.shared.lock.withLock { ActiveMoonlightBridge.shared.pipeline }
    pipe?.cleanupAudio()
}

private func iosMoonlightAudioDecodeAndPlay(_ sampleData: UnsafeMutablePointer<CChar>?, _ sampleLength: Int32) {
    let pipe = ActiveMoonlightBridge.shared.lock.withLock { ActiveMoonlightBridge.shared.pipeline }
    pipe?.handleAudioDecodeAndPlay(sampleData, length: sampleLength)
}

private func iosMoonlightStageStarting(_ stage: Int32) {
    let stageName = LiGetStageName(stage).map { String(cString: $0) } ?? "Stage \(stage)"
    let (sess, gen) = ActiveMoonlightBridge.shared.lock.withLock {
        (ActiveMoonlightBridge.shared.session, ActiveMoonlightBridge.shared.generation)
    }
    Task { @MainActor in
        guard let sess, LimelightLifecycle.shared.isCurrent(generation: gen) else { return }
        sess.state = .connecting("\(stageName)…")
    }
}

private func iosMoonlightStageFailed(_ stage: Int32, _ errorCode: Int32) {
    let stageName = LiGetStageName(stage).map { String(cString: $0) } ?? "Stage \(stage)"
    let (sess, gen) = ActiveMoonlightBridge.shared.lock.withLock {
        (ActiveMoonlightBridge.shared.session, ActiveMoonlightBridge.shared.generation)
    }
    Task { @MainActor in
        guard let sess, LimelightLifecycle.shared.isCurrent(generation: gen) else { return }
        sess.handleStageFailed(stageName: stageName, errorCode: errorCode)
    }
}

private func iosMoonlightConnectionStarted() {
    let (sess, gen) = ActiveMoonlightBridge.shared.lock.withLock {
        (ActiveMoonlightBridge.shared.session, ActiveMoonlightBridge.shared.generation)
    }
    Task { @MainActor in
        guard let sess, LimelightLifecycle.shared.isCurrent(generation: gen) else { return }
        sess.state = .streaming
    }
}

private func iosMoonlightConnectionTerminated(_ errorCode: Int32) {
    let (sess, gen) = ActiveMoonlightBridge.shared.lock.withLock {
        (ActiveMoonlightBridge.shared.session, ActiveMoonlightBridge.shared.generation)
    }
    Task { @MainActor in
        guard let sess, LimelightLifecycle.shared.isCurrent(generation: gen) else { return }
        sess.handleRemoteTermination(errorCode: errorCode)
    }
}
