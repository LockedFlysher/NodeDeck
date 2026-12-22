import AVFoundation
import CoreAudio
import Darwin
import Foundation
import NodeDeckCore

struct AudioInputDeviceItem: Identifiable, Hashable {
    let id: AudioDeviceID
    let uid: String
    let name: String
}

/// Native macOS P2P Co-op Room Voice Chat Engine (UDP 28445 over isolated 10.100.x.0/24 room mesh).
/// Wire format matches `crates/nodedeck-core/src/room_voice.rs` ("NDVC"):
/// [0..4]      = "NDVC"
/// [4]         = codec/version:
///               - 1 = Legacy 16kHz mono G.711 μ-law (still decoded for older peers)
///               - 2 = HD Voice 24kHz mono 16-bit signed LE PCM (20ms = 480 samples = 960B, 96 dB SNR)
/// [5]         = flags (bit0 = speaking)
/// [6..8]      = u16 LE seq
/// [8]         = u8 level (0..255)
/// [9]         = u8 name_len (<=48)
/// [10..10+N]  = UTF-8 display name
/// [10+N..]    = Audio payload (strictly <= 960B so UDP datagram <= 1020B << EasyTier TUN MTU 1360)
private final class VoiceTxState: @unchecked Sendable {
    static let targetSampleRate: Double = 24_000.0
    static let frameSamples: Int = 480          // 20ms @ 24kHz
    static let framePayloadBytes: Int = 960     // 480 * Int16 (well below MTU 1360 -> zero fragmentation)
    static let vadHangoverSeconds: TimeInterval = 0.35
    static let keepaliveIntervalSeconds: TimeInterval = 1.5

    private let lock = NSLock()
    private var peerIPs: [String] = []
    private var liveMeshPeerIPs: [String] = []
    private var selfName: String = ""
    private var muted: Bool = false
    private var vadThreshold: Double = 0.010
    private var udpFD: Int32 = -1
    private var seq: UInt16 = 0

    // Streaming DSP state (HPF + anti-aliased resampler + 20ms PCM16 accumulator)
    private var hpfPrevIn: Float = 0
    private var hpfPrevOut: Float = 0
    private var resamplePos: Double = 0
    private var pendingPcmBytes: [UInt8] = []
    private var lastAboveVadUptime: TimeInterval = 0
    private var lastKeepaliveUptime: TimeInterval = 0

    func update(peerIPs: [String], selfName: String, muted: Bool, vadThreshold: Double) {
        lock.lock()
        self.peerIPs = peerIPs
        self.selfName = selfName
        self.muted = muted
        self.vadThreshold = vadThreshold
        lock.unlock()
    }

    func updateLiveMeshPeers(_ ips: [String]) {
        lock.lock()
        self.liveMeshPeerIPs = ips
        lock.unlock()
    }

    func updateSettings(muted: Bool, vadThreshold: Double) {
        lock.lock()
        self.muted = muted
        self.vadThreshold = vadThreshold
        if muted {
            pendingPcmBytes.removeAll(keepingCapacity: true)
            lastAboveVadUptime = 0
        }
        lock.unlock()
    }

    func setSocket(_ fd: Int32) {
        lock.lock()
        self.udpFD = fd
        self.hpfPrevIn = 0
        self.hpfPrevOut = 0
        self.resamplePos = 0
        self.pendingPcmBytes.removeAll(keepingCapacity: true)
        self.lastAboveVadUptime = 0
        self.lastKeepaliveUptime = 0
        lock.unlock()
    }

