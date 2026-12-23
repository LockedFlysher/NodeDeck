import CMoonlightCommon
import Foundation
import XCTest
@testable import NodeDeckStreamCLI

final class StreamCLITests: XCTestCase {
    private let sampleKeyHex = "0123456789abcdef0123456789ABCDEF"

    func testHelpFlagExitsCleanlyWithoutRequiredArgs() {
        let res1 = StreamCLIParser.parse(arguments: ["nodedeck-stream", "--help"])
        guard case .help(let text1) = res1 else {
            return XCTFail("Expected .help, got \(res1)")
        }
        XCTAssertTrue(text1.contains("--host"))
        XCTAssertTrue(text1.contains("--rtsp"))
        XCTAssertTrue(text1.contains("--rikey"))
        XCTAssertTrue(text1.contains("--rikeyid"))
        XCTAssertTrue(text1.contains("--codec-support"))
        XCTAssertTrue(text1.contains("--route-file"))
        XCTAssertTrue(text1.contains("--exit-file"))
        XCTAssertTrue(text1.contains("--secondary-display"))
        XCTAssertTrue(text1.contains("--fullscreen"))

        let res2 = StreamCLIParser.parse(arguments: ["-h"], includesExecutableName: false)
        guard case .help = res2 else {
            return XCTFail("Expected .help for -h, got \(res2)")
        }
    }

    func testParseAllAppStateAndPeerFlags() {
        let args = [
            "nodedeck-stream",
            "--host", "10.99.0.12",
            "--alias", "gpu-workstation",
            "--appver", "7.1.431.-1",
            "--gfever", "3.23.0.74",
            "--rtsp", "rtsp://10.99.0.12:48010",
            "--rikey", sampleKeyHex,
            "--rikeyid", "1234567890",
            "--width", "2560",
            "--height", "1440",
            "--fps", "120",
            "--bitrate", "45000",
            "--codec-support", "65793",
            "--codec", "hevc",
            "--hwaccel", "videotoolbox",
            "--remote-os", "windows",
            "--lang", "en",
            "--route", "P2P UDP",
            "--route-file", "/tmp/nd-route.txt",
            "--exit-file", "/tmp/nd-exit.json",
            "--fullscreen",
            "--secondary-display",
            "--peer-host", "10.99.0.12",
            "--peer-port", "48025",
            "--peer-token", "mesh-secret-tok",
            "--peer-client-token", "client-tok-123"
        ]

        let result = StreamCLIParser.parse(arguments: args)
        guard case .run(let cfg) = result else {
            return XCTFail("Expected .run, got \(result)")
        }

        XCTAssertEqual(cfg.host, "10.99.0.12")
        XCTAssertEqual(cfg.alias, "gpu-workstation")
        XCTAssertEqual(cfg.appVersion, "7.1.431.-1")
        XCTAssertEqual(cfg.gfeVersion, "3.23.0.74")
        XCTAssertEqual(cfg.rtspURL, "rtsp://10.99.0.12:48010")
        XCTAssertEqual(cfg.rikeyHex, sampleKeyHex)
        XCTAssertEqual(cfg.rikeyData.count, 16)
        XCTAssertEqual(cfg.rikeyData[0], 0x01)
        XCTAssertEqual(cfg.rikeyData[15], 0xEF)
        XCTAssertEqual(cfg.rikeyId, 1234567890)
        XCTAssertEqual(cfg.width, 2560)
        XCTAssertEqual(cfg.height, 1440)
        XCTAssertEqual(cfg.fps, 120)
        XCTAssertEqual(cfg.bitrateKbps, 45000)
        XCTAssertEqual(cfg.serverCodecModeSupport, 65793)
        XCTAssertEqual(cfg.codec, .hevc)
        XCTAssertEqual(cfg.codec.limelightSupportedFormats, Int32(VIDEO_FORMAT_H265))
        XCTAssertEqual(cfg.hwaccel, .videotoolbox)
        XCTAssertEqual(cfg.remoteOS, "windows")
        XCTAssertFalse(cfg.isRemoteMacOS)
        XCTAssertTrue(cfg.defaultSwapCmdToCtrl)
        XCTAssertEqual(cfg.language, .en)
        XCTAssertEqual(cfg.initialRoute, "P2P UDP")
        XCTAssertEqual(cfg.routeFile, "/tmp/nd-route.txt")
        XCTAssertEqual(cfg.exitFile, "/tmp/nd-exit.json")
        XCTAssertTrue(cfg.startFullscreen)
        XCTAssertTrue(cfg.secondaryDisplay)
        XCTAssertTrue(cfg.isMeshAddress)
        XCTAssertTrue(cfg.hasPeerAPI)
        XCTAssertEqual(cfg.resolvedPeerHost, "10.99.0.12")
        XCTAssertEqual(cfg.peerPort, 48025)
        XCTAssertEqual(cfg.peerToken, "mesh-secret-tok")
        XCTAssertEqual(cfg.peerClientToken, "client-tok-123")
        XCTAssertEqual(cfg.initialWindowTitle, "NodeDeck Side Display — gpu-workstation")
    }

