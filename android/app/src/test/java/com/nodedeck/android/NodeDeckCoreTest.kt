package com.nodedeck.android

import com.nodedeck.android.core.ControlPlaneClient
import com.nodedeck.android.core.ControlPlaneHttpException
import com.nodedeck.android.core.PeerFileClient
import com.nodedeck.android.core.RemoteMetricsParser
import com.nodedeck.android.core.SSHHost
import com.nodedeck.android.core.SshConfigParser
import com.nodedeck.android.core.StreamQualityMath
import com.nodedeck.android.core.StreamRefreshRate
import com.nodedeck.android.core.StreamResolutionPreset
import com.nodedeck.android.stream.ViewportTransformState
import com.nodedeck.android.ui.Vt100Emulator
import kotlinx.serialization.json.Json
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test

class NodeDeckCoreTest {

    @Test
    fun testStreamRefreshRatesAndBitrateScaling() {
        assertEquals(listOf(30, 60, 120, 144, 165), StreamRefreshRate.entries.map { it.fps })

        val b1080p60 = StreamQualityMath.recommendedBitrateKbps(1920, 1080, 60)
        val b1080p165 = StreamQualityMath.recommendedBitrateKbps(1920, 1080, 165)
        val b4k165 = StreamQualityMath.recommendedBitrateKbps(3840, 2160, 165)

        assertEquals(20_000, b1080p60)
        assertTrue(b1080p165 > b1080p60)
        assertTrue(b4k165 >= b1080p165)
        assertTrue(b4k165 <= 120_000)
        assertEquals(StreamResolutionPreset.UHD_4K, StreamResolutionPreset.fromDimensions(3840, 2160))
    }

    @Test
    fun testPeerFileClientAuthTokenParityWithDesktop() {
        val tok = PeerFileClient.deriveAuthToken("mesh-alpha", "s3cr3t")
        assertEquals(64, tok.length)
        assertEquals(tok, PeerFileClient.deriveAuthToken("  mesh-alpha ", " s3cr3t  "))
        assertEquals("", PeerFileClient.deriveAuthToken("", "s3cr3t"))
        assertEquals("", PeerFileClient.deriveAuthToken("mesh-alpha", ""))
    }

    @Test
    fun testSshConfigParser() {
        val raw = """
            Host *
              ServerAliveInterval 60

            Host gpu-node
              HostName 192.0.2.50
              User ubuntu
              Port 2222

            Host cluster-node
              HostName 198.51.100.12
              User researcher
              ProxyJump gpu-node
        """.trimIndent()

        val hosts = SshConfigParser.parseHosts(raw)
        assertEquals(2, hosts.size)
        assertEquals("gpu-node", hosts[0].alias)
        assertEquals("192.0.2.50", hosts[0].hostName)
        assertEquals("ubuntu", hosts[0].user)
        assertEquals(2222, hosts[0].port)
        assertEquals("cluster-node", hosts[1].alias)
        assertEquals("gpu-node", hosts[1].proxyJumpAlias)
    }

