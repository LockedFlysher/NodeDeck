import CNodeDeckDisplay
import CoreGraphics
import Foundation
import XCTest
@testable import NodeDeckCore

final class WirelessSecondaryDisplayTests: XCTestCase {

    func testServerInfoBusyRequiresServerBusyState() {
        XCTAssertFalse(SunshineHostManager.isServerInfoStreamBusy(
            "<root><state>SUNSHINE_SERVER_FREE</state><currentgame>958645192</currentgame></root>"
        ))
        XCTAssertTrue(SunshineHostManager.isServerInfoStreamBusy(
            "<root><state>SUNSHINE_SERVER_BUSY</state><currentgame>958645192</currentgame></root>"
        ))
        XCTAssertFalse(SunshineHostManager.isServerInfoStreamBusy(
            "<root><state>SUNSHINE_SERVER_BUSY</state><currentgame>0</currentgame></root>"
        ))
        XCTAssertTrue(SunshineHostManager.isServerInfoStreamBusy(
            "<root><currentgame>958645192</currentgame></root>"
        ))
    }

    func testDisplayPrivacyStatusBackwardCompatibleDecoding() throws {
        // Legacy payload from older host versions (without mode/placement/dimensions)
        let legacyJSON = """
        {
          "ok": true,
          "os": "windows",
          "privacy_active": false,
          "privacy_method": "none",
          "virtual_display_active": true,
          "virtual_display_supported": true,
          "virtual_display_id": "\\\\\\\\.\\\\DISPLAY2",
          "virtual_display_name": "Virtual Display",
          "displays": [],
          "message": "ok"
        }
        """.data(using: .utf8)!
        let decodedLegacy = try JSONDecoder().decode(DisplayPrivacyStatus.self, from: legacyJSON)
        XCTAssertTrue(decodedLegacy.ok)
        XCTAssertTrue(decodedLegacy.virtualDisplayActive)
        XCTAssertEqual(decodedLegacy.virtualDisplayMode, "isolated")
        XCTAssertEqual(decodedLegacy.virtualDisplayPlacement, "right")

        // New extended payload
        let extendedJSON = """
        {
          "ok": true,
          "os": "macos",
          "privacy_active": false,
          "privacy_method": "none",
          "virtual_display_active": true,
          "virtual_display_supported": true,
          "virtual_display_id": "42",
          "virtual_display_name": "NodeDeck SideDisplay",
          "virtual_display_mode": "extend",
          "virtual_display_placement": "left",
          "virtual_display_width": 2388,
          "virtual_display_height": 1668,
          "virtual_display_fps": 120,
          "virtual_display_hidpi": true,
          "virtual_display_backend": "cg_virtual_display",
          "displays": [],
          "message": "ok"
        }
        """.data(using: .utf8)!
        let decodedExt = try JSONDecoder().decode(DisplayPrivacyStatus.self, from: extendedJSON)
        XCTAssertEqual(decodedExt.virtualDisplayMode, "extend")
        XCTAssertEqual(decodedExt.virtualDisplayPlacement, "left")
        XCTAssertEqual(decodedExt.virtualDisplayWidth, 2388)
        XCTAssertEqual(decodedExt.virtualDisplayHeight, 1668)
        XCTAssertEqual(decodedExt.virtualDisplayFps, 120)
        XCTAssertTrue(decodedExt.virtualDisplayHiDPI)
        XCTAssertEqual(decodedExt.virtualDisplayBackend, "cg_virtual_display")
    }

    func testModeAndPlacementParsing() {
        XCTAssertEqual(VirtualDisplayMode.parse("extend"), .extend)
        XCTAssertEqual(VirtualDisplayMode.parse("wireless_secondary"), .extend)
        XCTAssertEqual(VirtualDisplayMode.parse("match_client"), .matchClient)
        XCTAssertEqual(VirtualDisplayMode.parse("fit_client"), .matchClient)
        XCTAssertEqual(VirtualDisplayMode.parse("fill"), .matchClient)
        XCTAssertEqual(VirtualDisplayMode.parse("isolated"), .isolated)
        XCTAssertEqual(VirtualDisplayMode.parse(nil), .isolated)

        XCTAssertEqual(VirtualDisplayPlacement.parse("left"), .left)
        XCTAssertEqual(VirtualDisplayPlacement.parse("right"), .right)
        XCTAssertEqual(VirtualDisplayPlacement.parse("top"), .top)
        XCTAssertEqual(VirtualDisplayPlacement.parse("above"), .top)
        XCTAssertEqual(VirtualDisplayPlacement.parse("bottom"), .bottom)
        XCTAssertEqual(VirtualDisplayPlacement.parse("below"), .bottom)
        XCTAssertEqual(VirtualDisplayPlacement.parse("unknown"), .right)
    }

