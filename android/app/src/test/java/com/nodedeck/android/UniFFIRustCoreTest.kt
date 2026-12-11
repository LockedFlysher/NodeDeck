package com.nodedeck.android

import com.nodedeck.android.core.AppUpdater
import com.nodedeck.android.core.PeerFileClient
import com.nodedeck.android.core.StreamQualityMath
import com.nodedeck.android.mesh.MeshConfigCodec
import com.nodedeck.android.ui.parseNodeDeckInvite
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import uniffi.nodedeck_ffi.FfiRoomPortRule
import uniffi.nodedeck_ffi.ffiBuildRoomEasytierToml
import uniffi.nodedeck_ffi.ffiDecodeRoomVoicePacket
import uniffi.nodedeck_ffi.ffiDeriveCollabPin
import uniffi.nodedeck_ffi.ffiEncodeRoomVoicePacket
import uniffi.nodedeck_ffi.ffiIsAllowedMeshOrLoopbackIp
import uniffi.nodedeck_ffi.ffiIsProtectedSecurityPath
import uniffi.nodedeck_ffi.ffiIsRoomMeshIp
import uniffi.nodedeck_ffi.nodedeckCoreVersion

/**
 * Live Kotlin -> JNA -> Rust `nodedeck-core` UniFFI bridge verification.
 * Runs on JVM against `target/release/libnodedeck_ffi.dylib` (and ships `libnodedeck_ffi.so` on Android arm64-v8a).
 */
class UniFFIRustCoreTest {

    @Test
    fun rustCoreBridgeParityEndToEnd() {
        assertTrue(nodedeckCoreVersion().isNotBlank())

        // PeerFS auth token & clipboard hash
        val token = PeerFileClient.deriveAuthToken("nodedeck-demo", "s3cr3t-mesh-key")
        assertEquals(64, token.length)
        assertEquals("", PeerFileClient.deriveAuthToken("", "abc"))
        assertEquals(64, PeerFileClient.clipboardHash("hello nodedeck").length)
        assertEquals("", PeerFileClient.clipboardHash(""))

        // Zero-Trust IP & protected security path checks
        assertTrue(ffiIsAllowedMeshOrLoopbackIp("10.99.0.1"))
        assertTrue(ffiIsAllowedMeshOrLoopbackIp("127.0.0.1"))
        assertFalse(ffiIsAllowedMeshOrLoopbackIp("10.100.1.2"))
        assertFalse(ffiIsAllowedMeshOrLoopbackIp("192.168.1.5"))
        assertTrue(ffiIsRoomMeshIp("10.100.1.5"))
        assertTrue(ffiIsProtectedSecurityPath("/home/user/.ssh/id_ed25519"))
        assertFalse(ffiIsProtectedSecurityPath("/home/user/Documents/notes.txt"))

        // EasyTier seed expansion + room Zero-Trust ACL TOML
        val seeds = MeshConfigCodec.expandSeedUris("tcp://example.com:11010")
        assertEquals(listOf("udp://example.com:11010", "tcp://example.com:11010"), seeds)
        val roomToml = ffiBuildRoomEasytierToml(
            deviceName = "android-phone",
            roomType = "game",
            roomVirtualCidr = "10.100.1.2/24",
            roomListenPort = 11020u,
            roomNetworkName = "nd-room-test",
            roomNetworkSecret = "secretkey",
            seedUri = "tcp://example.com:11010",
            devName = "",
            isHost = true,
            openPorts = listOf(FfiRoomPortRule(25565u, "tcp", "Minecraft")),
            routingMode = "auto"
        )
        assertTrue(roomToml.contains("default_action = 2"))
        assertTrue(roomToml.contains("ports = [\"25565\"]"))

        // Invite link parser parity
        val inv = parseNodeDeckInvite("[nodedeck][alice][邀请你来协作][C-8K4M9P2X] https://example.com/nodedeck-api/collab/C-8K4M9P2X")
        assertNotNull(inv)
        assertEquals("collab", inv!!.kind)
        assertEquals("C-8K4M9P2X", inv.code)
        assertEquals("alice", inv.inviter)
        assertEquals("https://example.com/nodedeck-api", inv.serverUrl)
        assertNull(parseNodeDeckInvite("   "))

        // Stream bitrate math, collab PIN, semver & SHA-256
        assertEquals(20_000, StreamQualityMath.recommendedBitrateKbps(1920, 1080, 60))
        val pin = ffiDeriveCollabPin("room-1", "sec-1", "10.100.1.2/24")
        assertEquals(4, pin.length)
        assertEquals(pin, ffiDeriveCollabPin("room-1", "sec-1", "10.100.1.2"))
        assertTrue(AppUpdater.isNewerVersion("v3.3.0", "3.2.5"))
        assertFalse(AppUpdater.isNewerVersion("3.3.0", "3.3.0"))
        val sums = AppUpdater.parseSha256Sums("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa  app.apk\n")
        assertEquals("a".repeat(64), sums["app.apk"])

        // Room voice wire packet round-trip
        val encoded = ffiEncodeRoomVoicePacket(7u, true, 99u, "Bob", byteArrayOf(1, 2, 3, 4))
        val decoded = ffiDecodeRoomVoicePacket(encoded)
        assertNotNull(decoded)
        assertTrue(decoded!!.speaking)
        assertEquals(99.toUByte(), decoded.level)
        assertEquals("Bob", decoded.senderName)
    }
}