    @Test
    fun testRemoteMetricsParser() {
        val sample = """
            NODEDECK_BEGIN
            HOSTNAME=lab-gpu-01
            OS=Ubuntu 24.04.1 LTS
            KERNEL=6.8.0-45-generic
            ARCH=x86_64
            USER=ubuntu
            HOME_DIR=/home/ubuntu
            CANDIDATE_DIR=/home/ubuntu/workspace
            CPU_MODEL=Example CPU 32-Core
            CPU_CORES=32
            CPU_USAGE=18.5
            LOAD1=1.20
            LOAD5=0.95
            LOAD15=0.80
            UPTIME_SECONDS=86400
            MEM_TOTAL=137438953472
            MEM_AVAILABLE=100000000000
            SWAP_TOTAL=8589934592
            SWAP_FREE=8589934592
            DISK_TOTAL=2000000000000
            DISK_USED=500000000000
            DISK_AVAILABLE=1500000000000
            GPU=NVIDIA Example GPU, 42, 8192, 32768, 54, 210.5, active
            PROC=python3|120.5|14.2
            SCRIPT_MS=215
            NODEDECK_END
        """.trimIndent()

        val parsed = RemoteMetricsParser.parse(sample)
        assertNotNull(parsed)
        requireNotNull(parsed)
        assertEquals("lab-gpu-01", parsed.hostname)
        assertEquals(32, parsed.cpuCores)
        assertEquals(18.5, parsed.cpuUsage, 0.01)
        assertEquals(1, parsed.gpus.size)
        assertEquals("NVIDIA Example GPU", parsed.gpus[0].name)
        assertEquals(42.0, parsed.gpus[0].utilization ?: 0.0, 0.01)
        assertEquals(1, parsed.processes.size)
        assertEquals("python3", parsed.processes[0].command)
        assertEquals(listOf("/home/ubuntu/workspace"), parsed.candidateDirectories)
    }

    @Test
    fun testVt100EmulatorBackspaceAndEraseLine() {
        val emu = Vt100Emulator(initialCols = 40, initialRows = 10)
        emu.feed("hello world\b\b\b\b\b\u001B[Knodedeck".toByteArray(Charsets.UTF_8))
        val snap = emu.snapshot()
        val line0 = snap.lines[0].map { it.ch }.joinToString("").trimEnd()
        assertEquals("hello nodedeck", line0)
        assertEquals(0, snap.cursorRow)
        assertEquals(14, snap.cursorCol)
    }

    @Test
    fun testViewportTransformZoomPanAndInverseMapping() {
        val vp = ViewportTransformState()
        // Landscape phone 2400x1080 displaying 16:9 video (1920x1080) with black pillarbox margins
        vp.updateBounds(containerW = 2400f, containerH = 1080f, baseSurfaceW = 1920f, baseSurfaceH = 1080f)

        // At 1.0x, screen center maps to exact video center (960, 540)
        val (cx1, cy1) = vp.screenToVideo(1200f, 540f, 1920, 1080)
        assertEquals(960, cx1)
        assertEquals(540, cy1)

        // Zoom to 2.0x centered on top-left quadrant of video (x=720 -> local 480, y=270 -> local 270)
        vp.applyZoomAndPan(newScale = 2.0f, focalX = 720f, focalY = 270f, panDeltaX = 0f, panDeltaY = 0f)
        assertEquals(2.0f, vp.zoomScale, 0.001f)
        // Focal point on screen should still map to the same video coordinate (480, 270)
        val (fx, fy) = vp.screenToVideo(720f, 270f, 1920, 1080)
        assertEquals(480, fx)
        assertEquals(270, fy)

        // Pan clamping: cannot pan past zoomed surface edges
        vp.applyPanOnly(panDeltaX = 10_000f, panDeltaY = -10_000f)
        val maxPanX = (1920f * 2.0f - 2400f) / 2f // 720
        val maxPanY = (1080f * 2.0f - 1080f) / 2f // 540
        assertEquals(maxPanX, vp.panX, 0.01f)
        assertEquals(-maxPanY, vp.panY, 0.01f)

        // Snap near unity resets cleanly
        vp.setPresetScale(1.03f)
        vp.snapIfNearUnity()
        assertEquals(1.0f, vp.zoomScale, 0.001f)
        assertEquals(0f, vp.panX, 0.001f)
        assertEquals(0f, vp.panY, 0.001f)
    }

