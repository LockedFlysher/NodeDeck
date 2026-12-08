package com.nodedeck.android.core

import java.net.DatagramPacket
import java.net.DatagramSocket
import java.net.Inet4Address
import java.net.InetAddress
import java.net.NetworkInterface

object WakeOnLan {
    fun parseMac(input: String): ByteArray? {
        val hex = input.trim().filter { it in '0'..'9' || it in 'a'..'f' || it in 'A'..'F' }
        if (hex.length != 12) return null
        val bytes = ByteArray(6)
        for (i in 0 until 6) {
            val v = hex.substring(i * 2, i * 2 + 2).toIntOrNull(16) ?: return null
            bytes[i] = v.toByte()
        }
        if (bytes.all { it == 0.toByte() } || bytes.all { it == 0xFF.toByte() }) return null
        if ((bytes[0].toInt() and 0x01) != 0) return null
        return bytes
    }

    fun buildMagicPacket(macBytes: ByteArray): ByteArray {
        val pkt = ByteArray(102)
        for (i in 0 until 6) pkt[i] = 0xFF.toByte()
        for (i in 0 until 16) {
            System.arraycopy(macBytes, 0, pkt, 6 + i * 6, 6)
        }
        return pkt
    }

    fun broadcastTargets(lanIps: List<String>): List<String> {
        val out = LinkedHashSet<String>()
        out.add("255.255.255.255")
        val allIps = ArrayList<String>(lanIps)
        runCatching {
            val ifaces = NetworkInterface.getNetworkInterfaces()
            while (ifaces != null && ifaces.hasMoreElements()) {
                val nif = ifaces.nextElement()
                if (!nif.isUp || nif.isLoopback) continue
                for (ia in nif.interfaceAddresses) {
                    ia.broadcast?.hostAddress?.let { out.add(it) }
                    val addr = ia.address
                    if (addr is Inet4Address && !addr.isLoopbackAddress && !addr.isLinkLocalAddress) {
                        addr.hostAddress?.let { allIps.add(it) }
                    }
                }
            }
        }
        for (raw in allIps) {
            val parts = raw.trim().split('.')
            if (parts.size != 4) continue
            val a = parts[0].toIntOrNull() ?: continue
            val b = parts[1].toIntOrNull() ?: continue
            val c = parts[2].toIntOrNull() ?: continue
            if (parts[3].toIntOrNull() == null) continue
            if (a == 127 || a == 0 || (a == 169 && b == 254)) continue
            out.add("$a.$b.$c.255")
        }
        return out.toList()
    }

    fun sendMagicPackets(macAddresses: List<String>, lanIps: List<String> = emptyList()): Int {
        val parsedMacs = LinkedHashMap<String, ByteArray>()
        for (raw in macAddresses) {
            val bytes = parseMac(raw) ?: continue
            val norm = bytes.joinToString(":") { "%02X".format(it.toInt() and 0xFF) }
            parsedMacs.putIfAbsent(norm, bytes)
        }
        if (parsedMacs.isEmpty()) return 0

        val targets = broadcastTargets(lanIps)
        val ports = intArrayOf(9, 7)
        var sentCount = 0
        runCatching {
            DatagramSocket().use { sock ->
                sock.broadcast = true
                for (macBytes in parsedMacs.values) {
                    val payload = buildMagicPacket(macBytes)
                    var anyOk = false
                    for (ip in targets) {
                        val addr = runCatching { InetAddress.getByName(ip) }.getOrNull() ?: continue
                        for (port in ports) {
                            val ok = runCatching {
                                sock.send(DatagramPacket(payload, payload.size, addr, port))
                                true
                            }.getOrDefault(false)
                            if (ok) anyOk = true
                        }
                    }
                    if (anyOk) sentCount++
                }
            }
        }
        return sentCount
    }
}
