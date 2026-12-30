package com.nodedeck.nodedeck_flutter

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Intent
import android.content.pm.ServiceInfo
import android.net.VpnService
import android.os.Build
import android.os.ParcelFileDescriptor
import android.util.Log
import com.easytier.jni.EasyTierJNI
import org.json.JSONArray
import org.json.JSONObject
import java.io.OutputStreamWriter
import java.net.HttpURLConnection
import java.net.URL
import java.util.concurrent.Executors
import java.util.concurrent.ScheduledFuture
import java.util.concurrent.TimeUnit

/**
 * Split-tunnel Android [VpnService] powered by embedded `libeasytier_android_jni.so`.
 *
 * Routes ONLY the private NodeDeck Mesh CIDR (e.g. `10.99.x.x/24`) through the TUN fd so
 * WAN / LAN / STUN traffic bypasses VPN with zero routing loop, while polling
 * `EasyTierJNI.collectNetworkInfos(16)` and pushing live peer transports straight into
 * embedded `nodedeck-engine` (`POST /api/mesh/mobile-status`).
 */
class NodeDeckMeshVpnService : VpnService() {
    companion object {
        private const val TAG = "NodeDeckMeshVPN"
        private const val CHANNEL_ID = "nodedeck_mesh_vpn"
        private const val NOTIFICATION_ID = 2099
        private const val DEFAULT_MTU = 1360

        const val ACTION_START = "com.nodedeck.nodedeck_flutter.mesh.START"
        const val ACTION_STOP = "com.nodedeck.nodedeck_flutter.mesh.STOP"
        const val EXTRA_INSTANCE_NAME = "instance_name"
        const val EXTRA_IPV4 = "ipv4"
        const val EXTRA_TOML = "toml"
        const val EXTRA_HOSTNAME = "hostname"
        const val EXTRA_ENGINE_PORT = "engine_port"
        const val EXTRA_ENGINE_TOKEN = "engine_token"

        @Volatile
        var isRunning: Boolean = false
            private set

        @Volatile
        var activeIpv4: String = ""
            private set

        @Volatile
        var lastError: String? = null
            private set

        @Volatile
        var peersCount: Int = 0
            private set
    }

    private val executor = Executors.newSingleThreadExecutor { r ->
        Thread(r, "nd-mesh-vpn").apply { isDaemon = true }
    }
    private val pollScheduler = Executors.newSingleThreadScheduledExecutor { r ->
        Thread(r, "nd-mesh-poll").apply { isDaemon = true }
    }
    private var vpnInterface: ParcelFileDescriptor? = null
    private var pollFuture: ScheduledFuture<*>? = null

    @Volatile
    private var activeTomlHash: Int = 0

    @Volatile
    private var activeInstanceName: String = "nodedeck-mesh"

    @Volatile
    private var enginePort: Int = 0