    @Test
    fun testSshHostBackwardCompatibleJsonDecoding() {
        val json = Json { ignoreUnknownKeys = true }
        val legacyJson = """
            {
              "id": "host-legacy-1",
              "alias": "lab-server",
              "hostName": "10.66.0.21",
              "user": "ubuntu",
              "port": 2222
            }
        """.trimIndent()
        val legacy = json.decodeFromString<SSHHost>(legacyJson)
        assertEquals("host-legacy-1", legacy.id)
        assertEquals("lab-server", legacy.alias)
        assertEquals("10.66.0.21", legacy.hostName)
        assertEquals("ubuntu", legacy.user)
        assertEquals(2222, legacy.port)
        assertEquals("", legacy.deviceId)
        assertEquals("manual", legacy.source)

        val cloudJson = """
            {
              "id": "host-cloud-1",
              "alias": "studio-mac",
              "hostName": "10.66.0.12",
              "deviceId": "mac-abc123",
              "source": "account"
            }
        """.trimIndent()
        val cloud = json.decodeFromString<SSHHost>(cloudJson)
        assertEquals("mac-abc123", cloud.deviceId)
        assertEquals("account", cloud.source)
    }

    @Test
    fun testControlPlaneHttpExceptionAndRevokeStatusHandling() = kotlinx.coroutines.runBlocking {
        val directErr = ControlPlaneHttpException(401, "invalid token")
        assertEquals(401, directErr.statusCode)
        assertEquals("invalid token", directErr.message)
        assertTrue(IllegalStateException::class.java.isInstance(directErr))

        val nextStatus = java.util.concurrent.atomic.AtomicInteger(200)
        val nextBody = java.util.concurrent.atomic.AtomicReference("""{"ok":true}""")
        val server = java.net.ServerSocket(0)
        val port = server.localPort
        val serverThread = Thread {
            while (!server.isClosed) {
                val sock = try { server.accept() } catch (_: Exception) { break }
                sock.use { s ->
                    val reader = s.getInputStream().bufferedReader()
                    var contentLength = 0
                    while (true) {
                        val line = reader.readLine() ?: break
                        if (line.isEmpty()) break
                        if (line.startsWith("Content-Length:", ignoreCase = true)) {
                            contentLength = line.substringAfter(":").trim().toIntOrNull() ?: 0
                        }
                    }
                    if (contentLength > 0) {
                        val buf = CharArray(contentLength)
                        var read = 0
                        while (read < contentLength) {
                            val n = reader.read(buf, read, contentLength - read)
                            if (n <= 0) break
                            read += n
                        }
                    }
                    val status = nextStatus.get()
                    val bodyBytes = nextBody.get().toByteArray(Charsets.UTF_8)
                    val reason = when (status) {
                        200 -> "OK"
                        401 -> "Unauthorized"
                        404 -> "Not Found"
                        else -> "Error"
                    }
                    val resp = "HTTP/1.1 $status $reason\r\n" +
                        "Content-Type: application/json\r\n" +
                        "Content-Length: ${bodyBytes.size}\r\n" +
                        "Connection: close\r\n\r\n"
                    val out = s.getOutputStream()
                    out.write(resp.toByteArray(Charsets.US_ASCII))
                    out.write(bodyBytes)
                    out.flush()
                }
            }
        }.apply { isDaemon = true; start() }

        val client = ControlPlaneClient()
        val baseUrl = "http://127.0.0.1:$port"
        try {
            // 1. revokeDevice HTTP 200 -> success
            nextStatus.set(200)
            nextBody.set("""{"ok":true}""")
            client.revokeDevice(baseUrl, "tok", deviceId = "dev-1", virtualIp = "10.66.0.12")

            // 2. revokeDevice HTTP 404 -> idempotent success (already deleted on cloud)
            nextStatus.set(404)
            nextBody.set("""{"error":"device not found"}""")
            client.revokeDevice(baseUrl, "tok", deviceId = "dev-1", virtualIp = "10.66.0.12")

            // 3. revokeDevice HTTP 500 -> ControlPlaneHttpException(500)
            nextStatus.set(500)
            nextBody.set("""{"error":"database busy"}""")
            try {
                client.revokeDevice(baseUrl, "tok", deviceId = "dev-1")
                fail("Expected ControlPlaneHttpException on HTTP 500")
            } catch (e: ControlPlaneHttpException) {
                assertEquals(500, e.statusCode)
                assertEquals("database busy", e.message)
            }

            // 4. heartbeat HTTP 401 -> ControlPlaneHttpException(401)
            nextStatus.set(401)
            nextBody.set("""{"error":"session expired"}""")
            try {
                client.heartbeat(baseUrl, "expired-tok", "android-test", emptyList())
                fail("Expected ControlPlaneHttpException on HTTP 401")
            } catch (e: ControlPlaneHttpException) {
                assertEquals(401, e.statusCode)
                assertEquals("session expired", e.message)
            }
        } finally {
            server.close()
            serverThread.join(1000)
        }
    }

