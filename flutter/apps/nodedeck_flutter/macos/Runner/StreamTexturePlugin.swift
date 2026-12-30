import Cocoa
import CoreVideo
import Darwin
import FlutterMacOS
import Security

/// Thread-safe double/pool-buffered BGRA pixel buffer provider for Flutter's
/// native macOS `FlutterTexture` compositor.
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
        memcpy(dstPtr.advanced(by: row * dstStride), pixels.advanced(by: row * stride), copyRowBytes)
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

/// Native macOS `FlutterTexture` bridge implementing the NodeDeck loopback
/// binary texture pipe (`NDFR` framing + `AUTH <token>\n` handshake).
final class StreamTexturePlugin: NSObject, FlutterPlugin, FlutterStreamHandler {
  private static let methodChannelName = "com.nodedeck.app/stream_texture"
  private static let eventChannelName = "com.nodedeck.app/stream_texture/events"
  private static let maxPayloadBytes: Int = 128 * 1024 * 1024

  private let textureRegistry: FlutterTextureRegistry
  private let acceptQueue = DispatchQueue(label: "com.nodedeck.stream_texture.accept", qos: .userInteractive)
  private let readerQueue = DispatchQueue(label: "com.nodedeck.stream_texture.reader", qos: .userInteractive, attributes: .concurrent)
  private let writeQueue = DispatchQueue(label: "com.nodedeck.stream_texture.write", qos: .userInteractive)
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
  private var pointerLocked: Bool = false
  private var cursorHidden: Bool = false
  private var mouseDeltaMonitor: Any?
  private var resignObserver: NSObjectProtocol?

  init(textureRegistry: FlutterTextureRegistry) {
    self.textureRegistry = textureRegistry
    super.init()
  }

  deinit {
    teardownSessionInternal(sendStopPacket: false)
  }

  static func register(with registrar: FlutterPluginRegistrar) {
    let instance = StreamTexturePlugin(textureRegistry: registrar.textures)

    let methodChannel = FlutterMethodChannel(
      name: methodChannelName,
      binaryMessenger: registrar.messenger
    )
    registrar.addMethodCallDelegate(instance, channel: methodChannel)

    let eventChannel = FlutterEventChannel(
      name: eventChannelName,
      binaryMessenger: registrar.messenger
    )
    eventChannel.setStreamHandler(instance)
  }

  // MARK: - FlutterStreamHandler

