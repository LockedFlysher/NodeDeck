import AVFoundation
import CoreAudio
import Darwin
import Foundation

struct AudioInputDeviceItem: Identifiable, Hashable {
    let id: AudioDeviceID
    let uid: String
    let name: String
}

/// Native macOS P2P Co-op Room Voice Chat Engine (UDP 28445 over isolated 10.100.x.0/24 room mesh).
/// Wire format matches `crates/nodedeck-win/src/room_voice.rs` ("NDVC" v1, 16kHz mono G.711 μ-law):
/// [0..4]  = "NDVC"
/// [4]     = 1 (version)
/// [5]     = flags (bit0 = speaking)
/// [6..8]  = u16 LE seq
/// [8]     = u8 level (0..255)
/// [9]     = u8 name_len (<=48)
/// [10..10+N] = UTF-8 display name
/// [10+N..] = 16kHz mono μ-law audio bytes
private final class VoiceTxState: @unchecked Sendable {
    private let lock = NSLock()
    private var peerIPs: [String] = []
    private var selfName: String = ""
    private var muted: Bool = false
    private var vadThreshold: Double = 0.025
    private var udpFD: Int32 = -1
    private var seq: UInt16 = 0

    func update(peerIPs: [String], selfName: String, muted: Bool, vadThreshold: Double) {
        lock.lock()
        self.peerIPs = peerIPs
        self.selfName = selfName
        self.muted = muted
        self.vadThreshold = vadThreshold
        lock.unlock()
    }

    func updateSettings(muted: Bool, vadThreshold: Double) {
        lock.lock()
        self.muted = muted
        self.vadThreshold = vadThreshold
        lock.unlock()
    }

    func setSocket(_ fd: Int32) {
        lock.lock()
        self.udpFD = fd
        lock.unlock()
    }

    func nextSnapshot() -> (muted: Bool, vad: Double, targets: [String], name: String, fd: Int32, seq: UInt16) {
        lock.lock()
        let currentSeq = seq
        seq &+= 1
        let snap = (muted, vadThreshold, peerIPs, selfName, udpFD, currentSeq)
        lock.unlock()
        return snap
    }

    /// Strict P0-3 source verification: accept ONLY `10.100.0.0/16` room mesh IPs
    /// belonging to active room members (when populated). Drops LAN/WAN audio injection!
    func isAllowedSourceIP(_ ip: String) -> Bool {
        guard ip.hasPrefix("10.100.") else { return false }
        lock.lock()
        let peers = peerIPs
        lock.unlock()
        if peers.isEmpty { return true }
        return peers.contains(ip)
    }
}

/// Thread-safe dynamic converter holder so macOS CoreAudio tap callbacks always match
/// whatever native sample rate / channel layout the chosen microphone delivers (48kHz, 44.1kHz, 16kHz, stereo, etc.).
private final class MicConverterCache: @unchecked Sendable {
    private let lock = NSLock()
    private var lastSampleRate: Double = 0
    private var lastChannels: AVAudioChannelCount = 0
    private var lastCommonFormat: AVAudioCommonFormat = .otherFormat
    private var lastInterleaved: Bool = false
    private var converter: AVAudioConverter?

    func converter(from src: AVAudioFormat, to dst: AVAudioFormat) -> AVAudioConverter? {
        lock.lock()
        defer { lock.unlock() }
        if let existing = converter,
           lastSampleRate == src.sampleRate,
           lastChannels == src.channelCount,
           lastCommonFormat == src.commonFormat,
           lastInterleaved == src.isInterleaved {
            return existing
        }
        guard let created = AVAudioConverter(from: src, to: dst) else {
            return nil
        }
        converter = created
        lastSampleRate = src.sampleRate
        lastChannels = src.channelCount
        lastCommonFormat = src.commonFormat
        lastInterleaved = src.isInterleaved
        return created
    }
}

@MainActor
final class RoomVoiceManager: ObservableObject {
    static let shared = RoomVoiceManager()
    nonisolated static let voicePort: UInt16 = 28445

    @Published private(set) var availableMics: [AudioInputDeviceItem] = []
    @Published var selectedMicID: AudioDeviceID = 0 {
        didSet {
            if isJoined && oldValue != selectedMicID {
                restartAudioCapture()
            }
        }
    }
    @Published private(set) var isJoined = false
    @Published var isMuted = false
    @Published var vadThreshold: Double = 0.025
    @Published private(set) var localLevel: Double = 0.0
    @Published private(set) var localSpeaking = false
    @Published private(set) var speakingMemberIPs: Set<String> = []
    @Published private(set) var speakingMemberLevels: [String: Double] = [:]
    @Published private(set) var activeRoomId: String = ""
    @Published private(set) var lastError: String?