    @Test
    fun testAppUpdaterSemverSha256AndAndroidAssetSelection() {
        assertTrue(com.nodedeck.android.core.AppUpdater.isNewerVersion("v2.3.10", "2.3.9"))
        assertTrue(com.nodedeck.android.core.AppUpdater.isNewerVersion("2.4.0", "2.3.9"))
        assertEquals(false, com.nodedeck.android.core.AppUpdater.isNewerVersion("v2.3.9", "2.3.9"))
        assertEquals(false, com.nodedeck.android.core.AppUpdater.isNewerVersion("2.3.8", "2.3.9"))

        val sums = """
            924a687c42765ed2876c8acba5aef1cd047dcf543764aa0ab042c012ec2e320f  NodeDeck-android-arm64-v2.3.9.apk
            93309d5fa339132fd1a2317a6c6e31c9bd805f597a53fab0a8c98ad4bd956507 *NodeDeck-ios-arm64-v2.3.9.ipa
        """.trimIndent()
        val parsed = com.nodedeck.android.core.AppUpdater.parseSha256Sums(sums)
        assertEquals("924a687c42765ed2876c8acba5aef1cd047dcf543764aa0ab042c012ec2e320f", parsed["NodeDeck-android-arm64-v2.3.9.apk"])
        assertEquals("93309d5fa339132fd1a2317a6c6e31c9bd805f597a53fab0a8c98ad4bd956507", parsed["NodeDeck-ios-arm64-v2.3.9.ipa"])

        val assets = listOf(
            com.nodedeck.android.core.ReleaseAssetInfo("NodeDeck-macos-arm64-v2.3.10.zip", 1, "u1"),
            com.nodedeck.android.core.ReleaseAssetInfo("NodeDeck-android-arm64-v2.3.10.apk", 2, "u2"),
            com.nodedeck.android.core.ReleaseAssetInfo("NodeDeck-ios-arm64-v2.3.10.ipa", 3, "u3")
        )
        assertEquals("NodeDeck-android-arm64-v2.3.10.apk", com.nodedeck.android.core.AppUpdater.selectAndroidAsset(assets)?.name)
    }

    @Test
    fun testPeerClipboardHashParityAndMaxBytes() {
        assertEquals("", PeerFileClient.clipboardHash(""))
        val sample = "NodeDeck 无感剪贴板同步 🚀\nLine 2\tOK"
        val hash = PeerFileClient.clipboardHash(sample)
        assertEquals(64, hash.length)
        assertEquals(hash, PeerFileClient.clipboardHash(sample))
        assertEquals(256 * 1024, PeerFileClient.MAX_CLIPBOARD_BYTES)
    }

    @Test
    fun testUserAgreementPolicyVersionParity() {
        assertEquals("2026-12-v1", com.nodedeck.android.ui.MainViewModel.CURRENT_TERMS_VERSION)
    }