  func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? {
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
    case "setPointerLock":
      let locked = ((call.arguments as? [String: Any])?["locked"] as? Bool) ?? false
      DispatchQueue.main.async { [weak self] in
        guard let self = self else {
          result(false)
          return
        }
        self.setPointerLockOnMain(locked, emitEvent: false)
        result(self.pointerLocked)
      }
    case "sendInput":
      guard let args = call.arguments as? [String: Any] else {
        result(FlutterError(code: "INVALID_ARGS", message: "sendInput expects a map argument", details: nil))
        return
      }
      sendControlJsonAsync(args)
      result(true)
    case "destroySession":
      if let args = call.arguments as? [String: Any],
        let reqTid = (args["textureId"] as? NSNumber)?.int64Value
      {
        stateLock.lock()
        let curTid = textureId
        stateLock.unlock()
        if let curTid, curTid != reqTid {
          result(true)
          return
        }
      }
      teardownSessionInternal(sendStopPacket: true)
      result(true)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private func handleCreateSession(result: @escaping FlutterResult) {
    teardownSessionInternal(sendStopPacket: false)

    guard let token = generateRandomHexToken(byteCount: 16) else {
      result(FlutterError(code: "RNG_FAILED", message: "Failed to generate session token", details: nil))
      return
    }

    guard let (listenFd, boundPort) = startLoopbackServer() else {
      result(FlutterError(code: "SOCKET_FAILED", message: "Failed to bind loopback texture socket", details: nil))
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
      source.resume()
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

  private func setPointerLockOnMain(_ locked: Bool, emitEvent: Bool) {
    if locked {
      if pointerLocked { return }
      pointerLocked = true
      CGAssociateMouseAndMouseCursorPosition(boolean_t(0))
      if !cursorHidden {
        NSCursor.hide()
        cursorHidden = true
      }
      if mouseDeltaMonitor == nil {
        mouseDeltaMonitor = NSEvent.addLocalMonitorForEvents(
          matching: [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged]
        ) { [weak self] event in
          guard let self = self, self.pointerLocked else { return event }
          let dx = Int(event.deltaX.rounded())
          let dy = Int(event.deltaY.rounded())
          if dx != 0 || dy != 0 {
            self.sendControlJsonAsync(["op": "mouse_rel", "dx": dx, "dy": dy])
          }
          return event
        }
      }
      if resignObserver == nil {
        resignObserver = NotificationCenter.default.addObserver(
          forName: NSApplication.didResignActiveNotification,
          object: nil,
          queue: .main
        ) { [weak self] _ in
          self?.setPointerLockOnMain(false, emitEvent: true)
        }
      }
    } else {
      let wasLocked = pointerLocked
      pointerLocked = false
      if let monitor = mouseDeltaMonitor {
        NSEvent.removeMonitor(monitor)
        mouseDeltaMonitor = nil
      }
      if let obs = resignObserver {
        NotificationCenter.default.removeObserver(obs)
        resignObserver = nil
      }
      CGAssociateMouseAndMouseCursorPosition(boolean_t(1))
      if cursorHidden {
        NSCursor.unhide()
        cursorHidden = false
      }
      if emitEvent && wasLocked {
        stateLock.lock()
        let gen = sessionGeneration
        stateLock.unlock()
        self.emitEvent(["type": "pointer_lock", "locked": false], expectedGeneration: gen)
      }
    }
  }

  private func teardownSessionInternal(sendStopPacket: Bool) {
    if Thread.isMainThread {
      setPointerLockOnMain(false, emitEvent: false)
    } else {
      DispatchQueue.main.async { [weak self] in
        self?.setPointerLockOnMain(false, emitEvent: false)
      }
    }
    if sendStopPacket {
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
    stateLock.unlock()

    if oldClientFd >= 0 {
      // Unblock reader thread via shutdown only; handleClientConnection owns the single Darwin.close(fd).
      _ = Darwin.shutdown(oldClientFd, SHUT_RDWR)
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
    // Bound auth handshake read to 5s so a stalled local connection can never hang indefinitely.
    var authTv = timeval(tv_sec: 5, tv_usec: 0)
    _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &authTv, socklen_t(MemoryLayout<timeval>.size))

    guard let authLine = readLine(fd: fd, maxBytes: 256) else {
      Darwin.close(fd)
      return
    }

    let expectedLine = "AUTH \(expectedToken)"
    guard constantTimeEquals(authLine, expectedLine) else {
      Darwin.close(fd)
      return
    }

    // Clear receive timeout for long-lived video stream; bound send timeout to 250ms.
    var zeroTv = timeval(tv_sec: 0, tv_usec: 0)
    _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &zeroTv, socklen_t(MemoryLayout<timeval>.size))
    var sendTv = timeval(tv_sec: 0, tv_usec: 250_000)
    _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &sendTv, socklen_t(MemoryLayout<timeval>.size))

    guard writeAll(fd: fd, bytes: Array("OK\n".utf8)) else {
      Darwin.close(fd)
      return
    }

    writeLock.lock()
    stateLock.lock()
    if sessionGeneration != expectedGeneration {
      stateLock.unlock()
      writeLock.unlock()
      Darwin.close(fd)
      return
    }
    let previousClient = clientFd
    clientFd = fd
    stateLock.unlock()
    writeLock.unlock()

    if previousClient >= 0 {
      // Unblock the previous reader thread via shutdown only; its own exit path closes previousClient once.
      _ = Darwin.shutdown(previousClient, SHUT_RDWR)
    }

    emitEvent(["type": "connected"], expectedGeneration: expectedGeneration)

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

      // Verify "NDFR" magic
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
        // BGRA Video Frame: [u32 width][u32 height][u32 stride][pixels]
        if payloadLen >= 12, let texture = currentTexture, let tid = currentTextureId {
          let width = Int(readUInt32LE(payloadBuffer, offset: 0))
          let height = Int(readUInt32LE(payloadBuffer, offset: 4))
          let stride = Int(readUInt32LE(payloadBuffer, offset: 8))
          if width > 0 && width <= 16384 && height > 0 && height <= 16384
            && stride >= width * 4 && stride <= 16384 * 8
          {
            let (pixelBytes, mulOverflow) = height.multipliedReportingOverflow(by: stride)
            let (required, addOverflow) = pixelBytes.addingReportingOverflow(12)
            if !mulOverflow && !addOverflow && payloadLen >= required {
              let updated = payloadBuffer.withUnsafeBytes { raw -> Bool in
                guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return false }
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
        }
      } else if kind == 2 {
        // JSON Telemetry
        let jsonData = Data(payloadBuffer[0..<payloadLen])
        if let jsonString = String(data: jsonData, encoding: .utf8) {
          var eventPayload: [String: Any] = [
            "type": "telemetry",
            "json": jsonString,
          ]
          if let parsed = try? JSONSerialization.jsonObject(with: jsonData, options: []),
             let dict = parsed as? [String: Any] {
            eventPayload["data"] = dict
          }
          emitEvent(eventPayload, expectedGeneration: expectedGeneration)
        }
      }
    }

    var shouldEmitDisconnect = false
    // Acquire writeLock before closing fd so no concurrent sendControlJson can write to a closed/reused FD.
    writeLock.lock()
    stateLock.lock()
    if clientFd == fd {
      clientFd = -1
      shouldEmitDisconnect = (sessionGeneration == expectedGeneration)
    }
    stateLock.unlock()
    Darwin.close(fd)
    writeLock.unlock()

    if shouldEmitDisconnect {
      emitEvent([
        "type": "disconnected",
        "reason": disconnectReason,
      ], expectedGeneration: expectedGeneration)
    }
  }

  private func sendControlJsonAsync(_ payload: [String: Any]) {
    guard JSONSerialization.isValidJSONObject(payload),
          let jsonData = try? JSONSerialization.data(withJSONObject: payload, options: []) else {
      return
    }
    let packet = Self.buildControlPacket(jsonData: jsonData)
    writeQueue.async { [weak self] in
      self?.sendControlPacketSync(packet)
    }
  }

  @discardableResult
  private func sendControlJson(_ payload: [String: Any]) -> Bool {
    guard JSONSerialization.isValidJSONObject(payload),
          let jsonData = try? JSONSerialization.data(withJSONObject: payload, options: []) else {
      return false
    }
    let packet = Self.buildControlPacket(jsonData: jsonData)
    return sendControlPacketSync(packet)
  }

  private static func buildControlPacket(jsonData: Data) -> [UInt8] {
    let bodyLen = UInt32(jsonData.count)
    var packet = [UInt8]()
    packet.reserveCapacity(9 + jsonData.count)
    packet.append(0x4E) // 'N'
    packet.append(0x44) // 'D'
    packet.append(0x46) // 'F'
    packet.append(0x52) // 'R'
    packet.append(0x03) // kind = 3 (control / input)
    packet.append(UInt8(bodyLen & 0xFF))
    packet.append(UInt8((bodyLen >> 8) & 0xFF))
    packet.append(UInt8((bodyLen >> 16) & 0xFF))
    packet.append(UInt8((bodyLen >> 24) & 0xFF))
    packet.append(contentsOf: jsonData)
    return packet
  }

  @discardableResult
  private func sendControlPacketSync(_ packet: [UInt8]) -> Bool {
    writeLock.lock()
    defer { writeLock.unlock() }
    stateLock.lock()
    let fd = clientFd
    stateLock.unlock()
    guard fd >= 0 else { return false }
    return writeAll(fd: fd, bytes: packet)
  }

  private func emitEvent(_ event: [String: Any], expectedGeneration: UInt64) {
    DispatchQueue.main.async { [weak self] in
      guard let self = self else { return }
      self.stateLock.lock()
      let valid = (self.sessionGeneration == expectedGeneration)
      let sink = valid ? self.eventSink : nil
      self.stateLock.unlock()
      sink?(event)
    }
  }

  // MARK: - Socket & Crypto Helpers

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
      if ch == 0x0A { // '\n'
        break
      }
      if ch != 0x0D { // ignore '\r'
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