    func testRealMacOS16x9MatchClientVirtualDisplayHiDPI() throws {
        guard nd_vdisplay_is_supported() else {
            throw XCTSkip("CGVirtualDisplay not supported on this host")
        }

        let mgr = DisplayPrivacyManager.shared
        defer {
            _ = mgr.setVirtualDisplay(enabled: false, rebindHost: false)
        }
        _ = mgr.setVirtualDisplay(enabled: false, rebindHost: false)
        usleep(200_000)

        let cases: [(w: Int, h: Int, expectedLogicalW: Int, expectedLogicalH: Int, expectedPixelW: Int, expectedPixelH: Int)] = [
            (1920, 1080, 1920, 1080, 3840, 2160),
            (2560, 1440, 1280, 720, 2560, 1440),
            (3840, 2160, 1920, 1080, 3840, 2160)
        ]

        for c in cases {
            let st = mgr.setVirtualDisplay(
                enabled: true,
                width: c.w,
                height: c.h,
                fps: 60,
                hiDPI: true,
                mode: .matchClient,
                placement: .right,
                rebindHost: false
            )
            XCTAssertTrue(st.ok, "Failed to create \(c.w)x\(c.h) match_client virtual display: \(st.message)")
            XCTAssertTrue(st.virtualDisplayActive)
            XCTAssertEqual(st.virtualDisplayMode, "match_client")
            XCTAssertEqual(st.virtualDisplayWidth, c.w)
            XCTAssertEqual(st.virtualDisplayHeight, c.h)
            let did = try XCTUnwrap(UInt32(st.virtualDisplayId))
            XCTAssertNotEqual(did, 0)
            usleep(250_000)

            let mode = CGDisplayCopyDisplayMode(did)
            XCTAssertNotNil(mode)
            if let mode {
                let lw = mode.width
                let lh = mode.height
                let pw = mode.pixelWidth
                let ph = mode.pixelHeight
                XCTAssertEqual(lw, c.expectedLogicalW, "Logical width mismatch for \(c.w)x\(c.h)")
                XCTAssertEqual(lh, c.expectedLogicalH, "Logical height mismatch for \(c.w)x\(c.h)")
                XCTAssertEqual(pw, c.expectedPixelW, "Physical HiDPI pixel width mismatch for \(c.w)x\(c.h)")
                XCTAssertEqual(ph, c.expectedPixelH, "Physical HiDPI pixel height mismatch for \(c.w)x\(c.h)")
                // Verify exact 16:9 aspect ratio (zero black bars!)
                XCTAssertEqual(Double(pw) / Double(ph), 16.0 / 9.0, accuracy: 0.001)
            }
        }
    }

    func testNativeScreenMetricsAreSanelyAligned() {
        let m = StreamResolutionPreset.detectNativeScreenMetrics()
        XCTAssertGreaterThanOrEqual(m.width, 1280)
        XCTAssertLessThanOrEqual(m.width, 3840)
        XCTAssertGreaterThanOrEqual(m.height, 720)
        XCTAssertLessThanOrEqual(m.height, 2160)
        XCTAssertEqual(m.width % 16, 0)
        XCTAssertEqual(m.height % 16, 0)
        XCTAssertTrue(m.fps == 60 || m.fps == 120)
    }

