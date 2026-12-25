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
import java.util.concurrent.Executors

/**
 * Split-tunnel Android [VpnService] powered by embedded `libeasytier_android_jni.so`.
 *
 * Routes ONLY the private NodeDeck Mesh CIDR (e.g. `10.99.x.x/24`) through the TUN fd so
 * WAN / LAN / STUN traffic bypasses VPN with zero routing loop, while exposing EasyTier's
 * loopback RPC portal (`127.0.0.1:15888`) directly to embedded `nodedeck-engine`.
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

        @Volatile
        var isRunning: Boolean = false
            private set

        @Volatile
        var activeIpv4: String = ""
            private set

        @Volatile
        var lastError: String? = null
            private set
    }

    private val executor = Executors.newSingleThreadExecutor { r ->
        Thread(r, "nd-mesh-vpn").apply { isDaemon = true }
    }
    private var vpnInterface: ParcelFileDescriptor? = null

    @Volatile
    private var activeTomlHash: Int = 0

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        when (intent?.action) {
            ACTION_STOP -> {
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
                if (ipv4.isEmpty() || toml.isEmpty()) {
                    lastError = "Missing Mesh IPv4 or runtime TOML"
                    stopSelf()
                    return START_NOT_STICKY
                }
                startForegroundSafe(buildNotification("Connecting ${ipv4.substringBefore('/')}…"))
                executor.execute {
                    startOrReloadMesh(instanceName, ipv4, toml)
                }
                return START_STICKY
            }
        }
    }

    private fun startOrReloadMesh(instanceName: String, ipv4: String, toml: String) {
        val hash = toml.hashCode()
        if (isRunning && vpnInterface != null && activeTomlHash == hash) {
            return
        }
        try {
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
            activeIpv4 = ipv4
            lastError = null
            isRunning = true
            Log.i(TAG, "EasyTier Mesh VPN active: $ipv4 (instance=$instanceName)")
            updateNotification("Mesh Active · ${ipv4.substringBefore('/')}")
        } catch (t: Throwable) {
            Log.e(TAG, "EasyTier Mesh VPN startup failed", t)
            lastError = t.message ?: t.javaClass.simpleName
            stopMeshLocked()
            stopForeground(STOP_FOREGROUND_REMOVE)
            stopSelf()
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
        activeTomlHash = 0
        activeIpv4 = ""
        runCatching { EasyTierJNI.stopAllInstances() }
        runCatching { vpnInterface?.close() }
        vpnInterface = null
    }

    override fun onRevoke() {
        super.onRevoke()
        executor.execute {
            stopMeshLocked()
            stopForeground(STOP_FOREGROUND_REMOVE)
            stopSelf()
        }
    }

    override fun onDestroy() {
        stopMeshLocked()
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
