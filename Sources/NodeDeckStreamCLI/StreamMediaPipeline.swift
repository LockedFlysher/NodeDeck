import AppKit
import AVFoundation
import CMoonlightCommon
import CoreMedia
import Foundation
import VideoToolbox

// MARK: - Flushed Stdout Telemetry Helper

enum StreamStdout {
    private static let lock = NSLock()

    static func writeLine(_ line: String) {
        lock.withLock {
            fputs(line + "\n", stdout)
            fflush(stdout)
        }
    }
}

// MARK: - Active Stream Bridge & Serialized Limelight Lifecycle

final class ActiveStreamBridge: @unchecked Sendable {
    static let shared = ActiveStreamBridge()
    let lock = NSLock()
    weak var session: StreamSession?
    weak var pipeline: StreamMediaPipeline?
    var generation: UInt64 = 0
}

final class LimelightLifecycle: @unchecked Sendable {
    static let shared = LimelightLifecycle()

    private let lifecycleQueue = DispatchQueue(label: "com.nodedeck.streamcli.limelight.lifecycle", qos: .userInitiated)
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
        inputLock.withLock {
            inputAllowed = allowed
        }
    }

    var isInputAllowed: Bool {
        inputLock.withLock { inputAllowed }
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

    /// Releases all standard modifier keys (Shift/Ctrl/Alt/Win) and primary mouse buttons on the
    /// remote host so a signal, disconnect, or focus loss never leaves keys stuck down.
    func releaseAllRemoteModifiers() {
        let modifierVKs: [(vk: UInt16, extended: Bool)] = [
            (0x10, false), (0x11, false), (0x12, false), // Generic Shift/Ctrl/Alt
            (0xA0, false), (0xA1, true), // L/R Shift
            (0xA2, false), (0xA3, true), // L/R Ctrl
            (0xA4, false), (0xA5, true), // L/R Alt
            (0x5B, true),  (0x5C, true)  // L/R Win (Super/Cmd)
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

    /// Synchronously stops Limelight on the serial lifecycle queue (with a safety timeout so exit never hangs).
    func stopConnectionSync(timeoutSeconds: Double = 2.0) {
        GamepadManager.shared.stop()
        releaseAllRemoteModifiers()
        interruptAndDisableInput()
        let sem = DispatchSemaphore(value: 0)
        lifecycleQueue.async {
            self.setInputAllowed(false)
            if self.hasActiveConnection {
                LiStopConnection()
                self.hasActiveConnection = false
            }
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + timeoutSeconds)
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
}

// MARK: - Interval Stats Snapshot

struct PipelineIntervalSample: Sendable {
    let codec: String
    let shortCodec: String
    let resolution: String
    let width: Int
    let height: Int
    let aspectRatio: Double
    let fps: Int
    let fpsDouble: Double
    let bitrateMbps: Double
    let hostLatencyMs: Double
    let decodeMs: Double
    let rttMs: Int
    let jitterMs: Int
    let droppedFrames: Int
    let rendererStatus: String
    let framesInInterval: Int
    let submittedInInterval: Int
    let totalDecodedFrames: UInt64
}

// MARK: - VideoToolbox + AVSampleBufferDisplayLayer + Opus Media Pipeline

final class StreamMediaPipeline: @unchecked Sendable {
    let displayLayer = AVSampleBufferDisplayLayer()
    private let texturePipe: StreamTexturePipeClient?
    private let hwaccel: StreamHWAccelPreference

    private let renderLock = NSLock()
    private var formatDescription: CMVideoFormatDescription?
    private var vtSession: VTDecompressionSession?
    private var videoFormat: Int32 = 0
    private var configuredWidth: Int32 = 1920
    private var configuredHeight: Int32 = 1080
    private var decodedWidth: Int32 = 1920
    private var decodedHeight: Int32 = 1080
    private var vpsData: Data?
    private var spsData: Data?
    private var ppsData: Data?
    private var hasSubmittedKeyframe = false
    private var hasEmittedFirstFrame = false

    private var frameCounter: Int = 0
    private var submittedCounter: Int = 0
    private var totalDecodedFrames: UInt64 = 0
    private var bytesCounter: Int = 0
    private var lastHostLatencySumMs: Double = 0
    private var lastHostLatencyCount: Int = 0
    private var lastDecodeLatencySumMs: Double = 0
    private var lastDecodeLatencyCount: Int = 0
    private var vtDroppedFrames: Int = 0
    private var lastSampleTime: CFTimeInterval = CACurrentMediaTime()
    private var lastRendererStatus: String = "Ready"

    private var opusDecoder: NDOpusDecoder?
    private var audioEngine: AVAudioEngine?
    private var audioPlayerNode: AVAudioPlayerNode?
    private var audioMuted: Bool = false
    private var audioChannels: Int = 2
    private var audioSampleRate: Int = 48000
    private var audioSamplesPerFrame: Int = 240
    private var pcmScratch: [Float] = []

    var onFirstFrameDecoded: (@Sendable (Int, Int) -> Void)?

    init(texturePipe: StreamTexturePipeClient? = nil, hwaccel: StreamHWAccelPreference = .auto) {
        self.texturePipe = texturePipe
        self.hwaccel = hwaccel
        if texturePipe == nil {
            displayLayer.videoGravity = .resizeAspect
            displayLayer.backgroundColor = NSColor.black.cgColor
            configureTimebase()
        }
    }

    deinit {
        cleanupVideoDecoder()
    }

    func setFillScreen(_ fill: Bool) {
        guard texturePipe == nil else { return }
        DispatchQueue.main.async { [weak self] in
            self?.displayLayer.videoGravity = fill ? .resizeAspectFill : .resizeAspect
        }
    }

    private func configureTimebase() {
        var timebase: CMTimebase?
        if CMTimebaseCreateWithSourceClock(
            allocator: kCFAllocatorDefault,
            sourceClock: CMClockGetHostTimeClock(),
            timebaseOut: &timebase
        ) == noErr, let tb = timebase {
            CMTimebaseSetTime(tb, time: .zero)
            CMTimebaseSetRate(tb, rate: 1.0)
            displayLayer.controlTimebase = tb
        }
    }

    func cleanupVideoDecoder() {
        renderLock.lock()
        let oldSession = vtSession
        vtSession = nil
        renderLock.unlock()

        if let oldSession {
            VTDecompressionSessionInvalidate(oldSession)
        }
    }

    func resetVideoState() {
        renderLock.lock()
        let oldSession = vtSession
        vtSession = nil
        formatDescription = nil
        vpsData = nil
        spsData = nil
        ppsData = nil
        hasSubmittedKeyframe = false
        hasEmittedFirstFrame = false
        frameCounter = 0
        submittedCounter = 0
        totalDecodedFrames = 0
        bytesCounter = 0
        lastHostLatencySumMs = 0
        lastHostLatencyCount = 0
        lastDecodeLatencySumMs = 0
        lastDecodeLatencyCount = 0
        vtDroppedFrames = 0
        lastRendererStatus = "Ready"
        renderLock.unlock()

        if let oldSession {
            VTDecompressionSessionInvalidate(oldSession)
        }

        if texturePipe == nil {
            DispatchQueue.main.async { [weak self] in
                self?.displayLayer.sampleBufferRenderer.flush(removingDisplayedImage: true, completionHandler: nil)
            }
        }
    }

    func handleVideoSetup(videoFormat: Int32, width: Int32, height: Int32) -> Int32 {
        renderLock.lock()
        let oldSession = vtSession
        vtSession = nil
        self.videoFormat = videoFormat
        self.configuredWidth = width > 0 ? width : 1920
        self.configuredHeight = height > 0 ? height : 1080
        self.decodedWidth = self.configuredWidth
        self.decodedHeight = self.configuredHeight
        self.formatDescription = nil
        self.vpsData = nil
        self.spsData = nil
        self.ppsData = nil
        self.hasSubmittedKeyframe = false
        self.hasEmittedFirstFrame = false
        self.frameCounter = 0
        self.submittedCounter = 0
        self.totalDecodedFrames = 0
        self.bytesCounter = 0
        self.lastHostLatencySumMs = 0
        self.lastHostLatencyCount = 0
        self.lastDecodeLatencySumMs = 0
        self.lastDecodeLatencyCount = 0
        self.vtDroppedFrames = 0
        self.lastSampleTime = CACurrentMediaTime()
        self.lastRendererStatus = "Initialized"
        renderLock.unlock()

        if let oldSession {
            VTDecompressionSessionInvalidate(oldSession)
        }
        texturePipe?.updateVideoDimensions(
            width: Int(width > 0 ? width : 1920),
            height: Int(height > 0 ? height : 1080)
        )
        return 0
    }

    func sampleIntervalStats() -> PipelineIntervalSample {
        let now = CACurrentMediaTime()
        var rttVal: UInt32 = 0
        var rttVar: UInt32 = 0
        _ = LiGetEstimatedRttInfo(&rttVal, &rttVar)

        renderLock.lock()
        let elapsed = max(0.05, now - lastSampleTime)
        let frames = frameCounter
        let submitted = submittedCounter
        let bytes = bytesCounter
        let total = totalDecodedFrames
        let avgHostMs = lastHostLatencyCount > 0 ? (lastHostLatencySumMs / Double(lastHostLatencyCount)) : 0
        let avgDecodeMs = lastDecodeLatencyCount > 0 ? (lastDecodeLatencySumMs / Double(lastDecodeLatencyCount)) : 0
        let isAV1 = (videoFormat & Int32(VIDEO_FORMAT_MASK_AV1)) != 0
        let isHEVC = (videoFormat & Int32(VIDEO_FORMAT_MASK_H265)) != 0
        let shortCodec = isAV1 ? "AV1" : (isHEVC ? "HEVC" : "H.264")
        let codec = "\(shortCodec) (VideoToolbox)"
        let w = decodedWidth
        let h = decodedHeight
        let droppedVT = vtDroppedFrames
        let statusStr = lastRendererStatus

        frameCounter = 0
        submittedCounter = 0
        bytesCounter = 0
        lastHostLatencySumMs = 0
        lastHostLatencyCount = 0
        lastDecodeLatencySumMs = 0
        lastDecodeLatencyCount = 0
        lastSampleTime = now
        renderLock.unlock()

        let rawFPS = Double(frames) / elapsed
        let measuredFPS = Int(round(rawFPS))
        let mbps = (Double(bytes) * 8.0) / (elapsed * 1_000_000.0)
        let aspect = (w > 0 && h > 0) ? (Double(w) / Double(h)) : (16.0 / 9.0)
        let totalDropped = droppedVT + (texturePipe?.droppedFrames ?? 0)

        return PipelineIntervalSample(
            codec: codec,
            shortCodec: shortCodec,
            resolution: "\(w)×\(h)",
            width: Int(w),
            height: Int(h),
            aspectRatio: aspect,
            fps: measuredFPS,
            fpsDouble: rawFPS,
            bitrateMbps: mbps,
            hostLatencyMs: avgHostMs,
            decodeMs: avgDecodeMs,
            rttMs: Int(rttVal),
            jitterMs: Int(rttVar),
            droppedFrames: totalDropped,
            rendererStatus: statusStr,
            framesInInterval: frames,
            submittedInInterval: submitted,
            totalDecodedFrames: total
        )
    }

    func handleSubmitDecodeUnit(_ duPtr: PDECODE_UNIT?) -> Int32 {
        autoreleasepool {
            handleSubmitDecodeUnitBody(duPtr)
        }
    }

    private func handleSubmitDecodeUnitBody(_ duPtr: PDECODE_UNIT?) -> Int32 {
        guard let du = duPtr?.pointee else { return Int32(DR_OK) }

        renderLock.lock()
        submittedCounter += 1
        let isHEVC = (videoFormat & Int32(VIDEO_FORMAT_MASK_H265)) != 0
        let isIDR = (du.frameType == Int32(FRAME_TYPE_IDR))

        // Concatenate ALL BUFFER_TYPE_PICDATA LENTRY fragments before Annex-B start code scanning.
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

        if paramsUpdated || formatDescription == nil {
            if isHEVC, let vps = vpsData, let sps = spsData, let pps = ppsData {
                formatDescription = Self.createHEVCFormatDescription(vps: vps, sps: sps, pps: pps)
            } else if !isHEVC, let sps = spsData, let pps = ppsData {
                formatDescription = Self.createH264FormatDescription(sps: sps, pps: pps)
            }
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

        let dims = CMVideoFormatDescriptionGetDimensions(fmtDesc)
        if dims.width > 0 && dims.height > 0 {
            decodedWidth = dims.width
            decodedHeight = dims.height
        }

        let enqueueResult: (ok: Bool, statusText: String)
        if let pipe = texturePipe {
            let vtResult = decodeAVCCFrameToTexturePipe(
                avccData,
                formatDescription: fmtDesc,
                isIDR: isIDR,
                pipe: pipe
            )
            if vtResult.decodedWidth > 0 && vtResult.decodedHeight > 0 {
                decodedWidth = vtResult.decodedWidth
                decodedHeight = vtResult.decodedHeight
            }
            if vtResult.ok && vtResult.decodeMs >= 0 {
                lastDecodeLatencySumMs += vtResult.decodeMs
                lastDecodeLatencyCount += 1
            }
            enqueueResult = (vtResult.ok, vtResult.statusText)
        } else {
            enqueueResult = enqueueAVCCFrame(avccData, formatDescription: fmtDesc, isIDR: isIDR)
        }

        var firstFrameDims: (Int, Int)?
        if enqueueResult.ok {
            frameCounter += 1
            totalDecodedFrames &+= 1
            bytesCounter += Int(du.fullLength)
            if du.frameHostProcessingLatency > 0 {
                lastHostLatencySumMs += Double(du.frameHostProcessingLatency) / 10.0
                lastHostLatencyCount += 1
            }
            lastRendererStatus = enqueueResult.statusText
            if !hasEmittedFirstFrame {
                hasEmittedFirstFrame = true
                firstFrameDims = (Int(decodedWidth), Int(decodedHeight))
            }
        } else {
            hasSubmittedKeyframe = false
            lastRendererStatus = enqueueResult.statusText
        }
        renderLock.unlock()

        if let (fw, fh) = firstFrameDims {
            texturePipe?.updateVideoDimensions(width: fw, height: fh)
            StreamStdout.writeLine("FIRST_FRAME_DECODED width=\(fw) height=\(fh) backend=VideoToolbox")
            onFirstFrameDecoded?(fw, fh)
        }

        return enqueueResult.ok ? Int32(DR_OK) : Int32(DR_NEED_IDR)
    }

    /// Creates or reuses a hardware-accelerated `VTDecompressionSession` outputting `kCVPixelFormatType_32BGRA`.
    /// Must be called with `renderLock` held.
    private func ensureVTDecompressionSession(for formatDescription: CMVideoFormatDescription) -> VTDecompressionSession? {
        if let existing = vtSession,
           VTDecompressionSessionCanAcceptFormatDescription(existing, formatDescription: formatDescription)
        {
            return existing
        }

        if let old = vtSession {
            vtSession = nil
            VTDecompressionSessionInvalidate(old)
        }

        var decoderSpec: CFDictionary?
        if hwaccel != .none {
            let specDict: [CFString: Any] = [
                kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder: kCFBooleanTrue as Any
            ]
            decoderSpec = specDict as CFDictionary
        }

        // Apple Silicon VideoToolbox converts NV12/P010 -> 32BGRA directly on GPU/media engine (zero SW conversion).
        let destImageBufferAttrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: Int(kCVPixelFormatType_32BGRA),
            kCVPixelBufferMetalCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any]
        ]

        var sessionOut: VTDecompressionSession?
        let status = VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            formatDescription: formatDescription,
            decoderSpecification: decoderSpec,
            imageBufferAttributes: destImageBufferAttrs as CFDictionary,
            outputCallback: nil,
            decompressionSessionOut: &sessionOut
        )
        guard status == noErr, let created = sessionOut else {
            return nil
        }

        _ = VTSessionSetProperty(created, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        vtSession = created
        return created
    }

    /// Hardware-decodes an AVCC/HVCC sample via `VTDecompressionSession` into `32BGRA` and enqueues it onto `pipe`.
    /// Must be called with `renderLock` held.
    private func decodeAVCCFrameToTexturePipe(
        _ data: Data,
        formatDescription: CMVideoFormatDescription,
        isIDR: Bool,
        pipe: StreamTexturePipeClient
    ) -> (ok: Bool, statusText: String, decodedWidth: Int32, decodedHeight: Int32, decodeMs: Double) {
        guard let session = ensureVTDecompressionSession(for: formatDescription) else {
            vtDroppedFrames += 1
            return (false, "VT session create failed", 0, 0, 0)
        }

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
            vtDroppedFrames += 1
            return (false, "CMBlockBuffer err \(status1)", 0, 0, 0)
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
            vtDroppedFrames += 1
            return (false, "ReplaceBytes err \(status2)", 0, 0, 0)
        }

        let nowSec = CACurrentMediaTime()
        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: CMTime(value: Int64(nowSec * 1_000_000.0), timescale: 1_000_000),
            decodeTimeStamp: .invalid
        )
        var sampleSize = count
        var sampleBuffer: CMSampleBuffer?
        let status3 = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: block,
            formatDescription: formatDescription,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBuffer
        )
        guard status3 == noErr, let sb = sampleBuffer else {
            vtDroppedFrames += 1
            return (false, "CMSampleBuffer err \(status3)", 0, 0, 0)
        }

        if !isIDR, let attachments = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: true) {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(
                dict,
                Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque(),
                Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()
            )
        }

        let decodeStart = CACurrentMediaTime()
        var infoFlags = VTDecodeInfoFlags()
        var callbackStatus: OSStatus = noErr
        var gotFrame = false
        var outWidth: Int32 = 0
        var outHeight: Int32 = 0

        let decodeStatus = VTDecompressionSessionDecodeFrame(
            session,
            sampleBuffer: sb,
            flags: [],
            infoFlagsOut: &infoFlags
        ) { status, outFlags, imageBuffer, _, _ in
            callbackStatus = status
            if status == noErr, !outFlags.contains(.frameDropped), let pixelBuffer = imageBuffer {
                outWidth = Int32(CVPixelBufferGetWidth(pixelBuffer))
                outHeight = Int32(CVPixelBufferGetHeight(pixelBuffer))
                gotFrame = true
                pipe.enqueueFrame(pixelBuffer)
            }
        }

        let decodeMs = (CACurrentMediaTime() - decodeStart) * 1000.0

        if decodeStatus != noErr || callbackStatus != noErr || !gotFrame {
            vtDroppedFrames += 1
            let errCode = decodeStatus != noErr ? decodeStatus : callbackStatus
            if errCode == kVTInvalidSessionErr {
                if let old = vtSession {
                    vtSession = nil
                    VTDecompressionSessionInvalidate(old)
                }
            }
            return (false, "VT decode err \(errCode)", 0, 0, decodeMs)
        }

        return (true, "VideoToolbox BGRA", outWidth, outHeight, decodeMs)
    }

    private func enqueueAVCCFrame(
        _ data: Data,
        formatDescription: CMVideoFormatDescription,
        isIDR: Bool
    ) -> (ok: Bool, statusText: String) {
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
            return (false, "CMBlockBuffer err \(status1)")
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
            return (false, "ReplaceBytes err \(status2)")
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
            return (false, "CMSampleBuffer err \(status3)")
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
        if renderer.status == .failed {
            let errDesc = renderer.error?.localizedDescription ?? "Renderer failed"
            renderer.flush()
            return (false, "Recovered: \(errDesc)")
        }

        renderer.enqueue(sb)

        if renderer.status == .failed {
            let errDesc = renderer.error?.localizedDescription ?? "Enqueue failed"
            renderer.flush()
            return (false, "Failed: \(errDesc)")
        }
        return (true, "Rendering")
    }

    static func stripAnnexBStartCode(_ data: Data) -> Data {
        if data.count >= 4 && data[0] == 0 && data[1] == 0 && data[2] == 0 && data[3] == 1 {
            return data.subdata(in: 4..<data.count)
        }
        if data.count >= 3 && data[0] == 0 && data[1] == 0 && data[2] == 1 {
            return data.subdata(in: 3..<data.count)
        }
        return data
    }

    static func appendAnnexBAsAVCC(_ data: Data, to output: inout Data) {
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

    func setAudioMuted(_ muted: Bool) {
        renderLock.lock()
        self.audioMuted = muted
        let player = self.audioPlayerNode
        renderLock.unlock()
        player?.volume = muted ? 0.0 : 1.0
    }

    func handleAudioDecodeAndPlay(_ sampleData: UnsafeMutablePointer<CChar>?, length: Int32) {
        autoreleasepool {
            handleAudioDecodeAndPlayBody(sampleData, length: length)
        }
    }

    private func handleAudioDecodeAndPlayBody(_ sampleData: UnsafeMutablePointer<CChar>?, length: Int32) {
        guard let sampleData, length > 0 else { return }

        renderLock.lock()
        guard let decoder = opusDecoder, let player = audioPlayerNode else {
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
        renderLock.unlock()

        player.scheduleBuffer(pcmBuffer, completionHandler: nil)
    }

    func cleanupAudio() {
        renderLock.lock()
        let dec = opusDecoder
        let eng = audioEngine
        let ply = audioPlayerNode
        opusDecoder = nil
        audioEngine = nil
        audioPlayerNode = nil
        renderLock.unlock()

        ply?.stop()
        eng?.stop()
        if let dec {
            nd_opus_destroy(dec)
        }
    }
}

// MARK: - C Callbacks Bridging to ActiveStreamBridge

func cliVideoSetup(
    videoFormat: Int32,
    width: Int32,
    height: Int32,
    redrawRate: Int32,
    context: UnsafeMutableRawPointer?,
    drFlags: Int32
) -> Int32 {
    let pipeline = ActiveStreamBridge.shared.lock.withLock { ActiveStreamBridge.shared.pipeline }
    return pipeline?.handleVideoSetup(videoFormat: videoFormat, width: width, height: height) ?? 0
}

func cliVideoCleanup() {
    let pipeline = ActiveStreamBridge.shared.lock.withLock { ActiveStreamBridge.shared.pipeline }
    pipeline?.cleanupVideoDecoder()
}

func cliSubmitDecodeUnit(_ decodeUnit: PDECODE_UNIT?) -> Int32 {
    let pipeline = ActiveStreamBridge.shared.lock.withLock { ActiveStreamBridge.shared.pipeline }
    return pipeline?.handleSubmitDecodeUnit(decodeUnit) ?? Int32(DR_OK)
}

func cliAudioInit(
    audioConfiguration: Int32,
    opusConfig: POPUS_MULTISTREAM_CONFIGURATION?,
    context: UnsafeMutableRawPointer?,
    arFlags: Int32
) -> Int32 {
    let pipeline = ActiveStreamBridge.shared.lock.withLock { ActiveStreamBridge.shared.pipeline }
    return pipeline?.handleAudioInit(opusConfig) ?? -1
}

func cliAudioCleanup() {
    let pipeline = ActiveStreamBridge.shared.lock.withLock { ActiveStreamBridge.shared.pipeline }
    pipeline?.cleanupAudio()
}

func cliAudioDecodeAndPlay(_ sampleData: UnsafeMutablePointer<CChar>?, _ sampleLength: Int32) {
    let pipeline = ActiveStreamBridge.shared.lock.withLock { ActiveStreamBridge.shared.pipeline }
    pipeline?.handleAudioDecodeAndPlay(sampleData, length: sampleLength)
}

func cliStageStarting(_ stage: Int32) {
    let name = LiGetStageName(stage).map { String(cString: $0) } ?? "Stage \(stage)"
    let (session, gen) = ActiveStreamBridge.shared.lock.withLock {
        (ActiveStreamBridge.shared.session, ActiveStreamBridge.shared.generation)
    }
    guard LimelightLifecycle.shared.isCurrent(generation: gen) else { return }
    Task { @MainActor in
        guard LimelightLifecycle.shared.isCurrent(generation: gen) else { return }
        session?.updateConnectingStage(name)
    }
}

func cliStageFailed(_ stage: Int32, _ errorCode: Int32) {
    let name = LiGetStageName(stage).map { String(cString: $0) } ?? "Stage \(stage)"
    StreamStdout.writeLine("[nodedeck-stream] Stage \(name) (\(stage)) failed: \(errorCode)")
    let (session, gen) = ActiveStreamBridge.shared.lock.withLock {
        (ActiveStreamBridge.shared.session, ActiveStreamBridge.shared.generation)
    }
    guard LimelightLifecycle.shared.isCurrent(generation: gen) else { return }
    Task { @MainActor in
        guard LimelightLifecycle.shared.isCurrent(generation: gen) else { return }
        session?.handleStageFailed(stageName: name, errorCode: errorCode)
    }
}

func cliConnectionStarted() {
    let (session, gen) = ActiveStreamBridge.shared.lock.withLock {
        (ActiveStreamBridge.shared.session, ActiveStreamBridge.shared.generation)
    }
    guard LimelightLifecycle.shared.isCurrent(generation: gen) else { return }
    Task { @MainActor in
        guard LimelightLifecycle.shared.isCurrent(generation: gen) else { return }
        session?.handleConnectionStarted()
    }
}

func cliConnectionTerminated(_ errorCode: Int32) {
    LimelightLifecycle.shared.setInputAllowed(false)
    StreamStdout.writeLine("[nodedeck-stream] Stream terminated by remote/network (code \(errorCode))")
    let (session, gen) = ActiveStreamBridge.shared.lock.withLock {
        (ActiveStreamBridge.shared.session, ActiveStreamBridge.shared.generation)
    }
    guard LimelightLifecycle.shared.isCurrent(generation: gen) else { return }
    Task { @MainActor in
        guard LimelightLifecycle.shared.isCurrent(generation: gen) else { return }
        session?.handleRemoteTermination(errorCode: errorCode)
    }
}