    /// Real hardware closed-loop test on macOS WindowServer:
    /// Creates an actual CGVirtualDisplay in Extended mode (iPad Pro 2388x1668 HiDPI),
    /// verifies non-mirrored topology and exact coordinates for Right/Left/Top/Bottom live repositioning,
    /// verifies zero-recreate in-place repositioning, and verifies clean teardown!
    func testRealMacOSCGVirtualDisplayExtendAndLiveReposition() throws {
        guard nd_vdisplay_is_supported() else {
            throw XCTSkip("CGVirtualDisplay not supported on this host")
        }

        let mgr = DisplayPrivacyManager.shared
        defer {
            _ = mgr.setVirtualDisplay(enabled: false, rebindHost: false)
        }

        // Ensure clean baseline
        _ = mgr.setVirtualDisplay(enabled: false, rebindHost: false)
        usleep(200_000)

        let baselineIds = activeDisplayIDs()
        let baselineCount = baselineIds.count
        let mainID = CGMainDisplayID()
        let mainBounds = CGDisplayBounds(mainID)
        print("[VDisplayQA] baseline active=\(baselineIds) mainID=\(mainID) mainBounds=\(mainBounds)")

        // 1. Create iPad Pro 11" (2388x1668@60 HiDPI) extended secondary display on the RIGHT
        let stRight = mgr.setVirtualDisplay(
            enabled: true,
            width: 2388,
            height: 1668,
            fps: 60,
            hiDPI: true,
            mode: .extend,
            placement: .right,
            rebindHost: false
        )
        XCTAssertTrue(stRight.ok, "Failed to create extended virtual display: \(stRight.message)")
        XCTAssertTrue(stRight.virtualDisplayActive)
        XCTAssertEqual(stRight.virtualDisplayMode, "extend")
        XCTAssertEqual(stRight.virtualDisplayPlacement, "right")
        guard let did = UInt32(stRight.virtualDisplayId), did != 0 else {
            XCTFail("Expected non-zero CGDirectDisplayID")
            return
        }

        usleep(300_000)
        let afterIds = activeDisplayIDs()
        let bRight = CGDisplayBounds(did)
        print("[VDisplayQA] created did=\(did) afterIds=\(afterIds) mirrorSet=\(CGDisplayIsInMirrorSet(did)) rightBounds=\(bRight)")
        XCTAssertTrue(afterIds.contains(did), "Virtual display ID \(did) not present in CGGetActiveDisplayList")
        XCTAssertGreaterThanOrEqual(afterIds.count, baselineCount + 1, "Expected active display count to increase")
        XCTAssertEqual(CGDisplayIsInMirrorSet(did), 0, "Wireless secondary display must NOT be mirrored")
        XCTAssertGreaterThanOrEqual(bRight.origin.x, mainBounds.maxX - 4, "Right placement bounds mismatch: \(bRight) vs main \(mainBounds)")

        // 2. Live in-place reposition to LEFT (same display ID -> proves zero teardown / zero Sunshine restart)
        let stLeft = mgr.setVirtualDisplay(
            enabled: true,
            width: 2388,
            height: 1668,
            fps: 60,
            hiDPI: true,
            mode: .extend,
            placement: .left,
            rebindHost: false
        )
        XCTAssertTrue(stLeft.ok)
        XCTAssertEqual(stLeft.virtualDisplayId, String(did), "Live reposition should preserve the same CGDirectDisplayID")
        usleep(250_000)
        let bLeft = CGDisplayBounds(did)
        print("[VDisplayQA] leftBounds=\(bLeft)")
        XCTAssertLessThanOrEqual(bLeft.maxX, mainBounds.minX + 4, "Left placement bounds mismatch: \(bLeft) vs main \(mainBounds)")

        // 3. Live in-place reposition to TOP
        let stTop = mgr.setVirtualDisplay(
            enabled: true,
            width: 2388,
            height: 1668,
            fps: 60,
            hiDPI: true,
            mode: .extend,
            placement: .top,
            rebindHost: false
        )
        XCTAssertTrue(stTop.ok)
        XCTAssertEqual(stTop.virtualDisplayId, String(did))
        usleep(250_000)
        let bTop = CGDisplayBounds(did)
        print("[VDisplayQA] topBounds=\(bTop)")
        XCTAssertLessThanOrEqual(bTop.maxY, mainBounds.minY + 4, "Top placement bounds mismatch: \(bTop) vs main \(mainBounds)")

        // 4. Live in-place reposition to BOTTOM
        let stBottom = mgr.setVirtualDisplay(
            enabled: true,
            width: 2388,
            height: 1668,
            fps: 60,
            hiDPI: true,
            mode: .extend,
            placement: .bottom,
            rebindHost: false
        )
        XCTAssertTrue(stBottom.ok)
        XCTAssertEqual(stBottom.virtualDisplayId, String(did))
        usleep(250_000)
        let bBottom = CGDisplayBounds(did)
        print("[VDisplayQA] bottomBounds=\(bBottom)")
        XCTAssertGreaterThanOrEqual(bBottom.minY, mainBounds.maxY - 4, "Bottom placement bounds mismatch: \(bBottom) vs main \(mainBounds)")

        // 5. Clean teardown removes the virtual display ID and restores baseline display layout
        let stOff = mgr.setVirtualDisplay(enabled: false, rebindHost: false)
        XCTAssertTrue(stOff.ok)
        XCTAssertFalse(stOff.virtualDisplayActive)
        XCTAssertEqual(stOff.virtualDisplayMode, "none")
        var teardownIds = activeDisplayIDs()
        for step in 1...20 {
            usleep(100_000)
            teardownIds = activeDisplayIDs()
            if !teardownIds.contains(did) && teardownIds == baselineIds {
                print("[VDisplayQA] teardown +\(step * 100)ms active=\(teardownIds)")
                break
            }
        }
        XCTAssertFalse(teardownIds.contains(did), "Virtual display ID \(did) was not cleanly removed on teardown (active=\(teardownIds))")
        XCTAssertEqual(teardownIds, baselineIds, "Baseline display topology was not restored on teardown")
    }

