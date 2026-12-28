import CMoonlightCommon
import CoreVideo
import Darwin
import Foundation

// MARK: - NDFR Binary Wire Protocol

public enum TexturePipePacketKind: UInt8, Sendable {
    case videoFrame = 1
    case telemetry = 2
    case inputEvent = 3
}

public struct TextureTelemetryPayload: Codable, Equatable, Sendable {
    public let fps: Double
    public let rttMs: Double
    public let decodeMs: Double
    public let bitrateMbps: Double
    public let codec: String
    public let width: Int
    public let height: Int
    public let dropped: Int

    enum CodingKeys: String, CodingKey {
        case fps
        case rttMs = "rtt_ms"
        case decodeMs = "decode_ms"
        case bitrateMbps = "bitrate_mbps"
        case codec
        case width
        case height
        case dropped
    }

    public init(
        fps: Double,
        rttMs: Double,
        decodeMs: Double,
        bitrateMbps: Double,
        codec: String,
        width: Int,
        height: Int,
        dropped: Int
    ) {
        self.fps = fps
        self.rttMs = rttMs
        self.decodeMs = decodeMs
        self.bitrateMbps = bitrateMbps
        self.codec = codec
        self.width = width
        self.height = height
        self.dropped = dropped
    }
}

public enum TexturePipeFraming {
    public static let magic: [UInt8] = [0x4E, 0x44, 0x46, 0x52] // "NDFR"
    public static let headerSize = 9
    public static let videoMetaSize = 12
    public static let maxIncomingPayloadBytes = 1_048_576 // 1 MiB

    /// Encodes the 9-byte NDFR header: [4B "NDFR"][1B kind][4B uint32 LE payloadLen].
    public static func encodeHeader(kind: TexturePipePacketKind, payloadLength: UInt32) -> [UInt8] {
        var leLen = payloadLength.littleEndian
        var header = [UInt8](repeating: 0, count: headerSize)
        header[0] = magic[0]
        header[1] = magic[1]
        header[2] = magic[2]
        header[3] = magic[3]
        header[4] = kind.rawValue
        withUnsafeBytes(of: &leLen) { src in
            header[5] = src[0]
            header[6] = src[1]
            header[7] = src[2]
            header[8] = src[3]
        }
        return header
    }

    /// Encodes the 21-byte video frame prefix: [9B NDFR header][u32 LE width][u32 LE height][u32 LE bytesPerRow].
    public static func encodeVideoFramePrefix(
        width: UInt32,
        height: UInt32,
        bytesPerRow: UInt32,
        pixelByteCount: UInt32
    ) -> [UInt8] {
        let payloadLen = UInt32(videoMetaSize) &+ pixelByteCount
        var out = encodeHeader(kind: .videoFrame, payloadLength: payloadLen)
        out.reserveCapacity(headerSize + videoMetaSize)

        var leW = width.littleEndian
        var leH = height.littleEndian
        var leBpr = bytesPerRow.littleEndian
        withUnsafeBytes(of: &leW) { out.append(contentsOf: $0) }
        withUnsafeBytes(of: &leH) { out.append(contentsOf: $0) }
        withUnsafeBytes(of: &leBpr) { out.append(contentsOf: $0) }
        return out
    }

    /// Decodes a 9-byte NDFR header, returning `(kind, payloadLength)` or `nil` if magic is invalid.
    public static func decodeHeader(_ bytes: [UInt8]) -> (kind: UInt8, payloadLength: UInt32)? {
        guard bytes.count >= headerSize else { return nil }
        guard bytes[0] == magic[0],
              bytes[1] == magic[1],
              bytes[2] == magic[2],
              bytes[3] == magic[3]
        else {
            return nil
        }
        let kind = bytes[4]
        let len: UInt32 =
            UInt32(bytes[5])
            | (UInt32(bytes[6]) << 8)
            | (UInt32(bytes[7]) << 16)
            | (UInt32(bytes[8]) << 24)
        return (kind, len)
    }
}

// MARK: - Texture Pipe Error

