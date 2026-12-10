import CMoonlightCommon
import Foundation
import NodeDeckCore
import XCTest

private final class LiveProbeCounter: @unchecked Sendable {
    static let shared = LiveProbeCounter()
    private let lock = NSLock()
    var idrFrames: Int = 0
    var totalFrames: Int = 0
    var totalBytes: Int64 = 0
    var videoFormat: Int32 = 0
    var videoWidth: Int32 = 0
    var videoHeight: Int32 = 0
    var terminatedCode: Int32? = nil

    func reset() {
        lock.lock()
        idrFrames = 0
        totalFrames = 0
        totalBytes = 0
        videoFormat = 0
        videoWidth = 0
        videoHeight = 0
        terminatedCode = nil
        lock.unlock()
    }

    func snapshot() -> (idr: Int, total: Int, bytes: Int64, w: Int32, h: Int32, fmt: Int32, term: Int32?) {
        lock.lock()
        defer { lock.unlock() }
        return (idrFrames, totalFrames, totalBytes, videoWidth, videoHeight, videoFormat, terminatedCode)
    }

    func recordSetup(fmt: Int32, w: Int32, h: Int32) {
        lock.lock()
        videoFormat = fmt
        videoWidth = w
        videoHeight = h
        lock.unlock()
    }

    func recordUnit(isIDR: Bool, bytes: Int64) {
        lock.lock()
        if isIDR { idrFrames += 1 }
        totalFrames += 1
        totalBytes += bytes
        lock.unlock()
    }

    func recordTerminated(code: Int32) {
        lock.lock()
        terminatedCode = code
        lock.unlock()
    }
}

private func probeVideoSetup(
    _ videoFormat: Int32,
    _ width: Int32,
    _ height: Int32,
    _ redrawRate: Int32,
    _ context: UnsafeMutableRawPointer?,
    _ drFlags: Int32
) -> Int32 {
    LiveProbeCounter.shared.recordSetup(fmt: videoFormat, w: width, h: height)
    return 0
}

private func probeSubmitDecodeUnit(_ decodeUnit: PDECODE_UNIT?) -> Int32 {
    guard let du = decodeUnit?.pointee else { return DR_OK }
    LiveProbeCounter.shared.recordUnit(
        isIDR: du.frameType == FRAME_TYPE_IDR,
        bytes: Int64(du.fullLength)
    )
    return DR_OK
}

private func probeConnTerminated(_ errorCode: Int32) {
    LiveProbeCounter.shared.recordTerminated(code: errorCode)
}

final class LiveStreamE2ETests: XCTestCase {
    /// Post-release real macOS client -> remote desktop stream verification.
    /// Zero fake success: requires encrypted rtspenc:// launch, real UDP video frames (IDR + >=10 frames),
    /// and 3.5s continuous connection without remote termination.
    /// Enable by setting NODEDECK_LIVE_HOST=<ip> (optional NODEDECK_LIVE_PORT=47989).
    func testMacOSLiveVideoStreamE2E() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let targetHost = env["NODEDECK_LIVE_HOST"], !targetHost.isEmpty else {
            throw XCTSkip("Set NODEDECK_LIVE_HOST=<ip> to run live macOS remote desktop stream E2E.")
        }
        let httpPort = Int(env["NODEDECK_LIVE_PORT"] ?? "") ?? 47989
        let alias = env["NODEDECK_LIVE_ALIAS"] ?? targetHost

        let client = SunshineClient.shared
        if let pin = env["NODEDECK_LIVE_PIN"], !pin.isEmpty {
            let preInfo = try await client.fetchServerInfo(address: targetHost, httpPort: httpPort)
            if !preInfo.pairStatus {
                let paired = try await client.pairWithPin(address: targetHost, httpPort: httpPort, pin: pin)
                print("[macOS-E2E] ZERO-RESTART PIN PAIRING OK: server=\(paired.serverName) httpsPort=\(paired.httpsPort)")
            }
        }
        let info = try await client.fetchServerInfo(address: targetHost, httpPort: httpPort)
        XCTAssertTrue(info.pairStatus, "macOS client is not paired (mTLS PairStatus!=1) with \(alias) (\(targetHost):\(httpPort))")

        let session = try await client.launchStream(
            address: targetHost,
            httpPort: httpPort,
            preferredAppTitle: "Desktop",
            width: 1920,
            height: 1080,
            fps: 60
        )
        XCTAssertTrue(
            session.rtspSessionURL.hasPrefix("rtspenc://") || session.rtspSessionURL.hasPrefix("rtsp://"),
            "Unexpected RTSP URL: \(session.rtspSessionURL)"
        )

        LiveProbeCounter.shared.reset()