    /// Real loopback PeerFS HTTP JSON roundtrip for `/peer/v1/display/status` and `/peer/v1/virtual-display`
    /// without touching or restarting any running Sunshine/nodedeck-host process.
    func testPeerFSVirtualDisplayHTTPRoundtrip() async throws {
        guard nd_vdisplay_is_supported() else {
            throw XCTSkip("CGVirtualDisplay not supported on this host")
        }

        let mgr = DisplayPrivacyManager.shared
        defer {
            _ = mgr.setVirtualDisplay(enabled: false, rebindHost: false)
        }
        _ = mgr.setVirtualDisplay(enabled: false, rebindHost: false)
        usleep(200_000)

        let testPort = 48135
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("nd-vdisp-peerfs-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let accessMgr = HostAccessManager(fileURL: tmpDir.appendingPathComponent("host_access.json"))
        let token = PeerFileAgentProtocol.deriveAuthToken(networkName: "vdisp-net", networkSecret: "vdisp-secret")
        let server = PeerFileTransferServer()
        server.setHostAccessHandlers(manager: accessMgr, certAuthorizer: { _, _, _ in true }, certRevoker: { _ in })
        server.setVirtualDisplayRebindHost(false)
        server.configure(authToken: token, port: testPort)
        defer { server.stop() }
        try await Task.sleep(nanoseconds: 150_000_000)

        let authResp = await PeerFileTransferClient.authorize(
            host: "127.0.0.1",
            port: testPort,
            authToken: token,
            password: accessMgr.currentPassword,
            clientId: "vdisp-qa-client",
            deviceName: "QAiPad",
            uniqueId: "vdisp-uid-1",
            certPem: "-----BEGIN CERTIFICATE-----\nTEST\n-----END CERTIFICATE-----",
            remember: true
        )
        XCTAssertTrue(authResp.ok)
        let clientTok = try XCTUnwrap(authResp.client_token)

        let initial = try await PeerFileTransferClient.getDisplayStatus(
            host: "127.0.0.1",
            port: testPort,
            authToken: token,
            clientToken: clientTok
        )
        XCTAssertTrue(initial.ok)
        XCTAssertEqual(initial.os, "macos")
        XCTAssertTrue(initial.virtualDisplaySupported)
        XCTAssertEqual(initial.virtualDisplayBackend, "cg_virtual_display")
        XCTAssertFalse(initial.virtualDisplayActive)

        let created = try await PeerFileTransferClient.setVirtualDisplay(
            host: "127.0.0.1",
            port: testPort,
            authToken: token,
            clientToken: clientTok,
            enabled: true,
            width: 2388,
            height: 1668,
            fps: 60,
            hiDPI: true,
            mode: .extend,
            placement: .right
        )
        XCTAssertTrue(created.ok, created.message)
        XCTAssertTrue(created.virtualDisplayActive)
        XCTAssertEqual(created.virtualDisplayMode, "extend")
        XCTAssertEqual(created.virtualDisplayPlacement, "right")
        XCTAssertEqual(created.virtualDisplayWidth, 2388)
        XCTAssertEqual(created.virtualDisplayHeight, 1668)
        XCTAssertEqual(created.virtualDisplayFps, 60)
        XCTAssertTrue(created.virtualDisplayHiDPI)
        let did = try XCTUnwrap(UInt32(created.virtualDisplayId))
        XCTAssertNotEqual(did, 0)

        // Live reposition over HTTP preserves exact same CGDirectDisplayID
        let moved = try await PeerFileTransferClient.setVirtualDisplay(
            host: "127.0.0.1",
            port: testPort,
            authToken: token,
            clientToken: clientTok,
            enabled: true,
            width: 2388,
            height: 1668,
            fps: 60,
            hiDPI: true,
            mode: .extend,
            placement: .left
        )
        XCTAssertTrue(moved.ok, moved.message)
        XCTAssertEqual(moved.virtualDisplayId, created.virtualDisplayId)
        XCTAssertEqual(moved.virtualDisplayPlacement, "left")

        // Disable over HTTP cleanly tears down the virtual display
        let off = try await PeerFileTransferClient.setVirtualDisplay(
            host: "127.0.0.1",
            port: testPort,
            authToken: token,
            clientToken: clientTok,
            enabled: false
        )
        XCTAssertTrue(off.ok, off.message)
        XCTAssertFalse(off.virtualDisplayActive)
        XCTAssertEqual(off.virtualDisplayMode, "none")

        var stillPresent = true
        for _ in 0..<20 {
            usleep(100_000)
            if !activeDisplayIDs().contains(did) {
                stillPresent = false
                break
            }
        }
        XCTAssertFalse(stillPresent, "Virtual display ID \(did) remained active after PeerFS disable")
    }

    /// Verifies host-side safety watchdog thresholds:
    /// - 5 idle ticks when no stream ever connected (~15s at 3s timer cadence)
    /// - 2 idle ticks once a stream has been observed and then drops (~6s)
    func testWatchdogAutoTeardownLogic() throws {
        guard nd_vdisplay_is_supported() else {
            throw XCTSkip("CGVirtualDisplay not supported on this host")
        }

        let mgr = DisplayPrivacyManager.shared
        defer {
            _ = mgr.setVirtualDisplay(enabled: false, rebindHost: false)
        }
        _ = mgr.setVirtualDisplay(enabled: false, rebindHost: false)
        usleep(200_000)

        // Phase A: never saw an active stream -> tears down on 5th idle tick
        let stA = mgr.setVirtualDisplay(
            enabled: true,
            width: 1920,
            height: 1200,
            fps: 60,
            hiDPI: true,
            mode: .extend,
            placement: .right,
            rebindHost: false
        )
        XCTAssertTrue(stA.ok && stA.virtualDisplayActive)
        for tick in 1...4 {
            mgr.watchdogTick(hasActiveStream: false, rebindHost: false)
            XCTAssertNotEqual(nd_vdisplay_current_id(), 0, "Watchdog tore down prematurely at idle tick \(tick)")
        }
        mgr.watchdogTick(hasActiveStream: false, rebindHost: false)
        XCTAssertEqual(nd_vdisplay_current_id(), 0, "Watchdog should tear down virtual display on 5th idle tick")
        usleep(200_000)

        // Phase B: stream observed -> stays alive while streaming, then tears down on 2nd idle tick after drop
        let stB = mgr.setVirtualDisplay(
            enabled: true,
            width: 1920,
            height: 1200,
            fps: 60,
            hiDPI: true,
            mode: .extend,
            placement: .right,
            rebindHost: false
        )
        XCTAssertTrue(stB.ok && stB.virtualDisplayActive)
        mgr.watchdogTick(hasActiveStream: false, rebindHost: false)
        mgr.watchdogTick(hasActiveStream: true, rebindHost: false)
        mgr.watchdogTick(hasActiveStream: true, rebindHost: false)
        XCTAssertNotEqual(nd_vdisplay_current_id(), 0, "Watchdog must keep virtual display alive while stream is active")

        mgr.watchdogTick(hasActiveStream: false, rebindHost: false)
        XCTAssertNotEqual(nd_vdisplay_current_id(), 0, "Watchdog should allow 1 grace tick after stream ends")

        mgr.watchdogTick(hasActiveStream: false, rebindHost: false)
        XCTAssertEqual(nd_vdisplay_current_id(), 0, "Watchdog should tear down virtual display on 2nd idle tick after stream drop")
    }

    /// Verifies that `DisplayPrivacyManager` serializes concurrent `setVirtualDisplay` calls and
    /// immediately bumps `operationGeneration` on `enabled: false`, aborting an in-flight `enabled: true`
    /// cleanly with zero zombie virtual display and restoring the baseline display list.
    func testOperationGenerationCancelsStaleRacedVirtualDisplayEnable() throws {
        guard nd_vdisplay_is_supported() else {
            throw XCTSkip("CGVirtualDisplay not supported on this host")
        }

        let mgr = DisplayPrivacyManager.shared
        defer {
            _ = mgr.setVirtualDisplay(enabled: false, rebindHost: false)
        }

        _ = mgr.setVirtualDisplay(enabled: false, rebindHost: false)
        usleep(250_000)
        let baselineIds = activeDisplayIDs()
        let genBefore = mgr.currentOperationGeneration

        let enableDone = expectation(description: "raced enable finished")
        let disableDone = expectation(description: "disable finished")
        var enableResult: DisplayPrivacyStatus?
        var disableResult: DisplayPrivacyStatus?

        DispatchQueue.global(qos: .userInitiated).async {
            enableResult = mgr.setVirtualDisplay(
                enabled: true,
                width: 1920,
                height: 1080,
                fps: 60,
                hiDPI: true,
                mode: .extend,
                placement: .right,
                rebindHost: false
            )
            enableDone.fulfill()
        }

        // Fire disable ~120ms later while enable is mid-create / mid-350ms WindowServer settle wait
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + .milliseconds(120)) {
            disableResult = mgr.setVirtualDisplay(enabled: false, rebindHost: false)
            disableDone.fulfill()
        }

        wait(for: [enableDone, disableDone], timeout: 10.0)

        XCTAssertGreaterThanOrEqual(mgr.currentOperationGeneration, genBefore + 2)
        XCTAssertEqual(enableResult?.ok, false, "Stale enable should abort instead of succeeding after disable")
        XCTAssertEqual(disableResult?.ok, true)
        XCTAssertEqual(disableResult?.virtualDisplayActive, false)
        XCTAssertEqual(nd_vdisplay_current_id(), 0, "No zombie virtual display may remain after raced cancel")

        var restoredIds = activeDisplayIDs()
        for _ in 0..<25 {
            if restoredIds == baselineIds {
                break
            }
            usleep(100_000)
            restoredIds = activeDisplayIDs()
        }
        XCTAssertEqual(restoredIds, baselineIds, "Baseline displays \(baselineIds) were not restored after raced cancel (got \(restoredIds))")
    }