    @Test
    fun testPeerHostMetricsJsonParsingAndConversion() {
        val sample = """
            {
              "ok": true,
              "os": "windows",
              "cpu_percent": 24.5,
              "cpu_cores": 16,
              "mem_used_mb": 12400,
              "mem_total_mb": 32768,
              "disk_used_pct": 42.1,
              "disk_free_gb": 512.4,
              "disk_total_gb": 1000.0,
              "load_1m": 1.25,
              "load_5m": 1.10,
              "load_15m": 0.95,
              "uptime": "3d 4h 12m",
              "hostname": "WIN-WORKSTATION",
              "os_version": "Windows 11 Pro 24H2",
              "kernel": "10.0.26100",
              "arch": "x86_64",
              "cpu_model": "AMD Ryzen 9 7950X",
              "gpus": [
                {
                  "index": 0,
                  "name": "NVIDIA GeForce RTX 4090",
                  "util_percent": 12.0,
                  "mem_used_mb": 1800,
                  "mem_total_mb": 16384,
                  "temp_c": 45
                }
              ]
            }
        """.trimIndent()

        val parsed = PeerFileClient.parseHostMetricsJson(sample)
        assertNotNull(parsed)
        requireNotNull(parsed)
        assertEquals("windows", parsed.os)
        assertEquals(24.5, parsed.cpuPercent, 0.01)
        assertEquals(16, parsed.cpuCores)
        assertEquals(12400.0, parsed.memUsedMb, 0.01)
        assertEquals(32768.0, parsed.memTotalMb, 0.01)
        assertEquals(1000.0, parsed.diskTotalGb, 0.01)
        assertEquals(3L * 86400L + 4L * 3600L + 12L * 60L, parsed.uptimeSeconds)
        assertEquals(1, parsed.gpus.size)
        assertEquals("NVIDIA GeForce RTX 4090", parsed.gpus[0].name)
        assertEquals(45.0, parsed.gpus[0].tempC ?: 0.0, 0.01)

        val hostMetrics = parsed.toHostMetrics(fallbackHostname = "fallback", fallbackHome = "C:\\Users\\Dev")
        assertEquals("WIN-WORKSTATION", hostMetrics.hostname)
        assertEquals("Windows 11 Pro 24H2", hostMetrics.os)
        assertEquals("x86_64", hostMetrics.arch)
        assertEquals("3d 4h 12m", hostMetrics.uptimeText)
        assertEquals(12400.0 / 32768.0, hostMetrics.memoryFraction, 0.002)
        assertEquals((1000.0 - 512.4) / 1000.0, hostMetrics.diskFraction, 0.002)
        assertEquals(1, hostMetrics.gpus.size)
        assertEquals(12.0, hostMetrics.gpus[0].utilization ?: 0.0, 0.01)
        assertEquals(1800.0 / 16384.0, hostMetrics.gpus[0].memoryFraction ?: 0.0, 0.002)

        // ok: false must be rejected
        assertEquals(null, PeerFileClient.parseHostMetricsJson("""{"ok":false,"error":"unauthorized"}"""))
        assertEquals(7325L, PeerFileClient.parseUptimeStringToSeconds("02:02:05"))
    }