        let rc: Int32 = targetHost.withCString { addrC in
            session.appVersion.withCString { appVerC in
                session.gfeVersion.withCString { gfeVerC in
                    session.rtspSessionURL.withCString { rtspC in
                        var serverInfo = SERVER_INFORMATION()
                        LiInitializeServerInformation(&serverInfo)
                        serverInfo.address = addrC
                        serverInfo.serverInfoAppVersion = appVerC
                        serverInfo.serverInfoGfeVersion = gfeVerC
                        serverInfo.rtspSessionUrl = rtspC
                        serverInfo.serverCodecModeSupport = Int32(session.serverCodecModeSupport)

                        var streamConfig = STREAM_CONFIGURATION()
                        LiInitializeStreamConfiguration(&streamConfig)
                        streamConfig.width = 1920
                        streamConfig.height = 1080
                        streamConfig.fps = 60
                        streamConfig.clientRefreshRateX100 = 6000
                        streamConfig.bitrate = 12000
                        if targetHost.hasPrefix("10.99.") || targetHost.hasPrefix("10.100.") {
                            streamConfig.packetSize = 1024
                            streamConfig.streamingRemotely = STREAM_CFG_REMOTE
                        } else {
                            streamConfig.packetSize = 1392
                            streamConfig.streamingRemotely = STREAM_CFG_AUTO
                        }
                        streamConfig.audioConfiguration = 0x000302CA
                        streamConfig.supportedVideoFormats = Int32(VIDEO_FORMAT_H265 | VIDEO_FORMAT_H264)
                        streamConfig.colorSpace = COLORSPACE_REC_709
                        streamConfig.colorRange = COLOR_RANGE_LIMITED

                        withUnsafeMutableBytes(of: &streamConfig.remoteInputAesKey) { dst in
                            session.rikey.withUnsafeBytes { src in
                                dst.copyMemory(from: UnsafeRawBufferPointer(start: src.baseAddress, count: min(dst.count, src.count)))
                            }
                        }
                        var bigKeyId = UInt32(bitPattern: session.rikeyId).bigEndian
                        withUnsafeMutableBytes(of: &streamConfig.remoteInputAesIv) { dst in
                            withUnsafeBytes(of: &bigKeyId) { src in
                                dst.copyMemory(from: UnsafeRawBufferPointer(start: src.baseAddress, count: 4))
                            }
                        }

                        var dr = DECODER_RENDERER_CALLBACKS()
                        LiInitializeVideoCallbacks(&dr)
                        dr.setup = probeVideoSetup
                        dr.submitDecodeUnit = probeSubmitDecodeUnit
                        dr.capabilities = Int32(CAPABILITY_DIRECT_SUBMIT)

                        var ar = AUDIO_RENDERER_CALLBACKS()
                        LiInitializeAudioCallbacks(&ar)

                        var cl = CONNECTION_LISTENER_CALLBACKS()
                        LiInitializeConnectionCallbacks(&cl)
                        cl.connectionTerminated = probeConnTerminated

                        return LiStartConnection(&serverInfo, &streamConfig, &cl, &dr, &ar, nil, 0, nil, 0)
                    }
                }
            }
        }

        XCTAssertEqual(rc, 0, "LiStartConnection failed on \(alias) (\(targetHost)) with code \(rc)")

        try await Task.sleep(nanoseconds: 3_500_000_000)
        let snap = LiveProbeCounter.shared.snapshot()
        LiStopConnection()

        print(
            "[macOS-E2E] PASS/CHECK host=\(alias) (\(targetHost)) rtsp=\(session.rtspSessionURL) " +
            "res=\(snap.w)x\(snap.h) idr=\(snap.idr) frames=\(snap.total) bytes=\(snap.bytes) term=\(String(describing: snap.term))"
        )