    /// Verifies synchronous PeerFS teardown helpers (`setVirtualDisplaySync`, `setPrivacyScreenSync`, `revokeSelfSync`)
    /// and that `POST /peer/v1/revoke_self` restores an active virtual display when no stream is running.
    func testSyncPeerFSTeardownAndRevokeSelfSafety() async throws {
        guard nd_vdisplay_is_supported() else {
            throw XCTSkip("CGVirtualDisplay not supported on this host")
        }

        let mgr = DisplayPrivacyManager.shared
        defer {
            _ = mgr.setVirtualDisplay(enabled: false, rebindHost: false)
        }
        _ = mgr.setVirtualDisplay(enabled: false, rebindHost: false)
        usleep(200_000)

        let testPort = 48136
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("nd-sync-teardown-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let accessMgr = HostAccessManager(fileURL: tmpDir.appendingPathComponent("host_access.json"))
        let token = PeerFileAgentProtocol.deriveAuthToken(networkName: "sync-net", networkSecret: "sync-secret")
        let server = PeerFileTransferServer()
        server.setHostAccessHandlers(manager: accessMgr, certAuthorizer: { _, _, _ in true }, certRevoker: { _ in })
        server.setVirtualDisplayRebindHost(false)
        server.configure(authToken: token, port: testPort)
        defer { server.stop() }
        try await Task.sleep(nanoseconds: 150_000_000)

        let authResp = await PeerFileTransferClient.authorize(
            host: "127.0.0.1",
            port: testPort,
            authToken: token,
            password: accessMgr.currentPassword,
            clientId: "sync-teardown-client",
            deviceName: "SyncTestMac",
            uniqueId: "sync-uid-1",
            certPem: "-----BEGIN CERTIFICATE-----\nTEST\n-----END CERTIFICATE-----",
            remember: false
        )
        XCTAssertTrue(authResp.ok)
        let clientTok = try XCTUnwrap(authResp.client_token)

        let created = try await PeerFileTransferClient.setVirtualDisplay(
            host: "127.0.0.1",
            port: testPort,
            authToken: token,
            clientToken: clientTok,
            enabled: true,
            width: 1920,
            height: 1080,
            fps: 60,
            hiDPI: true,
            mode: .extend,
            placement: .right
        )
        XCTAssertTrue(created.ok && created.virtualDisplayActive)
        XCTAssertNotEqual(nd_vdisplay_current_id(), 0)

        // Verify synchronous privacy(false) and virtualDisplay(false) helpers round-trip cleanly
        XCTAssertTrue(PeerFileTransferClient.setPrivacyScreenSync(
            host: "127.0.0.1",
            port: testPort,
            authToken: token,
            clientToken: clientTok,
            enabled: false,
            timeout: 2.0
        ))
        XCTAssertTrue(PeerFileTransferClient.setVirtualDisplaySync(
            host: "127.0.0.1",
            port: testPort,
            authToken: token,
            clientToken: clientTok,
            enabled: false,
            timeout: 3.0
        ))
        XCTAssertEqual(nd_vdisplay_current_id(), 0)

        // Re-enable virtual display, then verify revokeSelfSync restores it when no stream is active
        let recreated = try await PeerFileTransferClient.setVirtualDisplay(
            host: "127.0.0.1",
            port: testPort,
            authToken: token,
            clientToken: clientTok,
            enabled: true,
            width: 1920,
            height: 1080,
            fps: 60,
            hiDPI: true,
            mode: .extend,
            placement: .right
        )
        XCTAssertTrue(recreated.ok && recreated.virtualDisplayActive)
        XCTAssertNotEqual(nd_vdisplay_current_id(), 0)

        let revokedOk = PeerFileTransferClient.revokeSelfSync(
            host: "127.0.0.1",
            port: testPort,
            authToken: token,
            clientToken: clientTok,
            timeout: 3.0
        )
        XCTAssertTrue(revokedOk)
        XCTAssertEqual(nd_vdisplay_current_id(), 0, "revoke_self must restore virtual display when no stream is active")
    }

    /// Regression test: Rust `nodedeck-mesh-daemon` overwrites `account.json` with nested snake_case
    /// (`server_url`, `user.username`, `device.device_id`, `device.virtual_ip`). Swift `AccountSession`
    /// MUST decode it seamlessly so macOS upgrades/restarts never force re-login.
    func testAccountSessionDecodesRustMeshDaemonFormat() throws {
        let rustJSON = """
        {
          "server_url": "https://example.test/nodedeck-api",
          "token": "tok_test_1234567890",
          "ssh_user": "mac",
          "user": { "id": 1, "username": "alice", "display_name": "Alice", "avatar": "a.png" },
          "device": {
            "device_id": "mac-primary",
            "device_name": "MacBook-Pro",
            "virtual_ip": "10.99.0.10",
            "virtual_cidr": "10.99.0.10/24"
          },
          "mesh": {
            "network_name": "nd-net",
            "network_secret": "nd-sec",
            "subnet": "10.99.0.0/24",
            "seed_uri": "tcp://seed.test:11010",
            "listen_port": 11010
          }
        }
        """
        let decoded = try JSONDecoder().decode(AccountSession.self, from: Data(rustJSON.utf8))
        XCTAssertTrue(decoded.isLoggedIn)
        XCTAssertEqual(decoded.serverUrl, "https://example.test/nodedeck-api")
        XCTAssertEqual(decoded.username, "alice")
        XCTAssertEqual(decoded.displayName, "Alice")
        XCTAssertEqual(decoded.avatar, "a.png")
        XCTAssertEqual(decoded.token, "tok_test_1234567890")
        XCTAssertEqual(decoded.deviceId, "mac-primary")
        XCTAssertEqual(decoded.deviceName, "MacBook-Pro")
        XCTAssertEqual(decoded.virtualIp, "10.99.0.10")
        XCTAssertEqual(decoded.virtualCidr, "10.99.0.10/24")
        XCTAssertEqual(decoded.mesh?.networkName, "nd-net")

        // Round-trip encode must preserve both Swift camelCase and Rust nested snake_case keys
        let reencoded = try JSONEncoder().encode(decoded)
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: reencoded) as? [String: Any])
        XCTAssertEqual(obj["username"] as? String, "alice")
        XCTAssertEqual(obj["server_url"] as? String, "https://example.test/nodedeck-api")
        let nestedUser = try XCTUnwrap(obj["user"] as? [String: Any])
        XCTAssertEqual(nestedUser["username"] as? String, "alice")
        let nestedDev = try XCTUnwrap(obj["device"] as? [String: Any])
        XCTAssertEqual(nestedDev["device_id"] as? String, "mac-primary")
    }

    func testPrivacyScreenExternalMonitorBlackoutLUTAndRestore() {
        let manager = DisplayPrivacyManager.shared
        let physID = CGMainDisplayID()
        defer {
            _ = manager.setPrivacyScreen(enabled: false)
        }

        let enabledStatus = manager.setPrivacyScreen(enabled: true)
        XCTAssertTrue(enabledStatus.ok, "Privacy screen must succeed on external/built-in monitors: \(enabledStatus.message)")
        XCTAssertTrue(enabledStatus.privacyActive)
        XCTAssertTrue(
            enabledStatus.privacyMethod.contains("gamma_lut"),
            "Expected gamma_lut privacy method, got: \(enabledStatus.privacyMethod)"
        )

        var rMin: CGGammaValue = -1, rMax: CGGammaValue = -1, rGam: CGGammaValue = -1
        var gMin: CGGammaValue = -1, gMax: CGGammaValue = -1, gGam: CGGammaValue = -1
        var bMin: CGGammaValue = -1, bMax: CGGammaValue = -1, bGam: CGGammaValue = -1
        let getErr = CGGetDisplayTransferByFormula(
            physID, &rMin, &rMax, &rGam, &gMin, &gMax, &gGam, &bMin, &bMax, &bGam
        )
        XCTAssertEqual(getErr, .success)
        XCTAssertEqual(rMax, 0.0, accuracy: 0.001, "Physical monitor Red LUT max must be 0.0")
        XCTAssertEqual(gMax, 0.0, accuracy: 0.001, "Physical monitor Green LUT max must be 0.0")
        XCTAssertEqual(bMax, 0.0, accuracy: 0.001, "Physical monitor Blue LUT max must be 0.0")

        let disabledStatus = manager.setPrivacyScreen(enabled: false)
        XCTAssertTrue(disabledStatus.ok)
        XCTAssertFalse(disabledStatus.privacyActive)

        let restoreErr = CGGetDisplayTransferByFormula(
            physID, &rMin, &rMax, &rGam, &gMin, &gMax, &gGam, &bMin, &bMax, &bGam
        )
        XCTAssertEqual(restoreErr, .success)
        XCTAssertEqual(rMax, 1.0, accuracy: 0.01, "Physical monitor Red LUT max must restore to 1.0")
        XCTAssertEqual(gMax, 1.0, accuracy: 0.01, "Physical monitor Green LUT max must restore to 1.0")
        XCTAssertEqual(bMax, 1.0, accuracy: 0.01, "Physical monitor Blue LUT max must restore to 1.0")
    }

    func testPrivacyScreenWithMatchClientMirrorDisplay() {
        let manager = DisplayPrivacyManager.shared
        let physID = CGMainDisplayID()
        let initialCount = activeDisplayIDs().count
        defer {
            _ = manager.setPrivacyScreen(enabled: false)
            _ = manager.setVirtualDisplay(enabled: false, rebindHost: false)
        }

        let vdOn = manager.setVirtualDisplay(
            enabled: true,
            width: 1920,
            height: 1200,
            fps: 60,
            hiDPI: true,
            mode: .matchClient,
            placement: .right,
            rebindHost: false
        )
        XCTAssertTrue(vdOn.ok, "matchClient virtual display failed: \(vdOn.message)")

        let privOn = manager.setPrivacyScreen(enabled: true)
        XCTAssertTrue(privOn.ok, "Privacy screen under matchClient mirror failed: \(privOn.message)")
        XCTAssertTrue(privOn.privacyActive)
        XCTAssertTrue(privOn.privacyMethod.contains("gamma_lut"))

        var rMin: CGGammaValue = -1, rMax: CGGammaValue = -1, rGam: CGGammaValue = -1
        var gMin: CGGammaValue = -1, gMax: CGGammaValue = -1, gGam: CGGammaValue = -1
        var bMin: CGGammaValue = -1, bMax: CGGammaValue = -1, bGam: CGGammaValue = -1
        let getErr = CGGetDisplayTransferByFormula(
            physID, &rMin, &rMax, &rGam, &gMin, &gMax, &gGam, &bMin, &bMax, &bGam
        )
        XCTAssertEqual(getErr, .success)
        XCTAssertEqual(rMax, 0.0, accuracy: 0.001, "Mirrored physical monitor Red LUT max must be 0.0")
        XCTAssertEqual(gMax, 0.0, accuracy: 0.001, "Mirrored physical monitor Green LUT max must be 0.0")
        XCTAssertEqual(bMax, 0.0, accuracy: 0.001, "Mirrored physical monitor Blue LUT max must be 0.0")

        let vdOff = manager.setVirtualDisplay(enabled: false, rebindHost: false)
        XCTAssertTrue(vdOff.ok)
        XCTAssertFalse(vdOff.privacyActive)
        XCTAssertEqual(activeDisplayIDs().count, initialCount)

        let restoreErr = CGGetDisplayTransferByFormula(
            physID, &rMin, &rMax, &rGam, &gMin, &gMax, &gGam, &bMin, &bMax, &bGam
        )
        XCTAssertEqual(restoreErr, .success)
        XCTAssertEqual(rMax, 1.0, accuracy: 0.01)
    }

    private func activeDisplayIDs() -> [CGDirectDisplayID] {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(16, &ids, &count) == .success else { return [] }
        return Array(ids.prefix(Int(count)))
    }
}