    func testDefaultsAndEqualsSyntax() {
        let args = [
            "--host=192.168.1.50",
            "--rtsp=rtsp://192.168.1.50:48010",
            "--rikey=\(sampleKeyHex)",
            "--rikeyid=42"
        ]
        let result = StreamCLIParser.parse(arguments: args, includesExecutableName: false)
        guard case .run(let cfg) = result else {
            return XCTFail("Expected .run, got \(result)")
        }

        XCTAssertEqual(cfg.width, 1920)
        XCTAssertEqual(cfg.height, 1080)
        XCTAssertEqual(cfg.fps, 60)
        XCTAssertEqual(cfg.bitrateKbps, 20000)
        XCTAssertEqual(cfg.codec, .auto)
        XCTAssertEqual(cfg.codec.limelightSupportedFormats, Int32(VIDEO_FORMAT_H265 | VIDEO_FORMAT_H264))
        XCTAssertEqual(cfg.hwaccel, .auto)
        XCTAssertEqual(cfg.remoteOS, "linux")
        XCTAssertFalse(cfg.isRemoteMacOS)
        XCTAssertTrue(cfg.defaultSwapCmdToCtrl)
        XCTAssertEqual(cfg.language, .zh)
        XCTAssertFalse(cfg.startFullscreen)
        XCTAssertFalse(cfg.secondaryDisplay)
        XCTAssertFalse(cfg.isMeshAddress)
        XCTAssertFalse(cfg.hasPeerAPI)
    }

    func testRemoteMacOSDisablesCmdToCtrlSwap() {
        let args = [
            "--host", "10.99.0.5",
            "--rtsp", "rtsp://10.99.0.5:48010",
            "--rikey", sampleKeyHex,
            "--rikeyid", "7",
            "--remote-os", "macOS"
        ]
        guard case .run(let cfg) = StreamCLIParser.parse(arguments: args, includesExecutableName: false) else {
            return XCTFail("Expected .run")
        }
        XCTAssertTrue(cfg.isRemoteMacOS)
        XCTAssertFalse(cfg.defaultSwapCmdToCtrl)
    }

    func testValidationRejectsMissingOrMalformedRequiredFlags() {
        // Missing --rtsp
        let missingRtsp = StreamCLIParser.parse(
            arguments: ["--host", "1.2.3.4", "--rikey", sampleKeyHex, "--rikeyid", "1"],
            includesExecutableName: false
        )
        guard case .error(let msg1) = missingRtsp else {
            return XCTFail("Expected error for missing --rtsp")
        }
        XCTAssertTrue(msg1.contains("--rtsp"))

        // Bad --rikey length
        let badKey = StreamCLIParser.parse(
            arguments: ["--host", "1.2.3.4", "--rtsp", "rtsp://1.2.3.4:48010", "--rikey", "deadbeef", "--rikeyid", "1"],
            includesExecutableName: false
        )
        guard case .error(let msg2) = badKey else {
            return XCTFail("Expected error for short --rikey")
        }
        XCTAssertTrue(msg2.contains("--rikey"))

        // Missing --rikeyid
        let missingId = StreamCLIParser.parse(
            arguments: ["--host", "1.2.3.4", "--rtsp", "rtsp://1.2.3.4:48010", "--rikey", sampleKeyHex],
            includesExecutableName: false
        )
        guard case .error(let msg3) = missingId else {
            return XCTFail("Expected error for missing --rikeyid")
        }
        XCTAssertTrue(msg3.contains("--rikeyid"))
    }

    func testExitReportWritesRequiredJSONSchema() throws {
        let tmpPath = FileManager.default.temporaryDirectory
            .appendingPathComponent("nodedeck-stream-exit-\(UUID().uuidString).json")
            .path
        defer { try? FileManager.default.removeItem(atPath: tmpPath) }

        let report = StreamExitReport.remoteTermination(code: -100)
        try report.write(toPath: tmpPath)

        let raw = try Data(contentsOf: URL(fileURLWithPath: tmpPath))
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: raw) as? [String: Any])
        XCTAssertEqual(obj["code"] as? Int, -100)
        XCTAssertEqual(obj["remote_terminated"] as? Bool, true)
        XCTAssertFalse((obj["message_zh"] as? String ?? "").isEmpty)
        XCTAssertFalse((obj["message_en"] as? String ?? "").isEmpty)

        let decoded = try JSONDecoder().decode(StreamExitReport.self, from: raw)
        XCTAssertEqual(decoded, report)
    }

    func testRouteClassificationAndAnnexBToAVCC() {
        XCTAssertEqual(StreamTransportKind.classify(label: "P2P UDP"), .p2pUdp)
        XCTAssertEqual(StreamTransportKind.classify(label: "P2P TCP"), .p2pTcp)
        XCTAssertEqual(StreamTransportKind.classify(label: "TCP Relay"), .tcpRelay)
        XCTAssertEqual(StreamTransportKind.classify(label: "UDP Relay"), .udpRelay)
        XCTAssertEqual(StreamTransportKind.classify(label: "LAN Direct"), .direct)

        let annexB = Data([0x00, 0x00, 0x00, 0x01, 0x65, 0x88, 0x00, 0x00, 0x01, 0x41, 0x9A, 0x22])
        var avcc = Data()
        StreamMediaPipeline.appendAnnexBAsAVCC(annexB, to: &avcc)
        // First NALU: length 2 -> [0,0,0,2, 0x65, 0x88]; Second NALU: length 3 -> [0,0,0,3, 0x41, 0x9A, 0x22]
        XCTAssertEqual(avcc, Data([0, 0, 0, 2, 0x65, 0x88, 0, 0, 0, 3, 0x41, 0x9A, 0x22]))
    }
}
