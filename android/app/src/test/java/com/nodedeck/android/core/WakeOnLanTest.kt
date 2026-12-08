package com.nodedeck.android.core

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class WakeOnLanTest {
    @Test
    fun parseAndBuildMagicPacket() {
        val mac = WakeOnLan.parseMac("aa-bb-cc-dd-ee-02")!!
        assertArrayEquals(
            byteArrayOf(0xAA.toByte(), 0xBB.toByte(), 0xCC.toByte(), 0xDD.toByte(), 0xEE.toByte(), 0x02),
            mac
        )
        assertNull(WakeOnLan.parseMac("00:00:00:00:00:00"))
        assertNull(WakeOnLan.parseMac("ff:ff:ff:ff:ff:ff"))
        assertNull(WakeOnLan.parseMac("01:00:5e:00:00:01"))

        val pkt = WakeOnLan.buildMagicPacket(mac)
        assertEquals(102, pkt.size)
        for (i in 0 until 6) {
            assertEquals(0xFF.toByte(), pkt[i])
        }
        for (rep in 0 until 16) {
            val off = 6 + rep * 6
            assertArrayEquals(mac, pkt.copyOfRange(off, off + 6))
        }

        val targets = WakeOnLan.broadcastTargets(listOf("192.168.31.10", "192.168.31.20", "127.0.0.1"))
        assertTrue(targets.contains("255.255.255.255"))
        assertTrue(targets.contains("192.168.31.255"))
    }
}
