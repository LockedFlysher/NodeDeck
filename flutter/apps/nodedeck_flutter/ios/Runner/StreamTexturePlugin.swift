import AVFoundation
import CoreMedia
import CoreVideo
import Darwin
import Flutter
import QuartzCore
import Security
import UIKit
import VideoToolbox

/// Thread-safe pixel buffer provider for Flutter's native iOS `FlutterTexture`
/// Metal compositor. Supports both zero-copy hardware VideoToolbox `CVPixelBuffer`
/// handoff (`updatePixelBuffer`) and loopback BGRA byte copies (`updateBGRA`).
private final class NdStreamVideoTexture: NSObject, FlutterTexture {
  private let lock = NSLock()
  private var latestBuffer: CVPixelBuffer?
  private var pixelBufferPool: CVPixelBufferPool?
  private var poolWidth: Int = 0
  private var poolHeight: Int = 0

  func copyPixelBuffer() -> Unmanaged<CVPixelBuffer>? {
    lock.lock()
    defer { lock.unlock() }
    guard let buffer = latestBuffer else {
      return nil
    }
    return Unmanaged.passRetained(buffer)
  }

  /// Zero-copy handoff for IOSurface-backed `kCVPixelFormatType_32BGRA` frames
  /// decoded directly by Apple Silicon VideoToolbox.
  func updatePixelBuffer(_ pixelBuffer: CVPixelBuffer) {
    lock.lock()
    latestBuffer = pixelBuffer
    lock.unlock()
  }

  func updateBGRA(width: Int, height: Int, stride: Int, pixels: UnsafePointer<UInt8>) -> Bool {
    guard width > 0, height > 0, stride >= width * 4 else {
      return false
    }

    guard let targetBuffer = acquirePixelBuffer(width: width, height: height) else {
      return false
    }

    let lockStatus = CVPixelBufferLockBaseAddress(targetBuffer, [])
    guard lockStatus == kCVReturnSuccess else {
      return false
    }
    defer { CVPixelBufferUnlockBaseAddress(targetBuffer, []) }

    guard let baseAddress = CVPixelBufferGetBaseAddress(targetBuffer) else {
      return false
    }

    let dstStride = CVPixelBufferGetBytesPerRow(targetBuffer)
    let copyRowBytes = min(stride, dstStride)

    if dstStride == stride {
      memcpy(baseAddress, pixels, height * stride)
    } else {
      let dstPtr = baseAddress.assumingMemoryBound(to: UInt8.self)
      for row in 0..<height {
        memcpy(
          dstPtr.advanced(by: row * dstStride),
          pixels.advanced(by: row * stride),
          copyRowBytes
        )
      }
    }

    lock.lock()
    latestBuffer = targetBuffer
    lock.unlock()
    return true
  }

  func reset() {
    lock.lock()
    latestBuffer = nil
    pixelBufferPool = nil
    poolWidth = 0
    poolHeight = 0
    lock.unlock()
  }

  private func acquirePixelBuffer(width: Int, height: Int) -> CVPixelBuffer? {
    lock.lock()
    if pixelBufferPool == nil || poolWidth != width || poolHeight != height {
      var pool: CVPixelBufferPool?
      let poolAttrs: [String: Any] = [
        kCVPixelBufferPoolMinimumBufferCountKey as String: 3,
      ]
      let bufferAttrs: [String: Any] = [
        kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA),
        kCVPixelBufferWidthKey as String: width,
        kCVPixelBufferHeightKey as String: height,
        kCVPixelBufferMetalCompatibilityKey as String: true,
        kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
        kCVPixelBufferBytesPerRowAlignmentKey as String: 16,
      ]
      let status = CVPixelBufferPoolCreate(
        kCFAllocatorDefault,
        poolAttrs as CFDictionary,
        bufferAttrs as CFDictionary,
        &pool
      )
      if status == kCVReturnSuccess {
        pixelBufferPool = pool
        poolWidth = width
        poolHeight = height
      } else {
        pixelBufferPool = nil
      }
    }
    let activePool = pixelBufferPool
    lock.unlock()

    if let pool = activePool {
      var buffer: CVPixelBuffer?
      let status = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &buffer)
      if status == kCVReturnSuccess, let pb = buffer {
        return pb
      }
    }

    var fallbackBuffer: CVPixelBuffer?
    let attrs: [String: Any] = [
      kCVPixelBufferMetalCompatibilityKey as String: true,
      kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
    ]
    let status = CVPixelBufferCreate(
      kCFAllocatorDefault,
      width,
      height,
      kCVPixelFormatType_32BGRA,
      attrs as CFDictionary,
      &fallbackBuffer
    )
    return status == kCVReturnSuccess ? fallbackBuffer : nil
  }
}

// MARK: - Native iOS/iPadOS Hardware VideoToolbox + Opus Moonlight Pipeline

private final class ActiveFlutterMoonlightBridge {
  static let shared = ActiveFlutterMoonlightBridge()
  let lock = NSLock()
  weak var plugin: StreamTexturePlugin?
  weak var pipeline: NdIosMoonlightPipeline?
  var generation: UInt64 = 0
}

private final class NdIosMoonlightPipeline {
  private let renderLock = NSLock()
  private let videoTexture: NdStreamVideoTexture
  private let onFrameAvailable: () -> Void
  private let onTelemetry: ([String: Any]) -> Void
  private let routeBadge: String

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

  private var frameCounter: Int = 0
  private var totalDecodedFrames: UInt64 = 0
  private var submittedUnitCount: UInt64 = 0
  private var bytesCounter: Int = 0
  private var decodeLatencySumMs: Double = 0
  private var decodeLatencyCount: Int = 0
  private var lastStatsTime: CFTimeInterval = CACurrentMediaTime()

  // Audio (libopus + AVAudioEngine)
  private var opusDecoder: NDOpusDecoder?
  private var audioEngine: AVAudioEngine?
  private var audioPlayerNode: AVAudioPlayerNode?
  private var audioChannels: Int = 2
  private var audioSampleRate: Int = 48000
  private var audioSamplesPerFrame: Int = 240
  private var pcmScratch: [Float] = []
  private var pendingAudioBuffers: Int = 0

  init(
    videoTexture: NdStreamVideoTexture,
    routeBadge: String,
    onFrameAvailable: @escaping () -> Void,
    onTelemetry: @escaping ([String: Any]) -> Void
  ) {
    self.videoTexture = videoTexture
    self.routeBadge = routeBadge
    self.onFrameAvailable = onFrameAvailable
    self.onTelemetry = onTelemetry
  }

  deinit {
    cleanupVideo()
    cleanupAudio()
  }

  func currentDimensions() -> (Int, Int) {
    renderLock.lock()
    defer { renderLock.unlock() }
    return (Int(max(16, decodedWidth)), Int(max(16, decodedHeight)))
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
    self.frameCounter = 0
    self.totalDecodedFrames = 0
    self.submittedUnitCount = 0
    self.bytesCounter = 0
    self.decodeLatencySumMs = 0
    self.decodeLatencyCount = 0
    self.lastStatsTime = CACurrentMediaTime()
    renderLock.unlock()

    NSLog("[NodeDeckVT] videoSetup format=0x%x size=%dx%d", videoFormat, width, height)
    if let oldSession {
      VTDecompressionSessionInvalidate(oldSession)
    }
    return 0
  }