public enum TexturePipeError: Error, CustomStringConvertible, Sendable {
    case socketCreateFailed(Int32)
    case connectFailed(port: UInt16, errno: Int32)
    case authWriteFailed(Int32)
    case authReadFailed(String)
    case authRejected(String)

    public var description: String {
        switch self {
        case .socketCreateFailed(let err):
            return "Failed to create TCP socket (errno \(err): \(String(cString: strerror(err))))"
        case .connectFailed(let port, let err):
            return "Failed to connect to 127.0.0.1:\(port) (errno \(err): \(String(cString: strerror(err))))"
        case .authWriteFailed(let err):
            return "Failed to send AUTH handshake (errno \(err): \(String(cString: strerror(err))))"
        case .authReadFailed(let detail):
            return "Failed to read AUTH response: \(detail)"
        case .authRejected(let response):
            return "Texture server rejected AUTH handshake (got '\(response)', expected 'OK')"
        }
    }
}

// MARK: - Loopback Texture Pipe Client (BGRA Frames + Telemetry + Input Events)

final class StreamTexturePipeClient: @unchecked Sendable {
    let port: UInt16
    let token: String

    private let stateLock = NSLock()
    private var sockFd: Int32 = -1
    private var fdRefCount: Int = 0
    private var ownerReleasedFd: Bool = true
    private var isConnected: Bool = false
    private var hasNotifiedStop: Bool = false

    private var pendingFrame: CVPixelBuffer?
    private var pendingTelemetry: Data?
    private var isDrainScheduled: Bool = false
    private var droppedFrameCounter: Int = 0
    private var fallbackVideoWidth: Int = 1920
    private var fallbackVideoHeight: Int = 1080

    private let sendQueue = DispatchQueue(
        label: "com.nodedeck.streamcli.texturepipe.send",
        qos: .userInteractive
    )
    private let recvQueue = DispatchQueue(
        label: "com.nodedeck.streamcli.texturepipe.recv",
        qos: .userInteractive
    )

    var onStopRequested: (@Sendable () -> Void)?
    var onMuteChanged: (@Sendable (Bool) -> Void)?
    var onCtrlAltDel: (@Sendable () -> Void)?

    init(port: UInt16, token: String, initialWidth: Int = 1920, initialHeight: Int = 1080) {
        self.port = port
        self.token = token
        self.fallbackVideoWidth = max(1, initialWidth)
        self.fallbackVideoHeight = max(1, initialHeight)
    }

    deinit {
        close()
    }

    var droppedFrames: Int {
        stateLock.withLock { droppedFrameCounter }
    }

    func updateVideoDimensions(width: Int, height: Int) {
        guard width > 0, height > 0 else { return }
        stateLock.withLock {
            fallbackVideoWidth = width
            fallbackVideoHeight = height
        }
    }

    /// Connects to `127.0.0.1:<port>`, sends `AUTH <token>\n`, and requires `OK\n`.
    func connectAndAuthenticate(timeoutSeconds: Int = 5) throws {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard fd >= 0 else {
            throw TexturePipeError.socketCreateFailed(errno)
        }

        var cleanupOnError = true
        defer {
            if cleanupOnError {
                Darwin.close(fd)
            }
        }

        // Prevent SIGPIPE crashes on broken loopback pipe.
        var noSigPipe: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        // Disable Nagle's algorithm for minimal frame/input latency.
        var noDelay: Int32 = 1
        _ = setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &noDelay, socklen_t(MemoryLayout<Int32>.size))