    /// Processes a raw hardware microphone buffer with:
    /// 1) Clean mono downmix + 80Hz high-pass rumble filter
    /// 2) Anti-aliased box-filter resampling to 24kHz
    /// 3) Gentle soft-knee vocal gain (1.6x, tanh-limited) + 350ms VAD hangover
    /// 4) Strict 20ms (960-byte) MTU-safe packet chunking + 1.5s silent firewall-punch keepalive
    func processMicBuffer(
        monoInput: [Float],
        inputSampleRate: Double,
        nowUptime: TimeInterval
    ) -> (
        rms: Double,
        speaking: Bool,
        muted: Bool,
        levelByte: UInt8,
        name: String,
        fd: Int32,
        targets: [String],
        packets: [(seq: UInt16, speaking: Bool, payload: [UInt8])]
    ) {
        lock.lock()
        defer { lock.unlock() }

        let count = monoInput.count
        let safeSR = max(8000.0, inputSampleRate)
        let hpfAlpha = Float(1.0 / (1.0 + (2.0 * Double.pi * 80.0) / safeSR))

        var filtered = [Float](repeating: 0, count: count)
        var sumSq: Double = 0
        var prevIn = hpfPrevIn
        var prevOut = hpfPrevOut
        for i in 0..<count {
            let x = monoInput[i]
            let y = hpfAlpha * (prevOut + x - prevIn)
            prevIn = x
            prevOut = y
            filtered[i] = y
            sumSq += Double(y * y)
        }
        hpfPrevIn = prevIn
        hpfPrevOut = prevOut

        let rms = sqrt(sumSq / Double(max(1, count)))
        let levelByte = UInt8(min(255, max(0, Int(rms * 850.0))))

        let speaking: Bool
        if muted {
            speaking = false
            lastAboveVadUptime = 0
            pendingPcmBytes.removeAll(keepingCapacity: true)
            resamplePos = 0
        } else if rms >= vadThreshold {
            lastAboveVadUptime = nowUptime
            speaking = true
        } else if lastAboveVadUptime > 0 && (nowUptime - lastAboveVadUptime) <= Self.vadHangoverSeconds {
            speaking = true
        } else {
            speaking = false
            pendingPcmBytes.removeAll(keepingCapacity: true)
            resamplePos = 0
        }

        var mergedTargets = peerIPs
        for ip in liveMeshPeerIPs where !mergedTargets.contains(ip) {
            mergedTargets.append(ip)
        }

        var outPackets: [(UInt16, Bool, [UInt8])] = []

        if speaking {
            // Anti-aliased box-filter resampling from inputSampleRate -> 24,000 Hz
            let ratio = safeSR / Self.targetSampleRate
            var pos = resamplePos
            while pos < Double(count) {
                let nextPos = pos + ratio
                let startIdx = max(0, Int(floor(pos)))
                let endIdx = min(count, max(startIdx + 1, Int(ceil(nextPos))))
                var acc: Float = 0
                var n = 0
                if startIdx < endIdx {
                    for k in startIdx..<endIdx {
                        acc += filtered[k]
                        n += 1
                    }
                }
                let avg = n > 0 ? (acc / Float(n)) : 0
                // Gentle 1.6x vocal boost with soft tanh saturation so voices are clear and never clip
                let boosted = tanh(avg * 1.6)
                let clamped = max(-1.0 as Float, min(1.0 as Float, boosted))
                let s16 = Int16(clamped * 32767.0)
                let u16 = UInt16(bitPattern: s16)
                pendingPcmBytes.append(UInt8(u16 & 0xFF))
                pendingPcmBytes.append(UInt8((u16 >> 8) & 0xFF))
                pos = nextPos
            }
            resamplePos = max(0, pos - Double(count))

            // Prevent runaway backlog if callback ever stalls
            if pendingPcmBytes.count > Self.framePayloadBytes * 12 {
                pendingPcmBytes.removeFirst(pendingPcmBytes.count - Self.framePayloadBytes * 6)
            }
            while pendingPcmBytes.count >= Self.framePayloadBytes {
                let chunk = Array(pendingPcmBytes.prefix(Self.framePayloadBytes))
                pendingPcmBytes.removeFirst(Self.framePayloadBytes)
                let s = seq
                seq &+= 1
                outPackets.append((s, true, chunk))
            }
            if !outPackets.isEmpty {
                lastKeepaliveUptime = nowUptime
            }
        } else if (nowUptime - lastKeepaliveUptime) >= Self.keepaliveIntervalSeconds {
            // Silent 18-byte UDP 28445 keepalive punches stateful Windows Firewall even while muted!
            lastKeepaliveUptime = nowUptime
            let s = seq
            seq &+= 1
            outPackets.append((s, false, []))
        }

        return (rms, speaking, muted, levelByte, selfName, udpFD, mergedTargets, outPackets)
    }

    /// Strict P0-3 source verification: accept ONLY `10.100.0.0/16` room mesh IPs
    /// belonging to active room members (when populated). Drops LAN/WAN audio injection!
    func isAllowedSourceIP(_ ip: String) -> Bool {
        guard ip.hasPrefix("10.100.") else { return false }
        lock.lock()
        let peers = peerIPs
        let livePeers = liveMeshPeerIPs
        lock.unlock()
        if peers.isEmpty && livePeers.isEmpty { return true }
        return peers.contains(ip) || livePeers.contains(ip)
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
    @Published var vadThreshold: Double = 0.010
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
    private var peerSyncTimer: Timer?
    private var speakingTimestamps: [String: Date] = [:]
    private let netQueue = DispatchQueue(label: "io.nodedeck.roomvoice.net", qos: .userInteractive)
    private let txState = VoiceTxState()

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
            addr.sin_port = 0
            _ = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
        udpFD = fd
        txState.setSocket(fd)

        // Start audio engine (24kHz HD capture + speaker playback)
        if !startAudioEngine() {
            closeUDPSocket()
            return
        }

        // Start async UDP receiver
        let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: netQueue)
        src.setEventHandler { [weak self] in
            self?.drainIncomingUDP(fd: fd)
        }
        src.setCancelHandler {
            Darwin.close(fd)
        }
        src.resume()
        rxSource = src