    @Volatile
    private var engineToken: String = ""

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        Log.i(TAG, "onStartCommand action=${intent?.action} flags=$flags startId=$startId")
        when (intent?.action) {
            ACTION_STOP -> {
                Log.i(TAG, "ACTION_STOP received — disconnecting Mesh VPN")
                startForegroundSafe(buildNotification("Disconnecting Mesh VPN…"))
                executor.execute {
                    stopMeshLocked()
                    stopForeground(STOP_FOREGROUND_REMOVE)
                    stopSelf()
                }
                return START_NOT_STICKY
            }
            else -> {
                val instanceName = intent?.getStringExtra(EXTRA_INSTANCE_NAME)?.trim()
                    .orEmpty().ifEmpty { "nodedeck-mesh" }
                val ipv4 = intent?.getStringExtra(EXTRA_IPV4)?.trim().orEmpty()
                val toml = intent?.getStringExtra(EXTRA_TOML)?.trim().orEmpty()
                val ePort = intent?.getIntExtra(EXTRA_ENGINE_PORT, 0) ?: 0
                val eTok = intent?.getStringExtra(EXTRA_ENGINE_TOKEN)?.trim().orEmpty()
                if (ePort > 0 && eTok.isNotEmpty()) {
                    enginePort = ePort
                    engineToken = eTok
                }
                if (ipv4.isEmpty() || toml.isEmpty()) {
                    lastError = "Missing Mesh IPv4 or runtime TOML"
                    Log.w(TAG, "Stopping: missing ipv4 or toml")
                    startForegroundSafe(buildNotification("Mesh VPN configuration missing"))
                    stopForeground(STOP_FOREGROUND_REMOVE)
                    stopSelf()
                    return START_NOT_STICKY
                }
                startForegroundSafe(buildNotification("Connecting ${ipv4.substringBefore('/')}…"))
                executor.execute {
                    startOrReloadMesh(instanceName, ipv4, toml)
                }
                return START_NOT_STICKY
            }
        }
    }

    private fun startOrReloadMesh(instanceName: String, ipv4: String, toml: String) {
        val hash = toml.hashCode()
        if (isRunning && vpnInterface != null && activeTomlHash == hash) {
            Log.i(TAG, "EasyTier Mesh VPN already active with identical config")
            return
        }
        try {
            pollFuture?.cancel(false)
            pollFuture = null
            runCatching { EasyTierJNI.stopAllInstances() }
            Thread.sleep(150L)

            if (EasyTierJNI.parseConfig(toml) != 0) {
                throw IllegalStateException(EasyTierJNI.getLastError() ?: "Invalid EasyTier TOML")
            }
            if (EasyTierJNI.runNetworkInstance(toml) != 0) {
                throw IllegalStateException(EasyTierJNI.getLastError() ?: "Failed to start EasyTier")
            }

            val newTun = establishSplitTunnel(ipv4)
            val fdRc = EasyTierJNI.setTunFd(instanceName, newTun.fd)
            if (fdRc != 0) {
                runCatching { newTun.close() }
                throw IllegalStateException(EasyTierJNI.getLastError() ?: "setTunFd failed ($fdRc)")
            }

            val prevTun = vpnInterface
            vpnInterface = newTun
            runCatching { prevTun?.close() }

            activeTomlHash = hash
            activeInstanceName = instanceName
            activeIpv4 = ipv4
            lastError = null
            peersCount = 0
            isRunning = true
            Log.i(TAG, "EasyTier Mesh VPN active: $ipv4 (instance=$instanceName)")
            updateNotification("Mesh Active · ${ipv4.substringBefore('/')}")
            pushMobileMeshStatusToEngine(true, JSONArray())
            startPeerPolling()
        } catch (t: Throwable) {
            Log.e(TAG, "EasyTier Mesh VPN startup failed", t)
            lastError = t.message ?: t.javaClass.simpleName
            stopMeshLocked()
            stopForeground(STOP_FOREGROUND_REMOVE)
            stopSelf()
        }
    }

    private fun startPeerPolling() {
        pollFuture?.cancel(false)
        pollFuture = pollScheduler.scheduleWithFixedDelay(
            { pollAndPushPeers() },
            900L,
            2000L,
            TimeUnit.MILLISECONDS,
        )
    }

    private fun pollAndPushPeers() {
        if (!isRunning) return
        try {
            val raw = runCatching { EasyTierJNI.collectNetworkInfos(16) }.getOrNull()
            if (raw.isNullOrBlank()) {
                pushMobileMeshStatusToEngine(true, JSONArray())
                return
            }
            val parsed = parseEasyTierPeers(raw, activeInstanceName, activeIpv4.substringBefore('/'))
            if (parsed != null) {
                val (etRunning, errMsg, peersArr) = parsed
                peersCount = peersArr.length()
                if (!etRunning && errMsg.isNotEmpty()) {
                    lastError = errMsg
                    Log.w(TAG, "EasyTier instance reported not running: $errMsg")
                }
                updateNotification("Mesh Active · ${activeIpv4.substringBefore('/')} · ${peersArr.length()} peers")
                pushMobileMeshStatusToEngine(isRunning && etRunning, peersArr)
            } else {
                pushMobileMeshStatusToEngine(true, JSONArray())
            }
        } catch (t: Throwable) {
            Log.w(TAG, "pollAndPushPeers error: ${t.message}")
        }
    }

    private fun parseEasyTierPeers(
        rawJson: String,
        instanceName: String,
        selfIp: String,
    ): Triple<Boolean, String, JSONArray>? {
        val root = runCatching { JSONObject(rawJson) }.getOrNull() ?: return null
        val mapObj = root.optJSONObject("map") ?: return null
        val info = mapObj.optJSONObject(instanceName)
            ?: mapObj.keys().asSequence().firstOrNull()?.let { mapObj.optJSONObject(it) }
            ?: return null

        val running = info.optBoolean("running", true)
        val errMsg = info.optString("error_msg", "").trim()

        // Index peers by peer_id -> best non-closed connection info
        val connByPeerId = HashMap<Long, JSONObject>()
        val peersArrRaw = info.optJSONArray("peers")
        if (peersArrRaw != null) {
            for (i in 0 until peersArrRaw.length()) {
                val pObj = peersArrRaw.optJSONObject(i) ?: continue
                val pid = pObj.optLong("peer_id", 0L)
                if (pid == 0L) continue
                val conns = pObj.optJSONArray("conns") ?: continue
                var chosen: JSONObject? = null
                for (j in 0 until conns.length()) {
                    val c = conns.optJSONObject(j) ?: continue
                    if (chosen == null || !c.optBoolean("is_closed", false)) {
                        chosen = c
                        if (!c.optBoolean("is_closed", false)) break
                    }
                }
                if (chosen != null) {
                    connByPeerId[pid] = chosen
                }
            }
        }

        val out = JSONArray()
        val seenIps = HashSet<String>()
        val routesArr = info.optJSONArray("routes")
        if (routesArr != null) {
            for (i in 0 until routesArr.length()) {
                val r = routesArr.optJSONObject(i) ?: continue
                val peerId = r.optLong("peer_id", 0L)
                val nextHopId = r.optLong("next_hop_peer_id", 0L)
                val cost = r.optLong("cost", 1L).coerceAtLeast(1L)
                val hostname = r.optString("hostname", "").trim()
                val ip = decodeIpv4Inet(r.optJSONObject("ipv4_addr"))
                if (ip.isEmpty() || ip == "0.0.0.0" || ip == selfIp) continue
                if (!seenIps.add(ip)) continue

                val conn = connByPeerId[peerId]
                val hopConn = if (nextHopId != 0L && nextHopId != peerId) connByPeerId[nextHopId] else null
                val direct = (nextHopId != 0L && nextHopId == peerId) || cost == 1L

                val stats = conn?.optJSONObject("stats")
                val latUs = stats?.optString("latency_us", "")?.toLongOrNull()
                    ?: stats?.optLong("latency_us", 0L)?.takeIf { it > 0L }
                val pathLatMs = r.optLong("path_latency", 0L)
                val latencyMs: Double? = when {
                    latUs != null && latUs > 0L -> latUs / 1000.0
                    pathLatMs > 0L -> pathLatMs.toDouble()
                    else -> null
                }

                val rawProto = conn?.optJSONObject("tunnel")?.optString("tunnel_type", "").orEmpty()
                    .substringBefore("://")
                    .ifBlank {
                        hopConn?.optJSONObject("tunnel")?.optString("tunnel_type", "").orEmpty()
                            .substringBefore("://")
                    }
                    .ifBlank { if (direct) "udp" else "relay" }

                val lossRate = (conn?.optDouble("loss_rate", Double.NaN)
                    ?.takeIf { !it.isNaN() }
                    ?: hopConn?.optDouble("loss_rate", Double.NaN)?.takeIf { !it.isNaN() })

                val item = JSONObject().apply {
                    put("ipv4", ip)
                    put("hostname", hostname.ifEmpty { "peer-$peerId" })
                    put("is_p2p", direct)
                    put("hop_count", cost.coerceAtMost(255L).toInt())
                    put("tunnel_proto", rawProto)
                    put("relay_via", "")
                    if (latencyMs != null) put("latency_ms", latencyMs) else put("latency_ms", JSONObject.NULL)
                    if (lossRate != null) put("loss_rate_pct", lossRate * 100.0) else put("loss_rate_pct", JSONObject.NULL)
                }
                out.put(item)
            }
        }
        return Triple(running, errMsg, out)
    }

    private fun decodeIpv4Inet(inetObj: JSONObject?): String {
        val addrObj = inetObj?.optJSONObject("address") ?: return ""
        val addr = addrObj.optLong("addr", 0L)
        if (addr == 0L) return ""
        return "${(addr shr 24) and 0xFF}.${(addr shr 16) and 0xFF}.${(addr shr 8) and 0xFF}.${addr and 0xFF}"
    }

    private fun pushMobileMeshStatusToEngine(running: Boolean, peers: JSONArray) {
        val port = enginePort
        val tok = engineToken
        if (port <= 0 || tok.isEmpty()) return
        runCatching {
            val conn = (URL("http://127.0.0.1:$port/api/mesh/mobile-status").openConnection() as HttpURLConnection).apply {
                requestMethod = "POST"
                connectTimeout = 1500
                readTimeout = 1500
                doOutput = true
                setRequestProperty("Content-Type", "application/json")
                setRequestProperty("X-NodeDeck-UI-Token", tok)
            }
            val payload = JSONObject().apply {
                put("running", running)
                put("peers", peers)
            }.toString()
            OutputStreamWriter(conn.outputStream, Charsets.UTF_8).use { it.write(payload) }
            val code = conn.responseCode
            conn.disconnect()
            if (code !in 200..299) {
                Log.w(TAG, "POST /api/mesh/mobile-status returned HTTP $code")
            }
        }.onFailure {
            Log.w(TAG, "pushMobileMeshStatusToEngine failed: ${it.message}")
        }
    }

    private fun establishSplitTunnel(cidr: String): ParcelFileDescriptor {
        val (ip, prefix) = splitCidr(cidr, 24)
        val subnet = computeNetworkAddress(ip, prefix)
        val builder = Builder()
            .setSession("NodeDeck Mesh")
            .setBlocking(false)
            .setMtu(DEFAULT_MTU)
            .addAddress(ip, prefix)
            .addRoute(subnet, prefix)

        runCatching { builder.addAddress("fd00::1", 128) }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            builder.setMetered(false)
        }
        return builder.establish()
            ?: throw IllegalStateException("Android VPN permission not granted")
    }

    private fun stopMeshLocked() {
        isRunning = false
        peersCount = 0
        activeTomlHash = 0
        activeIpv4 = ""
        pollFuture?.cancel(false)
        pollFuture = null
        runCatching { EasyTierJNI.stopAllInstances() }
        runCatching { vpnInterface?.close() }
        vpnInterface = null
        pushMobileMeshStatusToEngine(false, JSONArray())
    }

    override fun onRevoke() {
        Log.w(TAG, "onRevoke() called by Android OS (another VPN took over or user revoked VPN)")
        super.onRevoke()
        executor.execute {
            stopMeshLocked()
            stopForeground(STOP_FOREGROUND_REMOVE)
            stopSelf()
        }
    }

    override fun onDestroy() {
        Log.w(TAG, "onDestroy() called on NodeDeckMeshVpnService")
        isRunning = false
        peersCount = 0
        activeTomlHash = 0
        activeIpv4 = ""
        pollFuture?.cancel(false)
        pollFuture = null
        runCatching { EasyTierJNI.stopAllInstances() }
        runCatching { vpnInterface?.close() }
        vpnInterface = null
        // Offload loopback HTTP status push off the Android main thread (avoids NetworkOnMainThreadException).
        Thread({
            runCatching { pushMobileMeshStatusToEngine(false, JSONArray()) }
        }, "nd-vpn-destroy-notify").apply { isDaemon = true }.start()
        pollScheduler.shutdownNow()
        executor.shutdownNow()
        super.onDestroy()
    }

    private fun startForegroundSafe(notification: Notification) {
        ensureChannel()
        runCatching {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
                startForeground(
                    NOTIFICATION_ID,
                    notification,
                    ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE,
                )
            } else {
                startForeground(NOTIFICATION_ID, notification)
            }
        }.onFailure {
            Log.w(TAG, "startForeground(specialUse) fallback: ${it.message}")
            runCatching { startForeground(NOTIFICATION_ID, notification) }
        }
    }

    private fun updateNotification(text: String) {
        ensureChannel()
        runCatching {
            getSystemService(NotificationManager::class.java)?.notify(
                NOTIFICATION_ID,
                buildNotification(text),
            )
        }
    }

    private fun ensureChannel() {
        val nm = getSystemService(NotificationManager::class.java) ?: return
        nm.createNotificationChannel(
            NotificationChannel(CHANNEL_ID, "NodeDeck Mesh VPN", NotificationManager.IMPORTANCE_LOW),
        )
    }

    private fun buildNotification(text: String): Notification {
        val openPi = PendingIntent.getActivity(
            this,
            10,
            Intent(this, MainActivity::class.java),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        val stopPi = PendingIntent.getService(
            this,
            11,
            Intent(this, NodeDeckMeshVpnService::class.java).apply { action = ACTION_STOP },
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        return Notification.Builder(this, CHANNEL_ID)
            .setSmallIcon(android.R.drawable.stat_sys_upload_done)
            .setContentTitle("NodeDeck Mesh")
            .setContentText(text)
            .setOngoing(true)
            .setContentIntent(openPi)
            .addAction(
                Notification.Action.Builder(
                    null,
                    "Disconnect",
                    stopPi,
                ).build(),
            )
            .build()
    }

    private fun splitCidr(cidr: String, defaultPrefix: Int): Pair<String, Int> {
        val parts = cidr.trim().split("/")
        val ip = parts[0].trim()
        val prefix = parts.getOrNull(1)?.toIntOrNull()?.coerceIn(1, 32) ?: defaultPrefix
        return ip to prefix
    }

    private fun computeNetworkAddress(ip: String, prefix: Int): String {
        val octets = ip.split('.').mapNotNull { it.toIntOrNull()?.coerceIn(0, 255) }
        if (octets.size != 4) return ip
        val ipInt = (octets[0] shl 24) or (octets[1] shl 16) or (octets[2] shl 8) or octets[3]
        val mask = if (prefix <= 0) 0 else (-1 shl (32 - prefix))
        val net = ipInt and mask
        return "${(net ushr 24) and 0xFF}.${(net ushr 16) and 0xFF}.${(net ushr 8) and 0xFF}.${net and 0xFF}"
    }
}