    @Test
    fun testAppUpdaterPersistentCacheAndHttpRangeResume() = kotlinx.coroutines.runBlocking {
        val payload = ByteArray(96 * 1024) { ((it * 31) and 0xFF).toByte() }
        val expectedSha = java.security.MessageDigest.getInstance("SHA-256")
            .digest(payload).joinToString("") { "%02x".format(it) }
        val tmpDir = java.nio.file.Files.createTempDirectory("nd-updater-test").toFile()
        try {
            val requestCount = java.util.concurrent.atomic.AtomicInteger(0)
            val sawRangeHeader = java.util.concurrent.atomic.AtomicReference<String?>(null)
            val server = java.net.ServerSocket(0)
            val port = server.localPort
            val serverThread = Thread {
                while (!server.isClosed) {
                    val sock = try { server.accept() } catch (_: Exception) { break }
                    sock.use { s ->
                        val reader = s.getInputStream().bufferedReader()
                        var rangeHdr: String? = null
                        while (true) {
                            val line = reader.readLine() ?: break
                            if (line.isEmpty()) break
                            if (line.startsWith("Range:", ignoreCase = true)) {
                                rangeHdr = line.substringAfter(":").trim()
                            }
                        }
                        requestCount.incrementAndGet()
                        sawRangeHeader.set(rangeHdr)
                        val start = rangeHdr?.removePrefix("bytes=")?.substringBefore("-")?.toIntOrNull() ?: 0
                        val slice = payload.copyOfRange(start, payload.size)
                        val out = s.getOutputStream()
                        val statusLine = if (start > 0) "HTTP/1.1 206 Partial Content\r\n" else "HTTP/1.1 200 OK\r\n"
                        val headers = buildString {
                            append(statusLine)
                            append("Content-Length: ${slice.size}\r\n")
                            if (start > 0) {
                                append("Content-Range: bytes $start-${payload.size - 1}/${payload.size}\r\n")
                            }
                            append("Connection: close\r\n\r\n")
                        }
                        out.write(headers.toByteArray())
                        out.write(slice)
                        out.flush()
                    }
                }
            }.apply { isDaemon = true; start() }

            try {
                val info = com.nodedeck.android.core.ReleaseUpdateInfo(
                    currentVersion = "3.4.3",
                    latestVersion = "3.5.1",
                    releaseTitle = "NodeDeck v3.5.1",
                    releaseNotes = "Resume test",
                    releaseUrl = "https://example.test/release",
                    assetName = "NodeDeck-android-arm64-v3.5.1.apk",
                    downloadUrl = "http://127.0.0.1:$port/NodeDeck.apk",
                    assetSizeBytes = payload.size.toLong(),
                    expectedSha256 = expectedSha
                )

                // 1. Simulate a 50% downloaded .part file left on disk before app restart
                val half = payload.size / 2
                com.nodedeck.android.core.AppUpdater.saveCachedReleaseInfoToDir(tmpDir, info)
                java.io.File(tmpDir, "${info.assetName}.part").writeBytes(payload.copyOfRange(0, half))

                val restoredInfo = com.nodedeck.android.core.AppUpdater.loadCachedReleaseInfoFromDir(tmpDir, "3.4.3")
                assertNotNull(restoredInfo)
                assertEquals("3.5.1", restoredInfo?.latestVersion)

                val partial = com.nodedeck.android.core.AppUpdater.inspectCachedUpdateInDir(tmpDir, info)
                assertTrue(partial is com.nodedeck.android.core.CachedUpdateStatus.Partial)
                assertEquals(half.toLong(), (partial as com.nodedeck.android.core.CachedUpdateStatus.Partial).downloadedBytes)

                // 2. Resume download -> must send Range: bytes=<half>- and verify full SHA-256
                val apk = com.nodedeck.android.core.AppUpdater.downloadAndVerifyApkInDir(
                    updatesDir = tmpDir,
                    info = info,
                    onProgress = { _, _ -> },
                    onVerifying = {}
                )
                assertEquals("bytes=$half-", sawRangeHeader.get())
                assertEquals(1, requestCount.get())
                assertEquals(payload.size.toLong(), apk.length())
                assertEquals(expectedSha, com.nodedeck.android.core.AppUpdater.computeFileSha256(apk))

                // 3. Re-entering after app restart -> Complete cache hit with 0 HTTP requests!
                val complete = com.nodedeck.android.core.AppUpdater.inspectCachedUpdateInDir(tmpDir, info)
                assertTrue(complete is com.nodedeck.android.core.CachedUpdateStatus.Complete)
                val cachedApk = com.nodedeck.android.core.AppUpdater.downloadAndVerifyApkInDir(
                    updatesDir = tmpDir,
                    info = info,
                    onProgress = { _, _ -> },
                    onVerifying = {}
                )
                assertEquals(apk.absolutePath, cachedApk.absolutePath)
                assertEquals(1, requestCount.get())
            } finally {
                server.close()
                serverThread.join(1000)
            }
        } finally {
            tmpDir.deleteRecursively()
        }
    }
}