        // Prune stale speaking indicators every 200ms
        pruneTimer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.pruneStaleSpeakers()
            }
        }

        // Merge live EasyTier room mesh peers every 3s so voice continues discovering new friends
        // even after closing the Rooms panel!
        refreshLiveMeshPeers()
        peerSyncTimer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.refreshLiveMeshPeers()
            }
        }

        isJoined = true
        syncLiveSettings()
    }

    private func refreshLiveMeshPeers() {
        let tx = txState
        Task.detached(priority: .utility) {
            let live = CoopRoomClient.fetchLiveRoomPeerTransports()
                .map { String($0.ipv4.split(separator: "/").first ?? "") }
                .filter { $0.hasPrefix("10.100.") }
            tx.updateLiveMeshPeers(live)
        }
    }

    func leaveVoice() {
        pruneTimer?.invalidate()
        pruneTimer = nil
        peerSyncTimer?.invalidate()
        peerSyncTimer = nil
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
            localLevel = 0
            localSpeaking = false
        }
    }

    private func closeUDPSocket() {
        txState.setSocket(-1)
        if let src = rxSource {
            rxSource = nil
            udpFD = -1
            src.cancel()
        } else if udpFD >= 0 {
            Darwin.close(udpFD)
            udpFD = -1
        }
    }

    private func startAudioEngine() -> Bool {
        // Unified 24kHz mono Float32 playback format (matches HD Voice v2 natively, upsamples legacy v1 cleanly)
        guard let targetFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: VoiceTxState.targetSampleRate, channels: 1, interleaved: false) else {
            lastError = "音频格式初始化失败"
            return false
        }
        playbackFormat = targetFormat

        let playbackOk = startPlaybackEngine(targetFormat: targetFormat)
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
        if startCaptureEngine(deviceID: selectedMicID) {
            lastError = nil
            return true
        }
        if selectedMicID != 0 {
            let firstErr = lastError
            if startCaptureEngine(deviceID: 0) {
                lastError = nil
                return true
            }
            if let firstErr {
                lastError = firstErr
            }
        }
        return false
    }

    private func startCaptureEngine(deviceID: AudioDeviceID) -> Bool {
        stopCaptureEngine()
        let cap = AVAudioEngine()
        let inputNode = cap.inputNode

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
        inputNode.installTap(onBus: 0, bufferSize: tapBufferSize, format: nil) { [weak self] buffer, _ in
            self?.handleMicBuffer(buffer, tx: capturedTx)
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

    private nonisolated func handleMicBuffer(_ buffer: AVAudioPCMBuffer, tx: VoiceTxState) {
        let frameCount = Int(buffer.frameLength)
        guard frameCount > 0 else { return }
        let sr = buffer.format.sampleRate
        guard sr > 0 else { return }
        let chCount = max(1, Int(buffer.format.channelCount))

        // Extract clean mono Float32 samples regardless of hardware format (non-interleaved float, interleaved float, or int16)
        var mono = [Float](repeating: 0, count: frameCount)
        if let floatData = buffer.floatChannelData {
            if buffer.format.isInterleaved {
                let ptr = floatData[0]
                let scale = 1.0 / Float(chCount)
                for i in 0..<frameCount {
                    var s: Float = 0
                    let base = i * chCount
                    for c in 0..<chCount { s += ptr[base + c] }
                    mono[i] = s * scale
                }
            } else {
                let scale = 1.0 / Float(chCount)
                for i in 0..<frameCount {
                    var s: Float = 0
                    for c in 0..<chCount { s += floatData[c][i] }
                    mono[i] = s * scale
                }
            }
        } else if let int16Data = buffer.int16ChannelData {
            let ptr = int16Data[0]
            let scale: Float = 1.0 / 32768.0
            for i in 0..<frameCount {
                mono[i] = Float(ptr[i]) * scale
            }
        } else {
            return
        }

        let res = tx.processMicBuffer(
            monoInput: mono,
            inputSampleRate: sr,
            nowUptime: ProcessInfo.processInfo.systemUptime
        )

        Task { @MainActor [weak self] in
            guard let self else { return }
            self.localLevel = res.muted ? 0 : min(1.0, res.rms * 6.5)
            self.localSpeaking = res.speaking
        }

        guard res.fd >= 0, !res.targets.isEmpty, !res.packets.isEmpty else { return }

        var nameBytes = Array(res.name.utf8)
        if nameBytes.count > 48 { nameBytes = Array(nameBytes.prefix(48)) }

        let portBE = Self.voicePort.bigEndian
        for item in res.packets {
            var packet = [UInt8]()
            packet.reserveCapacity(10 + nameBytes.count + item.payload.count)
            packet.append(contentsOf: [0x4E, 0x44, 0x56, 0x43]) // "NDVC"
            packet.append(2)                                    // Version 2: HD 24kHz 16-bit LE PCM
            packet.append(item.speaking ? 1 : 0)                // flags
            packet.append(UInt8(item.seq & 0xFF))
            packet.append(UInt8((item.seq >> 8) & 0xFF))
            packet.append(item.speaking ? res.levelByte : 0)
            packet.append(UInt8(nameBytes.count))
            packet.append(contentsOf: nameBytes)
            packet.append(contentsOf: item.payload)

            for ip in res.targets where ip.hasPrefix("10.100.") {
                var dst = sockaddr_in()
                dst.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
                dst.sin_family = sa_family_t(AF_INET)
                dst.sin_port = portBE
                guard inet_pton(AF_INET, ip, &dst.sin_addr) == 1 else { continue }
                packet.withUnsafeBytes { rawBuf in
                    guard let base = rawBuf.baseAddress else { return }
                    withUnsafePointer(to: &dst) {
                        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                            _ = Darwin.sendto(res.fd, base, rawBuf.count, 0, saPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
                        }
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

            guard n >= 10 else { continue }
            guard buf[0] == 0x4E, buf[1] == 0x44, buf[2] == 0x56, buf[3] == 0x43 else { continue }
            let codec = buf[4]
            guard codec == 1 || codec == 2 else { continue }
            let flags = buf[5]
            let levelByte = buf[8]
            let nameLen = Int(buf[9])
            let audioOffset = 10 + nameLen
            guard audioOffset <= n else { continue }

            let audioLen = n - audioOffset
            let isSpeaking = (flags & 1) != 0 && (audioLen > 0 || levelByte > 0)
            if isSpeaking {
                let payloadSlice = audioLen > 0 ? Array(buf[audioOffset..<n]) : []
                let normLevel = min(1.0, max(0.18, Double(levelByte) / 255.0))
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.speakingTimestamps[senderIP] = Date()
                    self.speakingMemberIPs.insert(senderIP)
                    self.speakingMemberLevels[senderIP] = normLevel
                    if !payloadSlice.isEmpty {
                        if codec == 2 {
                            self.playIncomingPCM16_24k(payloadSlice)
                        } else {
                            self.playIncomingMuLaw_16k(payloadSlice)
                        }
                    }
                }
            }
        }
    }

    private func ensurePlaybackRunning() -> (AVAudioPlayerNode, AVAudioFormat)? {
        guard let play = playbackEngine, let player = playerNode, let fmt = playbackFormat else { return nil }
        if !play.isRunning {
            try? play.start()
        }
        if !player.isPlaying {
            player.play()
        }
        return (player, fmt)
    }

    /// Plays HD Voice v2 (24kHz mono 16-bit LE PCM) natively into our 24kHz Float32 output graph.
    private func playIncomingPCM16_24k(_ bytes: [UInt8]) {
        let sampleCount = bytes.count / 2
        guard sampleCount > 0, let (player, fmt) = ensurePlaybackRunning() else { return }
        guard let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(sampleCount)) else { return }
        buf.frameLength = AVAudioFrameCount(sampleCount)
        guard let dst = buf.floatChannelData?[0] else { return }
        for i in 0..<sampleCount {
            let lo = UInt16(bytes[i * 2])
            let hi = UInt16(bytes[i * 2 + 1])
            let s16 = Int16(bitPattern: lo | (hi << 8))
            dst[i] = Float(s16) / 32768.0
        }
        player.scheduleBuffer(buf, completionHandler: nil)
    }

    /// Plays legacy v1 (16kHz mono G.711 μ-law) cleanly upsampled (16k -> 24k linear interpolation) for older peers.
    private func playIncomingMuLaw_16k(_ bytes: [UInt8]) {
        guard !bytes.isEmpty, let (player, fmt) = ensurePlaybackRunning() else { return }
        let srcCount = bytes.count
        let dstCount = (srcCount * 3) / 2
        guard dstCount > 0 else { return }
        guard let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(dstCount)) else { return }
        buf.frameLength = AVAudioFrameCount(dstCount)
        guard let dst = buf.floatChannelData?[0] else { return }
        var srcFloat = [Float](repeating: 0, count: srcCount)
        for i in 0..<srcCount {
            srcFloat[i] = Float(Self.muLawToLinear(bytes[i])) / 32768.0
        }
        let step = Double(srcCount - 1) / Double(max(1, dstCount - 1))
        for i in 0..<dstCount {
            let pos = Double(i) * step
            let i0 = Int(pos)
            let i1 = min(srcCount - 1, i0 + 1)
            let frac = Float(pos - Double(i0))
            dst[i] = srcFloat[i0] * (1.0 - frac) + srcFloat[i1] * frac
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

    // Standard ITU-T G.711 μ-law decoder (for backward compatibility with v1 peers)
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