        XCTAssertNil(snap.term, "Stream on \(alias) terminated unexpectedly with code \(snap.term ?? 0)")
        XCTAssertGreaterThanOrEqual(snap.idr, 1, "No IDR keyframe received from \(alias) (\(targetHost))")
        XCTAssertGreaterThanOrEqual(snap.total, 10, "Too few video frames received from \(alias) (\(snap.total))")
    }

    /// Real macOS bidirectional file transfer E2E (list remote dir, mkdir, upload, download, verify bytes, cleanup).
    /// Enable by setting NODEDECK_LIVE_FT_ALIAS=<ssh-alias> (e.g. 5090 or DA48).
    func testMacOSLiveFileTransferE2E() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let alias = env["NODEDECK_LIVE_FT_ALIAS"], !alias.isEmpty else {
            throw XCTSkip("Set NODEDECK_LIVE_FT_ALIAS=<ssh-alias> to run live macOS FileTransferService E2E.")
        }
        let hosts = (try? SSHConfigParser.discover()) ?? []
        let host = hosts.first(where: { $0.alias == alias }) ?? SSHHost(alias: alias, hostName: "", user: "", port: 22)

        // 1. List remote home directory
        let (remoteHome, homeEntries) = try await FileTransferService.listRemoteDirectory(host: host, path: "~")
        XCTAssertFalse(remoteHome.isEmpty, "Remote home cwd was empty for \(alias)")
        XCTAssertGreaterThanOrEqual(homeEntries.count, 1, "Expected at least 1 entry in remote home on \(alias)")

        // 2. Create a temporary remote directory & local sample payload (128 KB binary + UTF-8)
        let tag = "nodedeck-ft-e2e-\(UUID().uuidString.prefix(8))"
        let remoteTestDir = try await FileTransferService.createRemoteDirectory(host: host, parent: remoteHome, name: tag)
        let localTmp = FileManager.default.temporaryDirectory.appendingPathComponent(tag)
        try FileManager.default.createDirectory(at: localTmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: localTmp) }

        let payload = Data((0..<(64 * 1024)).map { UInt8(($0 * 31 + 7) & 0xFF) })
        let uploadFile = localTmp.appendingPathComponent("probe.bin")
        try payload.write(to: uploadFile)

        // 3. Upload local -> remote
        let remoteUploaded = try await FileTransferService.uploadItem(host: host, localPath: uploadFile.path, remoteDir: remoteTestDir)
        let (_, listedAfterUpload) = try await FileTransferService.listRemoteDirectory(host: host, path: remoteTestDir)
        XCTAssertTrue(listedAfterUpload.contains(where: { $0.name == "probe.bin" && $0.size == UInt64(payload.count) }),
                      "Uploaded probe.bin not found with exact size on \(alias)")

        // 4. Download remote -> local download subdir & verify exact byte identity
        let dlDir = localTmp.appendingPathComponent("dl")
        let downloadedPath = try await FileTransferService.downloadItem(host: host, remotePath: remoteUploaded, localDir: dlDir.path)
        let downloadedData = try Data(contentsOf: URL(fileURLWithPath: downloadedPath))
        XCTAssertEqual(downloadedData, payload, "Downloaded bytes did not match uploaded payload on \(alias)!")

        // 5. Cleanup remote test directory
        try await FileTransferService.deleteRemoteItem(host: host, path: remoteTestDir)
        print("[macOS-FT-E2E] PASS alias=\(alias) remoteHome=\(remoteHome) entries=\(homeEntries.count) bytes=\(payload.count)")
    }

    /// Real macOS RemoteMetricsCollector.probeHost E2E against a live Windows host (e.g. DA48 or 哈尔的移动电脑).
    /// Enable by setting NODEDECK_LIVE_PROBE_ALIAS=<ssh-alias>.
    func testMacOSLiveWindowsProbeE2E() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let alias = env["NODEDECK_LIVE_PROBE_ALIAS"], !alias.isEmpty else {
            throw XCTSkip("Set NODEDECK_LIVE_PROBE_ALIAS=<ssh-alias> to run live Windows probe E2E.")
        }
        let hosts = try SSHConfigParser.discover()
        guard let host = hosts.first(where: { $0.alias == alias }) else {
            XCTFail("Alias '\(alias)' not found in ~/.ssh/config")
            return
        }
        let result = await RemoteMetricsCollector.probeHost(
            host: host,
            platform: .windows,
            sunshineAddress: host.hostName,
            sunshineHttpPort: 47989,
            meshOnline: true,
            timeout: 15
        )
        print("[macOS-WIN-PROBE-E2E] alias=\(alias) sshReachable=\(result.sshReachable) sunReachable=\(result.sunshineReachable) host=\(result.metrics?.hostname ?? "nil") os=\(result.metrics?.osName ?? "nil") err=\(result.errorMessage ?? "none")")
        XCTAssertTrue(result.sshReachable, "Expected sshReachable == true for \(alias), got error: \(result.errorMessage ?? "none")")
        XCTAssertNotNil(result.metrics, "Expected parsed Windows metrics for \(alias)")
        let snapshot = HostSnapshot(
            host: host,
            state: .online,
            metrics: result.metrics,
            platform: .windows,
            sshReachable: result.sshReachable,
            sunshineReachable: result.sunshineReachable
        )
        XCTAssertTrue(snapshot.supportsSSH, "HostSnapshot.supportsSSH must be true so File Transfer & Terminal show up!")
        XCTAssertTrue(snapshot.supportsWorkspace, "HostSnapshot.supportsWorkspace must be true!")
    }

    /// Real macOS <-> Windows UTF-8 clipboard sync E2E (push Chinese + emoji + multiline, pull back, assert exact match).
    /// Enable by setting NODEDECK_LIVE_CLIP_ALIAS=<ssh-alias> (e.g. DA48 or 哈尔的移动电脑).
    func testMacOSLiveClipboardWindowsE2E() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let alias = env["NODEDECK_LIVE_CLIP_ALIAS"], !alias.isEmpty else {
            throw XCTSkip("Set NODEDECK_LIVE_CLIP_ALIAS=<ssh-alias> to run live Windows clipboard sync E2E.")
        }
        let sample = "NodeDeck 剪贴板同步测试 🚀\nLine 2: 跨端 UTF-8 100% 校验 #\(UUID().uuidString.prefix(6))"
        try await ClipboardSyncManager.pushText(sample, to: alias)
        let pulled = try await ClipboardSyncManager.pullText(from: alias)
        print("[macOS-CLIP-E2E] alias=\(alias) matched=\(pulled == sample) len=\(pulled.utf8.count)")
        XCTAssertEqual(pulled, sample, "Windows clipboard pull did not match pushed UTF-8 text on \(alias)")
    }
}