        // Generous 4 MiB send buffer for smooth 1080p/4K BGRA bursts over loopback.
        var sendBufSize: Int32 = 4 * 1024 * 1024
        _ = setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &sendBufSize, socklen_t(MemoryLayout<Int32>.size))

        // Bound handshake connect/read/write wait so bad ports fail fast.
        var handshakeTimeout = timeval(tv_sec: timeoutSeconds, tv_usec: 0)
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &handshakeTimeout, socklen_t(MemoryLayout<timeval>.size))
        _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &handshakeTimeout, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let connectRC: Int32 = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connectRC == 0 else {
            throw TexturePipeError.connectFailed(port: port, errno: errno)
        }

        let authLine = "AUTH \(token)\n"
        let authBytes = Array(authLine.utf8)
        let writeOK = authBytes.withUnsafeBytes { raw in
            Self.writeAll(fd: fd, base: raw.baseAddress!, count: raw.count)
        }
        guard writeOK else {
            throw TexturePipeError.authWriteFailed(errno)
        }

        let responseLine = try Self.readLine(fd: fd, maxBytes: 256)
        guard responseLine == "OK" else {
            throw TexturePipeError.authRejected(responseLine)
        }

        // Clear receive timeout for long-lived blocking input reader loop; keep 5s send timeout.
        var zeroTimeout = timeval(tv_sec: 0, tv_usec: 0)
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &zeroTimeout, socklen_t(MemoryLayout<timeval>.size))

        cleanupOnError = false
        stateLock.withLock {
            self.sockFd = fd
            self.fdRefCount = 1
            self.ownerReleasedFd = false
            self.isConnected = true
            self.hasNotifiedStop = false
            self.droppedFrameCounter = 0
        }
    }

    /// Starts the background reader loop for incoming `kind = 3` JSON input/control packets.
    func startReceiving() {
        guard let fd = retainFdIfConnected() else { return }
        recvQueue.async { [weak self] in
            defer { self?.releaseFd() }
            self?.receiveLoop(fd: fd)
        }
    }

    /// Enqueues a decoded BGRA `CVPixelBuffer` for non-blocking loopback transmission.
    /// Drops the oldest unstarted frame if the socket is temporarily backed up so decoder latency never grows.
    func enqueueFrame(_ pixelBuffer: CVPixelBuffer) {
        let shouldSchedule: Bool = stateLock.withLock {
            guard isConnected else { return false }
            if pendingFrame != nil {
                droppedFrameCounter += 1
            }
            pendingFrame = pixelBuffer
            if !isDrainScheduled {
                isDrainScheduled = true
                return true
            }
            return false
        }

        if shouldSchedule {
            sendQueue.async { [weak self] in
                self?.drainSendQueue()
            }
        }
    }

    /// Enqueues a `kind = 2` JSON telemetry snapshot on the same serialized send queue.
    func enqueueTelemetry(_ telemetry: TextureTelemetryPayload) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let jsonData = try? encoder.encode(telemetry) else { return }

        let shouldSchedule: Bool = stateLock.withLock {
            guard isConnected else { return false }
            pendingTelemetry = jsonData
            if !isDrainScheduled {
                isDrainScheduled = true
                return true
            }
            return false
        }

        if shouldSchedule {
            sendQueue.async { [weak self] in
                self?.drainSendQueue()
            }
        }
    }

    /// Shuts down the loopback socket and clears queued frames cleanly (idempotent & thread-safe).
    func close() {
        var fdToShutdown: Int32 = -1
        var fdToClose: Int32 = -1

        stateLock.withLock {
            isConnected = false
            pendingFrame = nil
            pendingTelemetry = nil
            if sockFd >= 0 && !ownerReleasedFd {
                ownerReleasedFd = true
                fdToShutdown = sockFd
                fdRefCount -= 1
                if fdRefCount <= 0 {
                    fdToClose = sockFd
                    sockFd = -1
                }
            }
        }

        if fdToShutdown >= 0 {
            _ = Darwin.shutdown(fdToShutdown, SHUT_RDWR)
        }
        if fdToClose >= 0 {
            Darwin.close(fdToClose)
        }
    }

    // MARK: - FD Reference Counting (Zero FD-Reuse Races)

    private func retainFdIfConnected() -> Int32? {
        stateLock.withLock {
            guard isConnected, sockFd >= 0 else { return nil }
            fdRefCount += 1
            return sockFd
        }
    }

    private func releaseFd() {
        var fdToClose: Int32 = -1
        stateLock.withLock {
            guard sockFd >= 0 else { return }
            fdRefCount -= 1
            if fdRefCount <= 0 {
                fdToClose = sockFd
                sockFd = -1
            }
        }
        if fdToClose >= 0 {
            Darwin.close(fdToClose)
        }
    }

    // MARK: - Serialized Non-Blocking Send Queue

    private func drainSendQueue() {
        guard let fd = retainFdIfConnected() else {
            stateLock.withLock {
                pendingFrame = nil
                pendingTelemetry = nil
                isDrainScheduled = false
            }
            return
        }
        defer { releaseFd() }

        while true {
            let work: (telemetry: Data?, frame: CVPixelBuffer?) = stateLock.withLock {
                guard isConnected else {
                    pendingFrame = nil
                    pendingTelemetry = nil
                    isDrainScheduled = false
                    return (nil, nil)
                }
                let t = pendingTelemetry
                pendingTelemetry = nil
                let f = pendingFrame
                pendingFrame = nil
                if t == nil && f == nil {
                    isDrainScheduled = false
                }
                return (t, f)
            }

            if work.telemetry == nil && work.frame == nil {
                return
            }

            if let telemetry = work.telemetry {
                if !writePacket(fd: fd, kind: .telemetry, payload: telemetry) {
                    notifyStopOnce(reason: "Texture pipe write failed (telemetry)")
                    return
                }
            }

            if let frame = work.frame {
                if !writeVideoFrame(fd: fd, pixelBuffer: frame) {
                    notifyStopOnce(reason: "Texture pipe write failed (video frame)")
                    return
                }
            }
        }
    }

    private func writePacket(fd: Int32, kind: TexturePipePacketKind, payload: Data) -> Bool {
        let header = TexturePipeFraming.encodeHeader(kind: kind, payloadLength: UInt32(payload.count))
        let headerOK = header.withUnsafeBytes { raw in
            Self.writeAll(fd: fd, base: raw.baseAddress!, count: raw.count)
        }
        guard headerOK else { return false }
        guard !payload.isEmpty else { return true }
        return payload.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return true }
            return Self.writeAll(fd: fd, base: base, count: raw.count)
        }
    }

    private func writeVideoFrame(fd: Int32, pixelBuffer: CVPixelBuffer) -> Bool {
        let lockStatus = CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        guard lockStatus == kCVReturnSuccess else {
            return true // Skip unreadable frame without killing socket
        }
        defer {
            CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly)
        }

        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        guard width > 0, height > 0, bytesPerRow >= width * 4,
              let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer)
        else {
            return true
        }

        let pixelByteCount = bytesPerRow * height
        let prefix = TexturePipeFraming.encodeVideoFramePrefix(
            width: UInt32(width),
            height: UInt32(height),
            bytesPerRow: UInt32(bytesPerRow),
            pixelByteCount: UInt32(pixelByteCount)
        )

        let prefixOK = prefix.withUnsafeBytes { raw in
            Self.writeAll(fd: fd, base: raw.baseAddress!, count: raw.count)
        }
        guard prefixOK else { return false }

        return Self.writeAll(fd: fd, base: baseAddress, count: pixelByteCount)
    }

    // MARK: - Background Input / Control Reader Loop

    private func receiveLoop(fd: Int32) {
        var headerBuf = [UInt8](repeating: 0, count: TexturePipeFraming.headerSize)
        while true {
            let hdrOK = headerBuf.withUnsafeMutableBytes { raw in
                Self.readExact(fd: fd, base: raw.baseAddress!, count: TexturePipeFraming.headerSize)
            }
            guard hdrOK else {
                notifyStopOnce(reason: "Texture pipe closed by peer (EOF)")
                return
            }

            guard let (kindRaw, payloadLen) = TexturePipeFraming.decodeHeader(headerBuf) else {
                notifyStopOnce(reason: "Texture pipe invalid NDFR framing header")
                return
            }

            guard Int(payloadLen) <= TexturePipeFraming.maxIncomingPayloadBytes else {
                notifyStopOnce(reason: "Texture pipe payload too large (\(payloadLen) bytes)")
                return
            }

            var payload = Data(count: Int(payloadLen))
            if payloadLen > 0 {
                let bodyOK = payload.withUnsafeMutableBytes { raw in
                    Self.readExact(fd: fd, base: raw.baseAddress!, count: Int(payloadLen))
                }
                guard bodyOK else {
                    notifyStopOnce(reason: "Texture pipe EOF while reading payload")
                    return
                }
            }

            if kindRaw == TexturePipePacketKind.inputEvent.rawValue {
                handleIncomingInputPayload(payload)
            }
        }
    }

    private func notifyStopOnce(reason: String) {
        let shouldNotify: Bool = stateLock.withLock {
            let wasConnected = isConnected
            isConnected = false
            pendingFrame = nil
            pendingTelemetry = nil
            if hasNotifiedStop { return false }
            hasNotifiedStop = true
            return wasConnected
        }

        if shouldNotify {
            StreamStdout.writeLine("[nodedeck-stream] \(reason)")
            onStopRequested?()
        }
    }

    // MARK: - Input Event JSON Dispatcher -> CMoonlightCommon

    func handleIncomingInputPayload(_ payload: Data) {
        guard let obj = (try? JSONSerialization.jsonObject(with: payload)) as? [String: Any],
              let op = obj["op"] as? String
        else {
            return
        }

        switch op {
        case "mouse_abs":
            guard let x = Self.jsonDouble(obj["x"]), let y = Self.jsonDouble(obj["y"]) else { return }
            let (fbW, fbH) = stateLock.withLock { (fallbackVideoWidth, fallbackVideoHeight) }
            let rawW = Self.jsonInt(obj["w"]) ?? fbW
            let rawH = Self.jsonInt(obj["h"]) ?? fbH
            let refW = max(1, min(Int(Int16.max), rawW > 0 ? rawW : fbW))
            let refH = max(1, min(Int(Int16.max), rawH > 0 ? rawH : fbH))

            let px: Int
            let py: Int
            if x <= 1.0 && y <= 1.0 && x >= 0.0 && y >= 0.0 {
                // Normalized 0..1 float coordinates mapped into [0, refW - 1] x [0, refH - 1].
                px = max(0, min(refW - 1, Int((x * Double(refW - 1)).rounded())))
                py = max(0, min(refH - 1, Int((y * Double(refH - 1)).rounded())))
            } else {
                px = max(0, min(refW - 1, Int(x.rounded())))
                py = max(0, min(refH - 1, Int(y.rounded())))
            }

            LimelightLifecycle.shared.sendInput {
                _ = LiSendMousePositionEvent(
                    Int16(clamping: px),
                    Int16(clamping: py),
                    Int16(clamping: refW),
                    Int16(clamping: refH)
                )
            }

        case "mouse_rel":
            let dx = Int16(clamping: Int((Self.jsonDouble(obj["dx"]) ?? 0).rounded()))
            let dy = Int16(clamping: Int((Self.jsonDouble(obj["dy"]) ?? 0).rounded()))
            if dx != 0 || dy != 0 {
                LimelightLifecycle.shared.sendInput {
                    _ = LiSendMouseMoveEvent(dx, dy)
                }
            }

        case "mouse_btn":
            guard let button = Self.jsonInt(obj["button"]),
                  let down = Self.jsonBool(obj["down"])
            else { return }
            let mlButton: Int32
            switch button {
            case 1: mlButton = Int32(BUTTON_LEFT)
            case 2: mlButton = Int32(BUTTON_MIDDLE)
            case 3: mlButton = Int32(BUTTON_RIGHT)
            case 4: mlButton = Int32(BUTTON_X1)
            case 5: mlButton = Int32(BUTTON_X2)
            default: return
            }
            let action = Int8(down ? BUTTON_ACTION_PRESS : BUTTON_ACTION_RELEASE)
            LimelightLifecycle.shared.sendInput {
                _ = LiSendMouseButtonEvent(action, mlButton)
            }

        case "scroll":
            let dx = Int16(clamping: Int((Self.jsonDouble(obj["dx"]) ?? 0).rounded()))
            let dy = Int16(clamping: Int((Self.jsonDouble(obj["dy"]) ?? 0).rounded()))
            LimelightLifecycle.shared.sendInput {
                if dy != 0 {
                    _ = LiSendHighResScrollEvent(dy)
                }
                if dx != 0 {
                    _ = LiSendHighResHScrollEvent(dx)
                }
            }

        case "key":
            guard let vkInt = Self.jsonInt(obj["vk"]),
                  let down = Self.jsonBool(obj["down"])
            else { return }
            let rawVK = UInt16(truncatingIfNeeded: vkInt) & 0xFF
            var modByte = Int8(truncatingIfNeeded: Self.jsonInt(obj["mods"]) ?? 0)
            let explicitExt = Self.jsonBool(obj["extended"]) ?? false
            if explicitExt || StreamCanvasNSView.isExtendedVK(rawVK) {
                modByte |= Int8(MODIFIER_EXTENDED)
            }
            let encodedKey = Int16(bitPattern: 0x8000 | rawVK)
            let action = Int8(down ? KEY_ACTION_DOWN : KEY_ACTION_UP)
            LimelightLifecycle.shared.sendInput {
                _ = LiSendKeyboardEvent(encodedKey, action, modByte)
            }

        case "text":
            guard let text = obj["text"] as? String, !text.isEmpty else { return }
            let utf8 = Array(text.utf8)
            LimelightLifecycle.shared.sendInput {
                utf8.withUnsafeBufferPointer { buf in
                    buf.baseAddress?.withMemoryRebound(to: CChar.self, capacity: buf.count) { cPtr in
                        _ = LiSendUtf8TextEvent(cPtr, UInt32(buf.count))
                    }
                }
            }

        case "stop":
            notifyStopOnce(reason: "Received stop command over texture pipe")

        case "mute":
            if let muted = Self.jsonBool(obj["muted"]) {
                onMuteChanged?(muted)
            }

        case "ctrl_alt_del":
            onCtrlAltDel?()

        case "release_all":
            LimelightLifecycle.shared.releaseAllRemoteModifiers()

        default:
            break
        }
    }

    // MARK: - Low-Level POSIX Loopback I/O Helpers

    private static func writeAll(fd: Int32, base: UnsafeRawPointer, count: Int) -> Bool {
        var offset = 0
        while offset < count {
            let written = Darwin.write(fd, base.advanced(by: offset), count - offset)
            if written > 0 {
                offset += written
            } else if written < 0 && errno == EINTR {
                continue
            } else {
                return false
            }
        }
        return true
    }

    private static func readExact(fd: Int32, base: UnsafeMutableRawPointer, count: Int) -> Bool {
        var offset = 0
        while offset < count {
            let n = Darwin.read(fd, base.advanced(by: offset), count - offset)
            if n > 0 {
                offset += n
            } else if n < 0 && errno == EINTR {
                continue
            } else {
                return false
            }
        }
        return true
    }

    private static func readLine(fd: Int32, maxBytes: Int) throws -> String {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(16)
        var byte: UInt8 = 0
        while bytes.count < maxBytes {
            let n = Darwin.read(fd, &byte, 1)
            if n == 1 {
                if byte == 0x0A { // '\n'
                    if bytes.last == 0x0D { // strip optional '\r'
                        bytes.removeLast()
                    }
                    return String(decoding: bytes, as: UTF8.self)
                }
                bytes.append(byte)
            } else if n < 0 && errno == EINTR {
                continue
            } else if n == 0 {
                throw TexturePipeError.authReadFailed("EOF before newline")
            } else {
                throw TexturePipeError.authReadFailed("errno \(errno): \(String(cString: strerror(errno)))")
            }
        }
        throw TexturePipeError.authReadFailed("Response line exceeded \(maxBytes) bytes")
    }

    private static func jsonDouble(_ value: Any?) -> Double? {
        if let d = value as? Double { return d }
        if let i = value as? Int { return Double(i) }
        if let n = value as? NSNumber { return n.doubleValue }
        return nil
    }

    private static func jsonInt(_ value: Any?) -> Int? {
        if let i = value as? Int { return i }
        if let n = value as? NSNumber { return n.intValue }
        return nil
    }

    private static func jsonBool(_ value: Any?) -> Bool? {
        if let b = value as? Bool { return b }
        if let n = value as? NSNumber { return n.boolValue }
        return nil
    }
}