    private var peerIPs: [String] = []
    private var selfName: String = ""
    private var udpFD: Int32 = -1
    private var rxSource: DispatchSourceRead?
    /// Separate input-only and output-only AVAudioEngines prevent macOS AUHAL error -10875
    /// when selecting an input-only microphone (e.g. MacBook Pro Built-in Mic with 0 output channels).
    private var captureEngine: AVAudioEngine?
    private var playbackEngine: AVAudioEngine?
    private var playerNode: AVAudioPlayerNode?
    private var playbackFormat: AVAudioFormat?
    private var pruneTimer: Timer?
    private var speakingTimestamps: [String: Date] = [:]
    private let netQueue = DispatchQueue(label: "io.nodedeck.roomvoice.net", qos: .userInteractive)
    private let txState = VoiceTxState()
    private let converterCache = MicConverterCache()

    private init() {
        refreshMicrophones()
    }

    func refreshMicrophones() {
        var propAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &propAddr, 0, nil, &dataSize) == noErr,
              dataSize > 0 else {
            return
        }
        let count = Int(dataSize) / MemoryLayout<AudioDeviceID>.size
        var deviceIDs = [AudioDeviceID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &propAddr, 0, nil, &dataSize, &deviceIDs) == noErr else {
            return
        }

        var defaultInputID: AudioDeviceID = 0
        var defSize = UInt32(MemoryLayout<AudioDeviceID>.size)
        var defAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        _ = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &defAddr, 0, nil, &defSize, &defaultInputID)

        var mics: [AudioInputDeviceItem] = []
        for devID in deviceIDs {
            var streamAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyStreams,
                mScope: kAudioDevicePropertyScopeInput,
                mElement: kAudioObjectPropertyElementMain
            )
            var streamSize: UInt32 = 0
            if AudioObjectGetPropertyDataSize(devID, &streamAddr, 0, nil, &streamSize) != noErr || streamSize == 0 {
                continue
            }
            let name = coreAudioStringProperty(devID, selector: kAudioObjectPropertyName) ?? "Microphone \(devID)"
            let uid = coreAudioStringProperty(devID, selector: kAudioDevicePropertyDeviceUID) ?? "\(devID)"
            mics.append(AudioInputDeviceItem(id: devID, uid: uid, name: name))
        }
        availableMics = mics
        if selectedMicID == 0 || !mics.contains(where: { $0.id == selectedMicID }) {
            if mics.contains(where: { $0.id == defaultInputID }) {
                selectedMicID = defaultInputID
            } else if let first = mics.first {
                selectedMicID = first.id
            }
        }
    }

    private func coreAudioStringProperty(_ devID: AudioDeviceID, selector: AudioObjectPropertySelector) -> String? {
        var addr = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var cfStr: CFString?
        var size = UInt32(MemoryLayout<CFString?>.size)
        let status = withUnsafeMutablePointer(to: &cfStr) { ptr in
            AudioObjectGetPropertyData(devID, &addr, 0, nil, &size, ptr)
        }
        guard status == noErr, let str = cfStr else { return nil }
        return str as String
    }

    func updateRoomTargets(roomId: String, peerIPs: [String], selfName: String) {
        self.peerIPs = peerIPs
        self.selfName = selfName
        txState.update(peerIPs: peerIPs, selfName: selfName, muted: isMuted, vadThreshold: vadThreshold)
        if isJoined && !activeRoomId.isEmpty && activeRoomId != roomId {
            // Keep running on new active room if switched
            activeRoomId = roomId
        }
    }

    func syncLiveSettings() {
        txState.updateSettings(muted: isMuted, vadThreshold: vadThreshold)
        if isMuted {
            localSpeaking = false
            localLevel = 0
        }
    }

    func joinVoice(roomId: String, peerIPs: [String], selfName: String) {
        lastError = nil
        refreshMicrophones()
        let status = AVCaptureDevice.authorizationStatus(for: .audio)
        if status == .notDetermined {
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
                Task { @MainActor in
                    guard let self else { return }
                    if granted {
                        self.startVoiceInternal(roomId: roomId, peerIPs: peerIPs, selfName: selfName)
                    } else {
                        self.lastError = "麦克风权限被拒绝，请在「系统设置 → 隐私与安全性 → 麦克风」中允许 NodeDeck。"
                    }
                }
            }
            return
        } else if status == .denied || status == .restricted {
            lastError = "麦克风权限被拒绝，请在「系统设置 → 隐私与安全性 → 麦克风」中允许 NodeDeck。"
            return
        }
        startVoiceInternal(roomId: roomId, peerIPs: peerIPs, selfName: selfName)
    }

    private func startVoiceInternal(roomId: String, peerIPs: [String], selfName: String) {
        leaveVoice()
        activeRoomId = roomId
        updateRoomTargets(roomId: roomId, peerIPs: peerIPs, selfName: selfName)

        // Open UDP socket bound to 0.0.0.0:28445
        let fd = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        if fd < 0 {
            lastError = "无法创建 UDP 语音套接字"
            return
        }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_REUSEPORT, &yes, socklen_t(MemoryLayout<Int32>.size))
        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = Self.voicePort.bigEndian
        addr.sin_addr = in_addr(s_addr: INADDR_ANY.bigEndian)
        let bindRes = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if bindRes != 0 {
            // Fallback to ephemeral port if 28445 is busy
            addr.sin_port = 0
            _ = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
        udpFD = fd
        txState.setSocket(fd)

        // Start audio engine (mic capture + speaker playback)
        if !startAudioEngine() {
            closeUDPSocket()
            return
        }

        // Start async UDP receiver
        let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: netQueue)
        src.setEventHandler { [weak self] in
            self?.drainIncomingUDP(fd: fd)
        }
        src.resume()
        rxSource = src

        // Prune stale speaking indicators every 200ms
        pruneTimer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.pruneStaleSpeakers()
            }
        }

        isJoined = true
        syncLiveSettings()
    }

    func leaveVoice() {
        pruneTimer?.invalidate()
        pruneTimer = nil
        stopAudioEngines()
        closeUDPSocket()
        isJoined = false
        activeRoomId = ""
        localLevel = 0
        localSpeaking = false
        speakingTimestamps.removeAll()
        speakingMemberIPs.removeAll()
        speakingMemberLevels.removeAll()
    }

    private func restartAudioCapture() {
        lastError = nil
        stopCaptureEngine()
        if !startCaptureEngineWithFallback() {
            // Keep playbackEngine alive so user can still hear friends while picking another mic
            localLevel = 0
            localSpeaking = false
        }
    }

    private func closeUDPSocket() {
        txState.setSocket(-1)
        rxSource?.cancel()
        rxSource = nil
        if udpFD >= 0 {
            Darwin.close(udpFD)
            udpFD = -1
        }
    }

    private func startAudioEngine() -> Bool {
        guard let targetFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false) else {
            lastError = "音频格式初始化失败"
            return false
        }
        playbackFormat = targetFormat

        // 1. Start output-only playback engine first (uses system default speakers/headphones; never touches inputNode)
        let playbackOk = startPlaybackEngine(targetFormat: targetFormat)

        // 2. Start input-only capture engine (never touches mainMixerNode/outputNode -> avoids macOS AUHAL -10875)
        let captureOk = startCaptureEngineWithFallback()

        if !captureOk && !playbackOk {
            stopAudioEngines()
            return false
        }
        if captureOk {
            lastError = nil
        }
        return true
    }

    private func startPlaybackEngine(targetFormat: AVAudioFormat) -> Bool {
        stopPlaybackEngine()
        let play = AVAudioEngine()
        let player = AVAudioPlayerNode()
        play.attach(player)
        play.connect(player, to: play.mainMixerNode, format: targetFormat)
        do {
            try play.start()
            player.play()
            playbackEngine = play
            playerNode = player
            return true
        } catch {
            lastError = "启动扬声器播放引擎失败：\(error.localizedDescription)"
            return false
        }
    }

    private func startCaptureEngineWithFallback() -> Bool {
        guard let targetFormat = playbackFormat ?? AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false) else {
            lastError = "音频格式初始化失败"
            return false
        }
        playbackFormat = targetFormat

        // First try the user's selected microphone device ID
        if startCaptureEngine(deviceID: selectedMicID, targetFormat: targetFormat) {
            lastError = nil
            return true
        }

        // If a specific device ID failed (e.g. unplugged headset), fall back to system default input
        if selectedMicID != 0 {
            let firstErr = lastError
            if startCaptureEngine(deviceID: 0, targetFormat: targetFormat) {
                lastError = nil
                return true
            }
            if let firstErr {
                lastError = firstErr
            }
        }
        return false
    }

    private func startCaptureEngine(deviceID: AudioDeviceID, targetFormat: AVAudioFormat) -> Bool {
        stopCaptureEngine()
        let cap = AVAudioEngine()
        let inputNode = cap.inputNode

        // Apply chosen CoreAudio microphone device ID ONLY on this input-only engine
        if deviceID != 0, let audioUnit = inputNode.audioUnit {
            var devID = deviceID
            let status = AudioUnitSetProperty(
                audioUnit,
                kAudioOutputUnitProperty_CurrentDevice,
                kAudioUnitScope_Global,
                0,
                &devID,
                UInt32(MemoryLayout<AudioDeviceID>.size)
            )
            if status != noErr {
                lastError = "切换麦克风设备失败（CoreAudio 错误 \(status)）"
                return false
            }
        }

        let hwFormat = inputNode.inputFormat(forBus: 0)
        guard hwFormat.sampleRate > 0, hwFormat.channelCount > 0 else {
            lastError = "未检测到可用麦克风输入设备"
            return false
        }

        let tapBufferSize = AVAudioFrameCount(max(512, Int(hwFormat.sampleRate * 0.02)))
        let capturedTx = txState
        let cache = converterCache
        // Passing `format: nil` tells AVAudioEngine to use the exact native bus format (no format mismatch crashes)
        inputNode.installTap(onBus: 0, bufferSize: tapBufferSize, format: nil) { [weak self] buffer, _ in
            self?.handleMicBuffer(buffer, converterCache: cache, targetFormat: targetFormat, tx: capturedTx)
        }

        do {
            try cap.start()
            captureEngine = cap
            return true
        } catch {
            inputNode.removeTap(onBus: 0)
            lastError = "启动麦克风引擎失败：\(error.localizedDescription)"
            return false
        }
    }

    private func stopCaptureEngine() {
        if let cap = captureEngine {
            cap.inputNode.removeTap(onBus: 0)
            cap.stop()
        }
        captureEngine = nil
    }

    private func stopPlaybackEngine() {
        playerNode?.stop()
        playbackEngine?.stop()
        playerNode = nil
        playbackEngine = nil
    }

    private func stopAudioEngines() {
        stopCaptureEngine()
        stopPlaybackEngine()
    }

    private nonisolated func handleMicBuffer(
        _ buffer: AVAudioPCMBuffer,
        converterCache: MicConverterCache,
        targetFormat: AVAudioFormat,
        tx: VoiceTxState
    ) {
        guard let converter = converterCache.converter(from: buffer.format, to: targetFormat) else { return }
        let ratio = targetFormat.sampleRate / max(1.0, buffer.format.sampleRate)
        let outCap = AVAudioFrameCount(max(64, Int(Double(buffer.frameLength) * ratio) + 32))
        guard let outBuf = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outCap) else { return }

        var provided = false
        var err: NSError?
        converter.convert(to: outBuf, error: &err) { _, outStatus in
            if provided {
                outStatus.pointee = .noDataNow
                return nil
            }
            provided = true
            outStatus.pointee = .haveData
            return buffer
        }
        if err != nil || outBuf.frameLength == 0 { return }
        guard let ch0 = outBuf.floatChannelData?[0] else { return }

        let count = Int(outBuf.frameLength)
        var sumSq: Float = 0
        for i in 0..<count {
            let s = ch0[i]
            sumSq += s * s
        }
        let rms = Double(sqrt(sumSq / Float(max(1, count))))

        let (muted, vad, targets, name, fd, seq) = tx.nextSnapshot()

        let speaking = !muted && rms >= vad
        let levelByte = UInt8(min(255, max(0, Int(rms * 650.0))))

        Task { @MainActor [weak self] in
            guard let self else { return }
            self.localLevel = muted ? 0 : min(1.0, rms * 5.0)
            self.localSpeaking = speaking
        }

        guard speaking, fd >= 0, !targets.isEmpty else { return }

        // Encode 16kHz Float32 -> G.711 μ-law
        var nameBytes = Array(name.utf8)
        if nameBytes.count > 48 { nameBytes = Array(nameBytes.prefix(48)) }

        var packet = [UInt8]()
        packet.reserveCapacity(10 + nameBytes.count + count)
        packet.append(contentsOf: [0x4E, 0x44, 0x56, 0x43]) // "NDVC"
        packet.append(1) // version
        packet.append(1) // flags: speaking
        packet.append(UInt8(seq & 0xFF))
        packet.append(UInt8((seq >> 8) & 0xFF))
        packet.append(levelByte)
        packet.append(UInt8(nameBytes.count))
        packet.append(contentsOf: nameBytes)
        for i in 0..<count {
            let clamped = max(-1.0 as Float, min(1.0 as Float, ch0[i]))
            let pcm16 = Int16(clamped * 32767.0)
            packet.append(Self.linearToMuLaw(pcm16))
        }

        let portBE = Self.voicePort.bigEndian
        for ip in targets where ip.hasPrefix("10.100.") {
            var dst = sockaddr_in()
            dst.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            dst.sin_family = sa_family_t(AF_INET)
            dst.sin_port = portBE
            guard inet_pton(AF_INET, ip, &dst.sin_addr) == 1 else { continue }
            packet.withUnsafeBytes { rawBuf in
                guard let base = rawBuf.baseAddress else { return }
                withUnsafePointer(to: &dst) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                        _ = Darwin.sendto(fd, base, rawBuf.count, 0, saPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
            }
        }
    }

    private nonisolated func drainIncomingUDP(fd: Int32) {
        var buf = [UInt8](repeating: 0, count: 2048)
        var srcAddr = sockaddr_in()
        var addrLen = socklen_t(MemoryLayout<sockaddr_in>.size)

        while true {
            addrLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let n = withUnsafeMutablePointer(to: &srcAddr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                    Darwin.recvfrom(fd, &buf, buf.count, 0, saPtr, &addrLen)
                }
            }
            if n <= 0 { break }
            var ipBuf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            var sinAddr = srcAddr.sin_addr
            guard inet_ntop(AF_INET, &sinAddr, &ipBuf, socklen_t(INET_ADDRSTRLEN)) != nil else { continue }
            let senderIP = String(cString: ipBuf)
            guard txState.isAllowedSourceIP(senderIP) else { continue }

            guard n >= 11 else { continue }
            guard buf[0] == 0x4E, buf[1] == 0x44, buf[2] == 0x56, buf[3] == 0x43, buf[4] == 1 else { continue }
            let flags = buf[5]
            let levelByte = buf[8]
            let nameLen = Int(buf[9])
            let audioOffset = 10 + nameLen
            guard audioOffset <= n else { continue }

            let audioLen = n - audioOffset
            let isSpeaking = (flags & 1) != 0 && (audioLen > 0 || levelByte > 0)
            if isSpeaking {
                let muLawSlice = audioLen > 0 ? Array(buf[audioOffset..<n]) : []
                let normLevel = min(1.0, max(0.18, Double(levelByte) / 255.0))
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.speakingTimestamps[senderIP] = Date()
                    self.speakingMemberIPs.insert(senderIP)
                    self.speakingMemberLevels[senderIP] = normLevel
                    if !muLawSlice.isEmpty {
                        self.playIncomingMuLaw(muLawSlice)
                    }
                }
            }
        }
    }

    private func playIncomingMuLaw(_ bytes: [UInt8]) {
        guard let player = playerNode, let fmt = playbackFormat, !bytes.isEmpty else { return }
        guard let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(bytes.count)) else { return }
        buf.frameLength = AVAudioFrameCount(bytes.count)
        guard let dst = buf.floatChannelData?[0] else { return }
        for i in 0..<bytes.count {
            dst[i] = Float(Self.muLawToLinear(bytes[i])) / 32768.0
        }
        player.scheduleBuffer(buf, completionHandler: nil)
    }

    private func pruneStaleSpeakers() {
        let now = Date()
        var changed = false
        for (ip, ts) in speakingTimestamps {
            if now.timeIntervalSince(ts) > 0.48 {
                speakingTimestamps.removeValue(forKey: ip)
                speakingMemberIPs.remove(ip)
                speakingMemberLevels.removeValue(forKey: ip)
                changed = true
            }
        }
        if changed {
            objectWillChange.send()
        }
    }

    // Standard ITU-T G.711 μ-law encode/decode
    private nonisolated static func linearToMuLaw(_ sample: Int16) -> UInt8 {
        let bias: Int32 = 0x84
        let clip: Int32 = 32635
        var s = Int32(sample)
        let sign: Int32 = (s < 0) ? 0x80 : 0x00
        if s < 0 { s = -s }
        if s > clip { s = clip }
        s += bias
        var exp: Int32 = 7
        var mask: Int32 = 0x4000
        while (s & mask) == 0 && exp > 0 {
            exp -= 1
            mask >>= 1
        }
        let mantissa = (s >> (exp + 3)) & 0x0F
        return UInt8(~(sign | (exp << 4) | mantissa) & 0xFF)
    }

    private nonisolated static func muLawToLinear(_ u: UInt8) -> Int16 {
        let inv = Int32(~u)
        let sign = inv & 0x80
        let exp = (inv >> 4) & 0x07
        let mantissa = inv & 0x0F
        var sample = ((mantissa << 3) + 0x84) << exp
        sample -= 0x84
        return Int16(sign != 0 ? -sample : sample)
    }
}