  func cleanupVideo() {
    renderLock.lock()
    let oldSession = vtSession
    vtSession = nil
    formatDescription = nil
    vpsData = nil
    spsData = nil
    ppsData = nil
    hasSubmittedKeyframe = false
    renderLock.unlock()

    if let oldSession {
      VTDecompressionSessionInvalidate(oldSession)
    }
  }

  func handleSubmitDecodeUnit(_ decodeUnit: PDECODE_UNIT?) -> Int32 {
    guard let du = decodeUnit?.pointee else { return Int32(DR_OK) }

    var isIDR = (du.frameType == FRAME_TYPE_IDR)
    var gotVPS: Data?
    var gotSPS: Data?
    var gotPPS: Data?
    var rawPicData = Data(capacity: Int(du.fullLength) + 64)

    let isHEVC = (videoFormat & Int32(VIDEO_FORMAT_MASK_H265)) != 0
    var entry = du.bufferList
    while let node = entry?.pointee {
      if let rawPtr = node.data, node.length > 0 {
        let chunk = Data(bytes: rawPtr, count: Int(node.length))
        switch node.bufferType {
        case BUFFER_TYPE_VPS:
          gotVPS = Self.stripAnnexBStartCode(chunk)
          isIDR = true
        case BUFFER_TYPE_SPS:
          gotSPS = Self.stripAnnexBStartCode(chunk)
          isIDR = true
        case BUFFER_TYPE_PPS:
          gotPPS = Self.stripAnnexBStartCode(chunk)
          isIDR = true
        case BUFFER_TYPE_PICDATA:
          // Moonlight splits a single Annex-B NALU across multiple ~1376-byte RTP chunks.
          // Concatenate all PICDATA chunks BEFORE scanning for Annex-B start codes!
          rawPicData.append(chunk)
        default:
          break
        }
      }
      entry = node.next
    }

    var avccData = Data(capacity: rawPicData.count + 64)
    if !rawPicData.isEmpty {
      Self.appendAnnexBAsAVCC(
        rawPicData,
        isHEVC: isHEVC,
        to: &avccData,
        extractedVPS: &gotVPS,
        extractedSPS: &gotSPS,
        extractedPPS: &gotPPS
      )
    }

    renderLock.lock()
    submittedUnitCount &+= 1

    var paramsChanged = false
    if let vps = gotVPS, vps != vpsData {
      vpsData = vps
      paramsChanged = true
    }
    if let sps = gotSPS, sps != spsData {
      spsData = sps
      paramsChanged = true
    }
    if let pps = gotPPS, pps != ppsData {
      ppsData = pps
      paramsChanged = true
    }

    if paramsChanged || formatDescription == nil {
      if isHEVC {
        if let vps = vpsData, let sps = spsData, let pps = ppsData {
          formatDescription = Self.createHEVCFormatDescription(vps: vps, sps: sps, pps: pps)
        }
      } else {
        if let sps = spsData, let pps = ppsData {
          formatDescription = Self.createH264FormatDescription(sps: sps, pps: pps)
        }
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

    let decodeStart = CACurrentMediaTime()
    let decoded = decodeAVCCFrame(avccData, formatDescription: fmtDesc, isIDR: isIDR)
    let decodeMs = (CACurrentMediaTime() - decodeStart) * 1000.0

    var telemetryPayload: [String: Any]?
    if decoded.ok {
      if decoded.width > 0 && decoded.height > 0 {
        decodedWidth = decoded.width
        decodedHeight = decoded.height
      }
      frameCounter += 1
      totalDecodedFrames &+= 1
      if totalDecodedFrames == 1 {
        NSLog("[NodeDeckVT] FIRST_FRAME_DECODED size=%dx%d codec=%@", decodedWidth, decodedHeight, isHEVC ? "HEVC" : "H264")
      }
      bytesCounter += Int(du.fullLength)
      decodeLatencySumMs += decodeMs
      decodeLatencyCount += 1

      let now = CACurrentMediaTime()
      let elapsed = now - lastStatsTime
      if elapsed >= 1.0 {
        var rttVal: UInt32 = 0
        var rttVar: UInt32 = 0
        _ = LiGetEstimatedRttInfo(&rttVal, &rttVar)
        let fps = Double(frameCounter) / max(0.05, elapsed)
        let bitrateKbps = Int((Double(bytesCounter) * 8.0) / (max(0.05, elapsed) * 1000.0))
        let avgDecodeMs = decodeLatencyCount > 0 ? (decodeLatencySumMs / Double(decodeLatencyCount)) : 0
        telemetryPayload = [
          "width": Int(decodedWidth),
          "height": Int(decodedHeight),
          "fps": (fps * 10.0).rounded() / 10.0,
          "bitrate_kbps": bitrateKbps,
          "rtt_ms": Double(rttVal),
          "decode_ms": (avgDecodeMs * 10.0).rounded() / 10.0,
          "codec": isHEVC ? "HEVC" : "H.264",
          "hwaccel": "VideoToolbox",
          "route": routeBadge,
        ]
        frameCounter = 0
        bytesCounter = 0
        decodeLatencySumMs = 0
        decodeLatencyCount = 0
        lastStatsTime = now
      }
    } else {
      hasSubmittedKeyframe = false
    }

    renderLock.unlock()

    if decoded.ok {
      onFrameAvailable()
    }
    if let payload = telemetryPayload {
      onTelemetry(payload)
    }

    return decoded.ok ? Int32(DR_OK) : Int32(DR_NEED_IDR)
  }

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

    let destImageBufferAttrs: [CFString: Any] = [
      kCVPixelBufferPixelFormatTypeKey: Int(kCVPixelFormatType_32BGRA),
      kCVPixelBufferMetalCompatibilityKey: true,
      kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any],
    ]

    var sessionOut: VTDecompressionSession?
    let status = VTDecompressionSessionCreate(
      allocator: kCFAllocatorDefault,
      formatDescription: formatDescription,
      decoderSpecification: nil,
      imageBufferAttributes: destImageBufferAttrs as CFDictionary,
      outputCallback: nil,
      decompressionSessionOut: &sessionOut
    )
    guard status == noErr, let created = sessionOut else {
      NSLog("[NodeDeckVT] VTDecompressionSessionCreate failed status=%d", status)
      return nil
    }

    _ = VTSessionSetProperty(created, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
    vtSession = created
    NSLog("[NodeDeckVT] VTDecompressionSession created OK")
    return created
  }

  /// Hardware-decodes an AVCC/HVCC sample into IOSurface-backed `32BGRA` and updates `videoTexture`.
  /// Must be called with `renderLock` held.
  private func decodeAVCCFrame(
    _ data: Data,
    formatDescription: CMVideoFormatDescription,
    isIDR: Bool
  ) -> (ok: Bool, width: Int32, height: Int32) {
    guard let session = ensureVTDecompressionSession(for: formatDescription) else {
      return (false, 0, 0)
    }

    let count = data.count
    var blockBuffer: CMBlockBuffer?
    let st1 = CMBlockBufferCreateWithMemoryBlock(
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
    guard st1 == kCMBlockBufferNoErr, let block = blockBuffer else {
      return (false, 0, 0)
    }

    let st2 = data.withUnsafeBytes { rawPtr in
      CMBlockBufferReplaceDataBytes(
        with: rawPtr.baseAddress!,
        blockBuffer: block,
        offsetIntoDestination: 0,
        dataLength: count
      )
    }
    guard st2 == kCMBlockBufferNoErr else {
      return (false, 0, 0)
    }

    let nowSec = CACurrentMediaTime()
    var timing = CMSampleTimingInfo(
      duration: .invalid,
      presentationTimeStamp: CMTime(value: Int64(nowSec * 1_000_000.0), timescale: 1_000_000),
      decodeTimeStamp: .invalid
    )
    var sampleSize = count
    var sampleBuffer: CMSampleBuffer?
    let st3 = CMSampleBufferCreateReady(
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
    guard st3 == noErr, let sb = sampleBuffer else {
      return (false, 0, 0)
    }

    if !isIDR, let attachments = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: true) {
      let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
      CFDictionarySetValue(
        dict,
        Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque(),
        Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()
      )
    }

    var infoFlags = VTDecodeInfoFlags()
    var callbackStatus: OSStatus = noErr
    var gotFrame = false
    var outW: Int32 = 0
    var outH: Int32 = 0

    let decodeStatus = VTDecompressionSessionDecodeFrame(
      session,
      sampleBuffer: sb,
      flags: [],
      infoFlagsOut: &infoFlags
    ) { [videoTexture] status, outFlags, imageBuffer, _, _ in
      callbackStatus = status
      if status == noErr, !outFlags.contains(.frameDropped), let pb = imageBuffer {
        outW = Int32(CVPixelBufferGetWidth(pb))
        outH = Int32(CVPixelBufferGetHeight(pb))
        gotFrame = true
        videoTexture.updatePixelBuffer(pb)
      }
    }

    if decodeStatus != noErr || callbackStatus != noErr || !gotFrame {
      let errCode = decodeStatus != noErr ? decodeStatus : callbackStatus
      NSLog("[NodeDeckVT] decodeFrame failed decodeStatus=%d cbStatus=%d gotFrame=%d", decodeStatus, callbackStatus, gotFrame ? 1 : 0)
      if errCode == kVTInvalidSessionErr {
        VTDecompressionSessionInvalidate(session)
        vtSession = nil
      }
      return (false, 0, 0)
    }
    return (true, outW, outH)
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
      // Non-fatal on PlayCover / simulator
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
    self.opusDecoder = decoder
    self.audioEngine = engine
    self.audioPlayerNode = player
    self.audioChannels = channels
    self.audioSampleRate = sampleRate
    self.audioSamplesPerFrame = samplesPerFrame
    self.pcmScratch = [Float](repeating: 0, count: max(1, samplesPerFrame * channels * 2))
    self.pendingAudioBuffers = 0
    renderLock.unlock()

    return 0
  }

  func handleAudioDecodeAndPlay(_ sampleData: UnsafeMutablePointer<CChar>?, length: Int32) {
    autoreleasepool {
      guard let sampleData, length > 0 else { return }
      renderLock.lock()
      guard let decoder = opusDecoder, let player = audioPlayerNode else {
        renderLock.unlock()
        return
      }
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
        let pcmBuffer = AVAudioPCMBuffer(
          pcmFormat: format,
          frameCapacity: AVAudioFrameCount(decodedFrames)
        )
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

  // MARK: - Annex-B / AVCC Helpers

  private static func stripAnnexBStartCode(_ data: Data) -> Data {
    if data.count >= 4 && data[0] == 0 && data[1] == 0 && data[2] == 0 && data[3] == 1 {
      return data.subdata(in: 4..<data.count)
    }
    if data.count >= 3 && data[0] == 0 && data[1] == 0 && data[2] == 1 {
      return data.subdata(in: 3..<data.count)
    }
    return data
  }

  private static func appendAnnexBAsAVCC(
    _ data: Data,
    isHEVC: Bool,
    to output: inout Data,
    extractedVPS: inout Data?,
    extractedSPS: inout Data?,
    extractedPPS: inout Data?
  ) {
    let bytes = [UInt8](data)
    let n = bytes.count
    var i = 0
    var naluStart = -1

    func emitNALU(start: Int, end: Int) {
      let length = end - start
      guard length > 0 else { return }
      let hdr = bytes[start]
      if isHEVC {
        let nalType = (hdr >> 1) & 0x3F
        if nalType == 32 {
          extractedVPS = Data(bytes[start..<end])
          return
        } else if nalType == 33 {
          extractedSPS = Data(bytes[start..<end])
          return
        } else if nalType == 34 {
          extractedPPS = Data(bytes[start..<end])
          return
        }
      } else {
        let nalType = hdr & 0x1F
        if nalType == 7 {
          extractedSPS = Data(bytes[start..<end])
          return
        } else if nalType == 8 {
          extractedPPS = Data(bytes[start..<end])
          return
        }
      }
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
          ppsPtr.bindMemory(to: UInt8.self).baseAddress!,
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
            ppsPtr.bindMemory(to: UInt8.self).baseAddress!,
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
}

// MARK: - C Callback Bridges for Limelight

private func flutterIosVideoSetup(
  _ videoFormat: Int32,
  _ width: Int32,
  _ height: Int32,
  _ redrawRate: Int32,
  _ context: UnsafeMutableRawPointer?,
  _ drFlags: Int32
) -> Int32 {
  ActiveFlutterMoonlightBridge.shared.lock.lock()
  let pipe = ActiveFlutterMoonlightBridge.shared.pipeline
  ActiveFlutterMoonlightBridge.shared.lock.unlock()
  return pipe?.handleVideoSetup(videoFormat: videoFormat, width: width, height: height) ?? 0
}

private func flutterIosVideoCleanup() {
  ActiveFlutterMoonlightBridge.shared.lock.lock()
  let pipe = ActiveFlutterMoonlightBridge.shared.pipeline
  ActiveFlutterMoonlightBridge.shared.lock.unlock()
  pipe?.cleanupVideo()
}

private func flutterIosSubmitDecodeUnit(_ decodeUnit: PDECODE_UNIT?) -> Int32 {
  ActiveFlutterMoonlightBridge.shared.lock.lock()
  let pipe = ActiveFlutterMoonlightBridge.shared.pipeline
  ActiveFlutterMoonlightBridge.shared.lock.unlock()
  return pipe?.handleSubmitDecodeUnit(decodeUnit) ?? Int32(DR_OK)
}

private func flutterIosAudioInit(
  _ audioConfiguration: Int32,
  _ opusConfig: POPUS_MULTISTREAM_CONFIGURATION?,
  _ context: UnsafeMutableRawPointer?,
  _ arFlags: Int32
) -> Int32 {
  ActiveFlutterMoonlightBridge.shared.lock.lock()
  let pipe = ActiveFlutterMoonlightBridge.shared.pipeline
  ActiveFlutterMoonlightBridge.shared.lock.unlock()
  return pipe?.handleAudioInit(opusConfig) ?? 0
}

private func flutterIosAudioCleanup() {
  ActiveFlutterMoonlightBridge.shared.lock.lock()
  let pipe = ActiveFlutterMoonlightBridge.shared.pipeline
  ActiveFlutterMoonlightBridge.shared.lock.unlock()
  pipe?.cleanupAudio()
}

private func flutterIosAudioDecodeAndPlay(_ sampleData: UnsafeMutablePointer<CChar>?, _ sampleLength: Int32) {
  ActiveFlutterMoonlightBridge.shared.lock.lock()
  let pipe = ActiveFlutterMoonlightBridge.shared.pipeline
  ActiveFlutterMoonlightBridge.shared.lock.unlock()
  pipe?.handleAudioDecodeAndPlay(sampleData, length: sampleLength)
}

private func flutterIosStageStarting(_ stage: Int32) {
  _ = stage
}

private func flutterIosStageFailed(_ stage: Int32, _ errorCode: Int32) {
  let stageName = LiGetStageName(stage).map { String(cString: $0) } ?? "Stage \(stage)"
  ActiveFlutterMoonlightBridge.shared.lock.lock()
  let plugin = ActiveFlutterMoonlightBridge.shared.plugin
  let gen = ActiveFlutterMoonlightBridge.shared.generation
  ActiveFlutterMoonlightBridge.shared.lock.unlock()
  plugin?.handleNativeStageFailed(generation: gen, stageName: stageName, errorCode: errorCode)
}

private func flutterIosConnectionStarted() {
  ActiveFlutterMoonlightBridge.shared.lock.lock()
  let plugin = ActiveFlutterMoonlightBridge.shared.plugin
  let gen = ActiveFlutterMoonlightBridge.shared.generation
  ActiveFlutterMoonlightBridge.shared.lock.unlock()
  plugin?.handleNativeConnectionStarted(generation: gen)
}

private func flutterIosConnectionTerminated(_ errorCode: Int32) {
  ActiveFlutterMoonlightBridge.shared.lock.lock()
  let plugin = ActiveFlutterMoonlightBridge.shared.plugin
  let gen = ActiveFlutterMoonlightBridge.shared.generation
  ActiveFlutterMoonlightBridge.shared.lock.unlock()
  plugin?.handleNativeConnectionTerminated(generation: gen, errorCode: errorCode)
}

// MARK: - StreamTexturePlugin

/// Native iOS/iPadOS `FlutterTexture` bridge supporting BOTH:
/// 1. Native in-process Moonlight (`CMoonlightCommon`) + Hardware VideoToolbox
///    zero-copy BGRA decoding + `libopus` (`AVAudioEngine`) audio (`startNativeMoonlight`), and
/// 2. Loopback binary texture pipe (`NDFR` framing + `AUTH <token>\n` handshake).
@objc final class StreamTexturePlugin: NSObject, FlutterPlugin, FlutterStreamHandler {
  private static let methodChannelName = "com.nodedeck.app/stream_texture"
  private static let eventChannelName = "com.nodedeck.app/stream_texture/events"
  private static let maxPayloadBytes: Int = 128 * 1024 * 1024

  private let textureRegistry: FlutterTextureRegistry
  private let acceptQueue = DispatchQueue(
    label: "com.nodedeck.ios.stream_texture.accept",
    qos: .userInteractive
  )
  private let readerQueue = DispatchQueue(
    label: "com.nodedeck.ios.stream_texture.reader",
    qos: .userInteractive
  )
  private let moonlightQueue = DispatchQueue(
    label: "com.nodedeck.ios.stream_texture.moonlight",
    qos: .userInitiated
  )
  private let stateLock = NSLock()
  private let writeLock = NSLock()

  private var eventSink: FlutterEventSink?
  private var videoTexture: NdStreamVideoTexture?
  private var textureId: Int64?
  private var authToken: String = ""
  private var serverFd: Int32 = -1
  private var clientFd: Int32 = -1
  private var acceptSource: DispatchSourceRead?
  private var sessionGeneration: UInt64 = 0

  // Native Moonlight state
  private var nativeMoonlightActive: Bool = false
  private var nativeHasLiConnection: Bool = false
  private var nativePipeline: NdIosMoonlightPipeline?
  private var nativeStreamWidth: Int = 1920
  private var nativeStreamHeight: Int = 1080

  init(textureRegistry: FlutterTextureRegistry) {
    self.textureRegistry = textureRegistry
    super.init()
  }

  deinit {
    teardownSessionInternal(sendStopPacket: false)
  }

  @objc static func register(with registrar: FlutterPluginRegistrar) {
    let instance = StreamTexturePlugin(textureRegistry: registrar.textures())

    let methodChannel = FlutterMethodChannel(
      name: methodChannelName,
      binaryMessenger: registrar.messenger()
    )
    registrar.addMethodCallDelegate(instance, channel: methodChannel)

    let eventChannel = FlutterEventChannel(
      name: eventChannelName,
      binaryMessenger: registrar.messenger()
    )
    eventChannel.setStreamHandler(instance)
  }

  // MARK: - FlutterStreamHandler

  func onListen(
    withArguments arguments: Any?,
    eventSink events: @escaping FlutterEventSink
  ) -> FlutterError? {
    stateLock.lock()
    eventSink = events
    stateLock.unlock()
    return nil
  }

  func onCancel(withArguments arguments: Any?) -> FlutterError? {
    stateLock.lock()
    eventSink = nil
    stateLock.unlock()
    return nil
  }

  // MARK: - FlutterPlugin Method Calls

  func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "createSession":
      handleCreateSession(result: result)
    case "startNativeMoonlight":
      guard let args = call.arguments as? [String: Any] else {
        result(
          FlutterError(
            code: "INVALID_ARGS",
            message: "startNativeMoonlight expects a map argument",
            details: nil
          )
        )
        return
      }
      handleStartNativeMoonlight(args: args, result: result)
    case "sendInput":
      guard let args = call.arguments as? [String: Any] else {
        result(
          FlutterError(
            code: "INVALID_ARGS",
            message: "sendInput expects a map argument",
            details: nil
          )
        )
        return
      }
      stateLock.lock()
      let isNative = nativeMoonlightActive
      stateLock.unlock()
      if isNative {
        result(handleNativeMoonlightInput(args))
      } else {
        result(sendControlJson(args))
      }
    case "destroySession":
      teardownSessionInternal(sendStopPacket: true)
      result(true)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private func handleCreateSession(result: @escaping FlutterResult) {
    teardownSessionInternal(sendStopPacket: false)

    guard let token = generateRandomHexToken(byteCount: 16) else {
      result(
        FlutterError(
          code: "RNG_FAILED",
          message: "Failed to generate session token",
          details: nil
        )
      )
      return
    }

    guard let (listenFd, boundPort) = startLoopbackServer() else {
      result(
        FlutterError(
          code: "SOCKET_FAILED",
          message: "Failed to bind loopback texture socket",
          details: nil
        )
      )
      return
    }

    let texture = NdStreamVideoTexture()
    let registeredId = textureRegistry.register(texture)

    stateLock.lock()
    sessionGeneration &+= 1
    let currentGen = sessionGeneration
    videoTexture = texture
    textureId = registeredId
    authToken = token
    serverFd = listenFd
    clientFd = -1
    nativeMoonlightActive = false
    stateLock.unlock()

    let source = DispatchSource.makeReadSource(fileDescriptor: listenFd, queue: acceptQueue)
    source.setEventHandler { [weak self] in
      self?.acceptIncomingConnection(expectedGeneration: currentGen, listenFd: listenFd)
    }
    source.setCancelHandler {
      Darwin.close(listenFd)
    }

    stateLock.lock()
    if sessionGeneration == currentGen {
      acceptSource = source
      source.resume()
    } else {
      source.cancel()
    }
    stateLock.unlock()

    result([
      "textureId": registeredId,
      "port": Int(boundPort),
      "token": token,
      "supported": true,
    ])
  }

  // MARK: - Native Moonlight + VideoToolbox Session

  private func handleStartNativeMoonlight(args: [String: Any], result: @escaping FlutterResult) {
    stateLock.lock()
    let currentTexture = videoTexture
    let currentTid = textureId
    let expectedGen = sessionGeneration
    stateLock.unlock()

    guard let texture = currentTexture, let tid = currentTid else {
      result(
        FlutterError(
          code: "NO_SESSION",
          message: "Call createSession before startNativeMoonlight",
          details: nil
        )
      )
      return
    }

    let address = ((args["address"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    let appVersion = ((args["app_version"] as? String) ?? (args["appVersion"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    let gfeVersion = ((args["gfe_version"] as? String) ?? (args["gfeVersion"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    let rtspUrl = ((args["rtsp_session_url"] as? String) ?? (args["rtspUrl"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    let rikeyHex = ((args["rikey_hex"] as? String) ?? (args["rikeyHex"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    let rikeyId: Int32 = {
      if let n = args["rikey_id"] as? NSNumber { return n.int32Value }
      if let n = args["rikeyId"] as? NSNumber { return n.int32Value }
      if let s = (args["rikey_id"] as? String) ?? (args["rikeyId"] as? String), let v = Int32(s) { return v }
      return 0
    }()
    let codecSupport: Int32 = {
      if let n = args["server_codec_mode_support"] as? NSNumber { return n.int32Value }
      if let n = args["serverCodecModeSupport"] as? NSNumber { return n.int32Value }
      return 0
    }()
    let width = max(320, min(4096, (args["width"] as? NSNumber)?.intValue ?? 1920))
    let height = max(240, min(2160, (args["height"] as? NSNumber)?.intValue ?? 1080))
    let fps = max(24, min(120, (args["fps"] as? NSNumber)?.intValue ?? 60))
    let bitrateKbps = max(
      1000,
      min(
        100000,
        (args["bitrate_kbps"] as? NSNumber)?.intValue
          ?? (args["bitrateKbps"] as? NSNumber)?.intValue
          ?? 12000
      )
    )
    let enableHevc = ((args["enable_hevc"] as? Bool) ?? (args["enableHevc"] as? Bool) ?? true)
      && VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC)
    let routeBadge = ((args["route_badge"] as? String) ?? (args["routeBadge"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

    let rikeyBytes = decodeHexBytes(rikeyHex)
    guard !address.isEmpty, !rtspUrl.isEmpty, rikeyBytes.count == 16 else {
      result(
        FlutterError(
          code: "INVALID_LAUNCH",
          message: "Missing address, rtsp_session_url, or 16-byte rikey_hex",
          details: nil
        )
      )
      return
    }

    let pipeline = NdIosMoonlightPipeline(
      videoTexture: texture,
      routeBadge: routeBadge,
      onFrameAvailable: { [weak self] in
        DispatchQueue.main.async {
          guard let self else { return }
          self.stateLock.lock()
          let valid = (self.sessionGeneration == expectedGen && self.textureId == tid)
          self.stateLock.unlock()
          if valid {
            self.textureRegistry.textureFrameAvailable(tid)
          }
        }
      },
      onTelemetry: { [weak self] data in
        self?.emitEvent([
          "type": "telemetry",
          "data": data,
        ])
      }
    )

    stateLock.lock()
    let oldPipeline = nativePipeline
    nativePipeline = pipeline
    nativeStreamWidth = width
    nativeStreamHeight = height
    nativeMoonlightActive = true
    stateLock.unlock()
    oldPipeline?.cleanupVideo()
    oldPipeline?.cleanupAudio()

    let isMesh = address == "127.0.0.1" || address.hasPrefix("10.99.") || address.hasPrefix("10.100.")
    let packetSize: Int32 = isMesh ? 1024 : 1392
    let remoteFlag: Int32 = isMesh ? Int32(STREAM_CFG_REMOTE) : Int32(STREAM_CFG_LOCAL)
    let videoFormats: Int32 = enableHevc
      ? Int32(VIDEO_FORMAT_H265 | VIDEO_FORMAT_H264)
      : Int32(VIDEO_FORMAT_H264)

    moonlightQueue.async { [weak self] in
      guard let self else { return }

      // Serialize Limelight lifecycle: stop any lingering connection first.
      self.stateLock.lock()
      let hadConn = self.nativeHasLiConnection
      let stillCurrent = (self.sessionGeneration == expectedGen)
      self.stateLock.unlock()
      if hadConn {
        LiInterruptConnection()
        LiStopConnection()
        self.stateLock.lock()
        self.nativeHasLiConnection = false
        self.stateLock.unlock()
      }
      guard stillCurrent else {
        DispatchQueue.main.async {
          result(FlutterError(code: "CANCELLED", message: "Stream session superseded", details: nil))
        }
        return
      }

      ActiveFlutterMoonlightBridge.shared.lock.lock()
      ActiveFlutterMoonlightBridge.shared.plugin = self
      ActiveFlutterMoonlightBridge.shared.pipeline = pipeline
      ActiveFlutterMoonlightBridge.shared.generation = expectedGen
      ActiveFlutterMoonlightBridge.shared.lock.unlock()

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
        rikeyBytes.withUnsafeBytes { src in
          let count = min(dst.count, src.count)
          if let base = src.baseAddress {
            dst.copyMemory(from: UnsafeRawBufferPointer(start: base, count: count))
          }
        }
      }

      var bigKeyId = UInt32(bitPattern: rikeyId).bigEndian
      withUnsafeMutableBytes(of: &streamConfig.remoteInputAesIv) { dst in
        withUnsafeBytes(of: &bigKeyId) { src in
          if let base = src.baseAddress {
            dst.copyMemory(from: UnsafeRawBufferPointer(start: base, count: 4))
          }
        }
      }

      var drCallbacks = DECODER_RENDERER_CALLBACKS()
      LiInitializeVideoCallbacks(&drCallbacks)
      drCallbacks.setup = flutterIosVideoSetup
      drCallbacks.cleanup = flutterIosVideoCleanup
      drCallbacks.submitDecodeUnit = flutterIosSubmitDecodeUnit
      drCallbacks.capabilities = Int32(CAPABILITY_DIRECT_SUBMIT)

      var arCallbacks = AUDIO_RENDERER_CALLBACKS()
      LiInitializeAudioCallbacks(&arCallbacks)
      arCallbacks.`init` = flutterIosAudioInit
      arCallbacks.cleanup = flutterIosAudioCleanup
      arCallbacks.decodeAndPlaySample = flutterIosAudioDecodeAndPlay
      arCallbacks.capabilities = Int32(CAPABILITY_DIRECT_SUBMIT)

      var clCallbacks = CONNECTION_LISTENER_CALLBACKS()
      LiInitializeConnectionCallbacks(&clCallbacks)
      clCallbacks.stageStarting = flutterIosStageStarting
      clCallbacks.stageFailed = flutterIosStageFailed
      clCallbacks.connectionStarted = flutterIosConnectionStarted
      clCallbacks.connectionTerminated = flutterIosConnectionTerminated

      self.stateLock.lock()
      self.nativeHasLiConnection = true
      self.stateLock.unlock()

      let rc: Int32 = address.withCString { addrCStr in
        appVersion.withCString { appVerCStr in
          gfeVersion.withCString { gfeVerCStr in
            rtspUrl.withCString { rtspCStr in
              serverInfo.address = addrCStr
              serverInfo.serverInfoAppVersion = appVerCStr
              serverInfo.serverInfoGfeVersion = gfeVerCStr
              serverInfo.rtspSessionUrl = rtspCStr
              serverInfo.serverCodecModeSupport = codecSupport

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

      if rc == 0 {
        self.stateLock.lock()
        let stillValid = (self.sessionGeneration == expectedGen)
        self.stateLock.unlock()
        if stillValid {
          DispatchQueue.main.async { result(true) }
        } else {
          LiInterruptConnection()
          LiStopConnection()
          self.stateLock.lock()
          self.nativeHasLiConnection = false
          self.stateLock.unlock()
          DispatchQueue.main.async { result(false) }
        }
      } else {
        self.stateLock.lock()
        self.nativeHasLiConnection = false
        if self.sessionGeneration == expectedGen {
          self.nativeMoonlightActive = false
        }
        self.stateLock.unlock()
        pipeline.cleanupVideo()
        pipeline.cleanupAudio()
        let msg = "Moonlight connection failed (rc=\(rc))"
        self.emitEvent(["type": "error", "message": msg])
        DispatchQueue.main.async {
          result(FlutterError(code: "MOONLIGHT_CONNECT_FAILED", message: msg, details: nil))
        }
      }
    }
  }

  fileprivate func handleNativeStageFailed(generation: UInt64, stageName: String, errorCode: Int32) {
    stateLock.lock()
    let valid = (sessionGeneration == generation)
    stateLock.unlock()
    guard valid else { return }
    emitEvent(["type": "error", "message": "Moonlight stage \(stageName) failed (\(errorCode))"])
  }

  fileprivate func handleNativeConnectionStarted(generation: UInt64) {
    stateLock.lock()
    let valid = (sessionGeneration == generation)
    stateLock.unlock()
    guard valid else { return }
    emitEvent(["type": "connected"])
  }

  fileprivate func handleNativeConnectionTerminated(generation: UInt64, errorCode: Int32) {
    stateLock.lock()
    let valid = (sessionGeneration == generation)
    if valid {
      nativeMoonlightActive = false
    }
    stateLock.unlock()
    guard valid else { return }
    emitEvent(["type": "disconnected", "reason": "terminated:\(errorCode)"])
  }

  private func handleNativeMoonlightInput(_ args: [String: Any]) -> Bool {
    guard let op = args["op"] as? String else { return false }
    stateLock.lock()
    let active = nativeMoonlightActive
    let pipe = nativePipeline
    let fallbackW = nativeStreamWidth
    let fallbackH = nativeStreamHeight
    stateLock.unlock()
    guard active else { return false }

    switch op {
    case "mouse_abs":
      guard let xNorm = (args["x"] as? NSNumber)?.doubleValue,
        let yNorm = (args["y"] as? NSNumber)?.doubleValue
      else { return false }
      let dims = pipe?.currentDimensions() ?? (fallbackW, fallbackH)
      let refW = max(1, (args["w"] as? NSNumber)?.intValue ?? dims.0)
      let refH = max(1, (args["h"] as? NSNumber)?.intValue ?? dims.1)
      let px = Int16(clamping: Int(max(0.0, min(1.0, xNorm)) * Double(refW)))
      let py = Int16(clamping: Int(max(0.0, min(1.0, yNorm)) * Double(refH)))
      LiSendMousePositionEvent(px, py, Int16(clamping: refW), Int16(clamping: refH))
      return true

    case "mouse_rel":
      let dx = Int16(clamping: (args["dx"] as? NSNumber)?.intValue ?? 0)
      let dy = Int16(clamping: (args["dy"] as? NSNumber)?.intValue ?? 0)
      if dx != 0 || dy != 0 {
        LiSendMouseMoveEvent(dx, dy)
      }
      return true

    case "mouse_btn", "mouse_button":
      let btn = (args["button"] as? NSNumber)?.intValue ?? 1
      let down = (args["down"] as? Bool) ?? false
      let mapped: Int32 = {
        switch btn {
        case 2: return Int32(BUTTON_MIDDLE)
        case 3: return Int32(BUTTON_RIGHT)
        default: return Int32(BUTTON_LEFT)
        }
      }()
      LiSendMouseButtonEvent(Int8(down ? BUTTON_ACTION_PRESS : BUTTON_ACTION_RELEASE), mapped)
      return true

    case "scroll":
      let dx = Int16(clamping: (args["dx"] as? NSNumber)?.intValue ?? 0)
      let dy = Int16(clamping: (args["dy"] as? NSNumber)?.intValue ?? 0)
      if dy != 0 { LiSendHighResScrollEvent(dy) }
      if dx != 0 { LiSendHighResHScrollEvent(dx) }
      return true

    case "key":
      guard let vk = (args["vk"] as? NSNumber)?.intValue else { return false }
      let down = (args["down"] as? Bool) ?? false
      let mods = Int8(truncatingIfNeeded: (args["mods"] as? NSNumber)?.intValue ?? 0)
      let encodedKey = Int16(bitPattern: 0x8000 | UInt16(vk & 0xFF))
      LiSendKeyboardEvent2(encodedKey, Int8(down ? KEY_ACTION_DOWN : KEY_ACTION_UP), mods, 0)
      return true

    case "text":
      guard let text = args["text"] as? String, !text.isEmpty else { return false }
      let bytes = Array(text.utf8)
      bytes.withUnsafeBufferPointer { ptr in
        guard let base = ptr.baseAddress else { return }
        base.withMemoryRebound(to: CChar.self, capacity: bytes.count) { cPtr in
          LiSendUtf8TextEvent(cPtr, UInt32(bytes.count))
        }
      }
      return true

    case "release_modifiers":
      let modifierVKs: [(UInt16, Bool)] = [
        (0xA0, false), (0xA1, true),
        (0xA2, false), (0xA3, true),
        (0xA4, false), (0xA5, true),
        (0x5B, true), (0x5C, true),
      ]
      for (vk, ext) in modifierVKs {
        let encodedKey = Int16(bitPattern: 0x8000 | (vk & 0xFF))
        let flags: Int8 = ext ? Int8(MODIFIER_EXTENDED) : 0
        LiSendKeyboardEvent2(encodedKey, Int8(KEY_ACTION_UP), flags, 0)
      }
      LiSendMouseButtonEvent(Int8(BUTTON_ACTION_RELEASE), Int32(BUTTON_LEFT))
      LiSendMouseButtonEvent(Int8(BUTTON_ACTION_RELEASE), Int32(BUTTON_RIGHT))
      LiSendMouseButtonEvent(Int8(BUTTON_ACTION_RELEASE), Int32(BUTTON_MIDDLE))
      return true

    case "stop":
      teardownSessionInternal(sendStopPacket: false)
      return true

    default:
      return false
    }
  }

  private func teardownSessionInternal(sendStopPacket: Bool) {
    stateLock.lock()
    let wasNative = nativeMoonlightActive || nativeHasLiConnection
    stateLock.unlock()

    if sendStopPacket && !wasNative {
      _ = sendControlJson(["op": "stop"])
    }

    stateLock.lock()
    sessionGeneration &+= 1
    let oldSource = acceptSource
    acceptSource = nil
    let oldServerFd = serverFd
    serverFd = -1
    let oldClientFd = clientFd
    clientFd = -1
    let oldTextureId = textureId
    textureId = nil
    let oldTexture = videoTexture
    videoTexture = nil
    authToken = ""
    let oldPipeline = nativePipeline
    nativePipeline = nil
    nativeMoonlightActive = false
    let needStopLi = nativeHasLiConnection
    stateLock.unlock()

    if needStopLi {
      ActiveFlutterMoonlightBridge.shared.lock.lock()
      if ActiveFlutterMoonlightBridge.shared.plugin === self {
        ActiveFlutterMoonlightBridge.shared.pipeline = nil
        ActiveFlutterMoonlightBridge.shared.plugin = nil
      }
      ActiveFlutterMoonlightBridge.shared.lock.unlock()

      LiInterruptConnection()
      moonlightQueue.async { [weak self] in
        LiStopConnection()
        self?.stateLock.lock()
        self?.nativeHasLiConnection = false
        self?.stateLock.unlock()
      }
    }

    oldPipeline?.cleanupAudio()
    oldPipeline?.cleanupVideo()

    if oldClientFd >= 0 {
      _ = Darwin.shutdown(oldClientFd, SHUT_RDWR)
      Darwin.close(oldClientFd)
    }

    if let source = oldSource {
      source.cancel()
    } else if oldServerFd >= 0 {
      Darwin.close(oldServerFd)
    }

    oldTexture?.reset()

    if let tid = oldTextureId {
      if Thread.isMainThread {
        textureRegistry.unregisterTexture(tid)
      } else {
        DispatchQueue.main.async { [textureRegistry] in
          textureRegistry.unregisterTexture(tid)
        }
      }
    }
  }

  // MARK: - Loopback TCP Server & Binary Protocol

  private func startLoopbackServer() -> (Int32, UInt16)? {
    let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else { return nil }

    var yes: Int32 = 1
    _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
    _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))

    var addr = sockaddr_in()
    addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = 0
    addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

    let bindResult = withUnsafePointer(to: &addr) { ptr -> Int32 in
      ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
        Darwin.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
      }
    }
    guard bindResult == 0 else {
      Darwin.close(fd)
      return nil
    }

    guard Darwin.listen(fd, 4) == 0 else {
      Darwin.close(fd)
      return nil
    }

    var boundAddr = sockaddr_in()
    var boundLen = socklen_t(MemoryLayout<sockaddr_in>.size)
    let nameResult = withUnsafeMutablePointer(to: &boundAddr) { ptr -> Int32 in
      ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
        Darwin.getsockname(fd, sockPtr, &boundLen)
      }
    }
    guard nameResult == 0 else {
      Darwin.close(fd)
      return nil
    }

    let port = UInt16(bigEndian: boundAddr.sin_port)
    return (fd, port)
  }

  private func acceptIncomingConnection(expectedGeneration: UInt64, listenFd: Int32) {
    var peerAddr = sockaddr_in()
    var peerLen = socklen_t(MemoryLayout<sockaddr_in>.size)
    let acceptedFd = withUnsafeMutablePointer(to: &peerAddr) { ptr -> Int32 in
      ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
        Darwin.accept(listenFd, sockPtr, &peerLen)
      }
    }
    guard acceptedFd >= 0 else { return }

    var yes: Int32 = 1
    _ = setsockopt(acceptedFd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
    _ = setsockopt(acceptedFd, IPPROTO_TCP, TCP_NODELAY, &yes, socklen_t(MemoryLayout<Int32>.size))

    stateLock.lock()
    let isCurrent = (sessionGeneration == expectedGeneration)
    let expectedToken = authToken
    stateLock.unlock()

    guard isCurrent, !expectedToken.isEmpty else {
      Darwin.close(acceptedFd)
      return
    }

    readerQueue.async { [weak self] in
      self?.handleClientConnection(
        fd: acceptedFd,
        expectedGeneration: expectedGeneration,
        expectedToken: expectedToken
      )
    }
  }

  private func handleClientConnection(
    fd: Int32,
    expectedGeneration: UInt64,
    expectedToken: String
  ) {
    guard let authLine = readLine(fd: fd, maxBytes: 256) else {
      Darwin.close(fd)
      return
    }

    let expectedLine = "AUTH \(expectedToken)"
    guard constantTimeEquals(authLine, expectedLine) else {
      Darwin.close(fd)
      return
    }

    guard writeAll(fd: fd, bytes: Array("OK\n".utf8)) else {
      Darwin.close(fd)
      return
    }

    stateLock.lock()
    if sessionGeneration != expectedGeneration {
      stateLock.unlock()
      Darwin.close(fd)
      return
    }
    let previousClient = clientFd
    clientFd = fd
    stateLock.unlock()

    if previousClient >= 0 {
      _ = Darwin.shutdown(previousClient, SHUT_RDWR)
      Darwin.close(previousClient)
    }

    emitEvent(["type": "connected"])

    var header = [UInt8](repeating: 0, count: 9)
    var payloadBuffer = [UInt8]()
    var disconnectReason = "eof"

    while true {
      let headerOk = header.withUnsafeMutableBytes { raw -> Bool in
        guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return false }
        return readExact(fd: fd, into: base, count: 9)
      }
      if !headerOk {
        disconnectReason = "closed"
        break
      }

      if header[0] != 0x4E || header[1] != 0x44 || header[2] != 0x46 || header[3] != 0x52 {
        disconnectReason = "invalid_magic"
        break
      }

      let kind = header[4]
      let payloadLen = Int(readUInt32LE(header, offset: 5))
      if payloadLen < 0 || payloadLen > Self.maxPayloadBytes {
        disconnectReason = "invalid_payload_length"
        break
      }

      if payloadBuffer.count < payloadLen {
        payloadBuffer = [UInt8](repeating: 0, count: payloadLen)
      }

      if payloadLen > 0 {
        let bodyOk = payloadBuffer.withUnsafeMutableBytes { raw -> Bool in
          guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return false }
          return readExact(fd: fd, into: base, count: payloadLen)
        }
        if !bodyOk {
          disconnectReason = "truncated_payload"
          break
        }
      }

      stateLock.lock()
      let stillActive = (sessionGeneration == expectedGeneration)
      let currentTexture = videoTexture
      let currentTextureId = textureId
      stateLock.unlock()

      if !stillActive {
        disconnectReason = "session_closed"
        break
      }

      if kind == 1 {
        if payloadLen >= 12, let texture = currentTexture, let tid = currentTextureId {
          let width = Int(readUInt32LE(payloadBuffer, offset: 0))
          let height = Int(readUInt32LE(payloadBuffer, offset: 4))
          let stride = Int(readUInt32LE(payloadBuffer, offset: 8))
          let required = 12 + height * stride
          if width > 0 && width <= 16384 && height > 0 && height <= 16384 && stride >= width * 4
            && payloadLen >= required
          {
            let updated = payloadBuffer.withUnsafeBytes { raw -> Bool in
              guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                return false
              }
              return texture.updateBGRA(
                width: width,
                height: height,
                stride: stride,
                pixels: base.advanced(by: 12)
              )
            }
            if updated {
              DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                self.stateLock.lock()
                let valid = (self.sessionGeneration == expectedGeneration && self.textureId == tid)
                self.stateLock.unlock()
                if valid {
                  self.textureRegistry.textureFrameAvailable(tid)
                }
              }
            }
          }
        }
      } else if kind == 2 {
        let jsonData = Data(payloadBuffer[0..<payloadLen])
        if let jsonString = String(data: jsonData, encoding: .utf8) {
          var eventPayload: [String: Any] = [
            "type": "telemetry",
            "json": jsonString,
          ]
          if let parsed = try? JSONSerialization.jsonObject(with: jsonData, options: []),
            let dict = parsed as? [String: Any]
          {
            eventPayload["data"] = dict
          }
          emitEvent(eventPayload)
        }
      }
    }

    var shouldEmitDisconnect = false
    stateLock.lock()
    if clientFd == fd {
      clientFd = -1
      shouldEmitDisconnect = (sessionGeneration == expectedGeneration)
    }
    stateLock.unlock()

    Darwin.close(fd)

    if shouldEmitDisconnect {
      emitEvent([
        "type": "disconnected",
        "reason": disconnectReason,
      ])
    }
  }

  private func sendControlJson(_ payload: [String: Any]) -> Bool {
    guard JSONSerialization.isValidJSONObject(payload),
      let jsonData = try? JSONSerialization.data(withJSONObject: payload, options: [])
    else {
      return false
    }

    stateLock.lock()
    let fd = clientFd
    stateLock.unlock()
    guard fd >= 0 else { return false }

    let bodyLen = UInt32(jsonData.count)
    var packet = [UInt8]()
    packet.reserveCapacity(9 + jsonData.count)
    packet.append(0x4E)
    packet.append(0x44)
    packet.append(0x46)
    packet.append(0x52)
    packet.append(0x03)
    packet.append(UInt8(bodyLen & 0xFF))
    packet.append(UInt8((bodyLen >> 8) & 0xFF))
    packet.append(UInt8((bodyLen >> 16) & 0xFF))
    packet.append(UInt8((bodyLen >> 24) & 0xFF))
    packet.append(contentsOf: jsonData)

    writeLock.lock()
    defer { writeLock.unlock() }
    return writeAll(fd: fd, bytes: packet)
  }

  private func emitEvent(_ event: [String: Any]) {
    DispatchQueue.main.async { [weak self] in
      guard let self = self else { return }
      self.stateLock.lock()
      let sink = self.eventSink
      self.stateLock.unlock()
      sink?(event)
    }
  }

  // MARK: - Socket & Crypto Helpers

  private func decodeHexBytes(_ hex: String) -> [UInt8] {
    let chars = Array(hex.trimmingCharacters(in: .whitespacesAndNewlines))
    guard chars.count % 2 == 0 else { return [] }
    var out = [UInt8]()
    out.reserveCapacity(chars.count / 2)
    var i = 0
    while i < chars.count {
      guard let byte = UInt8(String(chars[i...(i + 1)]), radix: 16) else { return [] }
      out.append(byte)
      i += 2
    }
    return out
  }

  private func generateRandomHexToken(byteCount: Int) -> String? {
    var bytes = [UInt8](repeating: 0, count: byteCount)
    let status = SecRandomCopyBytes(kSecRandomDefault, byteCount, &bytes)
    guard status == errSecSuccess else { return nil }
    return bytes.map { String(format: "%02x", $0) }.joined()
  }

  private func constantTimeEquals(_ a: String, _ b: String) -> Bool {
    let aBytes = Array(a.utf8)
    let bBytes = Array(b.utf8)
    if aBytes.count != bBytes.count {
      return false
    }
    var diff: UInt8 = 0
    for i in 0..<aBytes.count {
      diff |= aBytes[i] ^ bBytes[i]
    }
    return diff == 0
  }

  private func readLine(fd: Int32, maxBytes: Int) -> String? {
    var buffer = [UInt8]()
    buffer.reserveCapacity(64)
    var ch: UInt8 = 0
    while buffer.count < maxBytes {
      let n = Darwin.recv(fd, &ch, 1, 0)
      if n == 0 {
        return nil
      }
      if n < 0 {
        if errno == EINTR { continue }
        return nil
      }
      if ch == 0x0A {
        break
      }
      if ch != 0x0D {
        buffer.append(ch)
      }
    }
    return String(bytes: buffer, encoding: .utf8)
  }

  private func readExact(fd: Int32, into dst: UnsafeMutablePointer<UInt8>, count: Int) -> Bool {
    var offset = 0
    while offset < count {
      let n = Darwin.recv(fd, dst.advanced(by: offset), count - offset, 0)
      if n == 0 {
        return false
      }
      if n < 0 {
        if errno == EINTR { continue }
        return false
      }
      offset += n
    }
    return true
  }

  private func writeAll(fd: Int32, bytes: [UInt8]) -> Bool {
    return bytes.withUnsafeBytes { raw -> Bool in
      guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return false }
      var offset = 0
      while offset < bytes.count {
        let n = Darwin.send(fd, base.advanced(by: offset), bytes.count - offset, 0)
        if n <= 0 {
          if n < 0 && errno == EINTR { continue }
          return false
        }
        offset += n
      }
      return true
    }
  }

  private func readUInt32LE(_ bytes: [UInt8], offset: Int) -> UInt32 {
    return UInt32(bytes[offset])
      | (UInt32(bytes[offset + 1]) << 8)
      | (UInt32(bytes[offset + 2]) << 16)
      | (UInt32(bytes[offset + 3]) << 24)
  }
}
