package com.nodedeck.android.core

import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.withContext
import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json
import org.json.JSONObject
import java.io.BufferedInputStream
import java.io.BufferedOutputStream
import java.io.ByteArrayOutputStream
import java.io.InputStream
import java.io.OutputStream
import java.net.HttpURLConnection
import java.net.URL
import java.net.URLEncoder
import java.util.concurrent.atomic.AtomicBoolean

enum class TransferConflictPolicy(val wireValue: String) {
    OVERWRITE("overwrite"),
    SKIP("skip"),
    RENAME("rename");

    fun next(): TransferConflictPolicy = when (this) {
        OVERWRITE -> RENAME
        RENAME -> SKIP
        SKIP -> OVERWRITE
    }
}

data class PeerPingInfo(
    val platform: String,
    val hostname: String,
    val home: String,
    val authRequired: Boolean = false,
    val authorized: Boolean = false
)

data class PeerAuthorizeResult(
    val ok: Boolean,
    val clientToken: String? = null,
    val sunshinePaired: Boolean = false,
    val code: String = "",
    val error: String = ""
)

data class PeerGpuMetrics(
    val index: Int = 0,
    val name: String = "",
    val utilPercent: Double? = null,
    val memUsedMb: Double? = null,
    val memTotalMb: Double? = null,
    val tempC: Double? = null,
    val powerW: Double? = null
)

data class PeerHostMetrics(
    val os: String = "",
    val osVersion: String = "",
    val hostname: String = "",
    val kernel: String = "",
    val arch: String = "",
    val cpuModel: String = "",
    val cpuCores: Int = 0,
    val cpuPercent: Double = 0.0,
    val memUsedMb: Double = 0.0,
    val memTotalMb: Double = 0.0,
    val diskUsedPct: Double = 0.0,
    val diskFreeGb: Double = 0.0,
    val diskTotalGb: Double = 0.0,
    val load1m: Double = 0.0,
    val load5m: Double = 0.0,
    val load15m: Double = 0.0,
    val uptime: String = "",
    val uptimeSeconds: Long = 0L,
    val gpus: List<PeerGpuMetrics> = emptyList()
) {
    fun toHostMetrics(fallbackHostname: String = "", fallbackHome: String = ""): HostMetrics {
        val memTotalBytes = (memTotalMb.coerceAtLeast(0.0) * 1024.0 * 1024.0).toLong()
        val memUsedBytes = (memUsedMb.coerceAtLeast(0.0) * 1024.0 * 1024.0).toLong().coerceIn(0L, memTotalBytes)
        val memAvailableBytes = (memTotalBytes - memUsedBytes).coerceAtLeast(0L)

        val diskTotalBytes = (diskTotalGb.coerceAtLeast(0.0) * 1024.0 * 1024.0 * 1024.0).toLong()
        val diskFreeBytes = (diskFreeGb.coerceAtLeast(0.0) * 1024.0 * 1024.0 * 1024.0).toLong().coerceIn(0L, diskTotalBytes)
        val diskUsedBytes = when {
            diskTotalBytes > 0L && diskFreeGb > 0.0 -> (diskTotalBytes - diskFreeBytes).coerceAtLeast(0L)
            diskTotalBytes > 0L && diskUsedPct > 0.0 -> (diskTotalBytes * (diskUsedPct.coerceIn(0.0, 100.0) / 100.0)).toLong()
            else -> 0L
        }
        val diskAvailBytes = if (diskTotalBytes > 0L) (diskTotalBytes - diskUsedBytes).coerceAtLeast(0L) else diskFreeBytes

        val displayOs = when {
            osVersion.isNotBlank() && os.isNotBlank() && !osVersion.contains(os, ignoreCase = true) ->
                "${os.replaceFirstChar { it.uppercase() }} $osVersion"
            osVersion.isNotBlank() -> osVersion
            os.isNotBlank() -> os.replaceFirstChar { it.uppercase() }
            else -> "Unknown"
        }

        val mappedGpus = gpus.map { g ->
            GPUInfo(
                name = g.name.ifBlank { "GPU ${g.index}" },
                utilization = g.utilPercent?.coerceIn(0.0, 100.0),
                memoryUsedMB = if ((g.memTotalMb ?: 0.0) > 0.0) g.memUsedMb?.coerceAtLeast(0.0) else null,
                memoryTotalMB = g.memTotalMb?.takeIf { it > 0.0 },
                temperatureC = g.tempC?.takeIf { it > 0.0 },
                powerW = g.powerW?.takeIf { it > 0.0 },
                isSleeping = false
            )
        }

        return HostMetrics(
            hostname = hostname.ifBlank { fallbackHostname },
            os = displayOs,
            kernel = kernel,
            arch = arch,
            user = "",
            homeDirectory = fallbackHome,
            candidateDirectories = emptyList(),
            cpuModel = cpuModel,
            cpuCores = cpuCores.coerceAtLeast(0),
            cpuUsage = cpuPercent.coerceIn(0.0, 100.0),
            load1 = load1m.coerceAtLeast(0.0),
            load5 = load5m.coerceAtLeast(0.0),
            load15 = load15m.coerceAtLeast(0.0),
            uptimeSeconds = uptimeSeconds.coerceAtLeast(0L),
            memTotalBytes = memTotalBytes,
            memAvailableBytes = memAvailableBytes,
            swapTotalBytes = 0L,
            swapFreeBytes = 0L,
            diskTotalBytes = diskTotalBytes,
            diskUsedBytes = diskUsedBytes,
            diskAvailableBytes = diskAvailBytes,
            gpus = mappedGpus,
            hasSlurm = false,
            slurmNodes = emptyList(),
            processes = emptyList(),
            scriptDurationMs = null,
            uptimeText = uptime.trim()
        )
    }
}

class HostAuthRequiredException(message: String = "需要输入此主机的访问密码后才能远程控制或访问文件") :
    IllegalStateException(message)

class PeerPermissionDeniedException(val code: String, message: String) :
    IllegalStateException(message)

data class PeerClipboardSnapshot(
    val changed: Boolean,
    val text: String?,
    val hash: String,
    val empty: Boolean
)

data class PeerTransferProgress(
    val transferredBytes: Long,
    val totalBytes: Long,
    val bytesPerSec: Double
) {
    val fraction: Float
        get() = if (totalBytes > 0L) (transferredBytes.toDouble() / totalBytes.toDouble()).toFloat().coerceIn(0f, 1f) else 0f
}

@Serializable
private data class PeerPingResp(
    val ok: Boolean = false,
    val platform: String = "",
    val hostname: String = "",
    val home: String = "",
    @SerialName("auth_required") val authRequired: Boolean = false,
    val authorized: Boolean = false
)

@Serializable
private data class PeerListEntryDto(
    val name: String = "",
    val path: String = "",
    @SerialName("is_dir") val isDir: Boolean = false,
    val size: Long = 0L,
    val modified: Long = 0L
)

@Serializable
private data class PeerListResp(
    val ok: Boolean = false,
    val cwd: String = "",
    val home: String = "",
    val entries: List<PeerListEntryDto> = emptyList(),
    val error: String = ""
)

@Serializable
private data class PeerUploadResp(
    val ok: Boolean = false,
    val path: String = "",
    val bytes: Long = 0L,
    val skipped: Boolean = false,
    val error: String = ""
)

@Serializable
private data class PeerSimpleResp(
    val ok: Boolean = false,
    val path: String = "",
    val error: String = ""
)

@Serializable
private data class PeerClipboardGetResp(
    val ok: Boolean = false,
    val changed: Boolean = false,
    val text: String? = null,
    val hash: String = "",
    val empty: Boolean = false,
    val error: String = ""
)

@Serializable
private data class PeerClipboardSetResp(
    val ok: Boolean = false,
    val hash: String = "",
    val error: String = ""
)

@Serializable
private data class PeerGpuMetricsDto(
    val index: Int = 0,
    val name: String = "",
    @SerialName("util_percent") val utilPercent: Double? = null,
    @SerialName("mem_used_mb") val memUsedMb: Double? = null,
    @SerialName("mem_total_mb") val memTotalMb: Double? = null,
    @SerialName("temp_c") val tempC: Double? = null,
    @SerialName("power_w") val powerW: Double? = null
)

@Serializable
private data class PeerHostMetricsResp(
    val ok: Boolean = false,
    val os: String = "",
    @SerialName("os_version") val osVersion: String = "",
    val hostname: String = "",
    val kernel: String = "",
    val arch: String = "",
    @SerialName("cpu_model") val cpuModel: String = "",
    @SerialName("cpu_cores") val cpuCores: Int = 0,
    @SerialName("cpu_percent") val cpuPercent: Double = 0.0,
    @SerialName("mem_used_mb") val memUsedMb: Double = 0.0,
    @SerialName("mem_total_mb") val memTotalMb: Double = 0.0,
    @SerialName("disk_used_pct") val diskUsedPct: Double = 0.0,
    @SerialName("disk_free_gb") val diskFreeGb: Double = 0.0,
    @SerialName("disk_total_gb") val diskTotalGb: Double = 0.0,
    @SerialName("load_1m") val load1m: Double = 0.0,
    @SerialName("load_5m") val load5m: Double = 0.0,
    @SerialName("load_15m") val load15m: Double = 0.0,
    val uptime: String = "",
    @SerialName("uptime_seconds") val uptimeSeconds: Long = 0L,
    val gpus: List<PeerGpuMetricsDto> = emptyList()
)

/**
 * Cross-platform Zero-SSH Peer File Transfer client (TCP 48025, `/peer/v1` endpoints).
 * Protocol-identical to macOS Swift (`PeerFileTransfer.swift`) and Windows/Linux Rust (`peer_fs.rs`).
 */
class PeerFileClient {
    companion object {
        const val PORT: Int = 48025
        const val MAX_CLIPBOARD_BYTES: Int = 256 * 1024
        private const val AUTH_HEADER = "X-NodeDeck-Mesh-Auth"
        private const val CLIENT_TOKEN_HEADER = "X-NodeDeck-Client-Token"
        private const val CHUNK_BYTES = 64 * 1024
        private val lenientJson = Json {
            ignoreUnknownKeys = true
            isLenient = true
            coerceInputValues = true
        }

        fun deriveAuthToken(networkName: String, networkSecret: String): String =
            uniffi.nodedeck_ffi.ffiDerivePeerAuthToken(networkName, networkSecret)

        fun clipboardHash(text: String): String =
            uniffi.nodedeck_ffi.ffiClipboardContentHash(text)

        fun parseUptimeStringToSeconds(raw: String): Long {
            val s = raw.trim()
            if (s.isEmpty()) return 0L
            s.toLongOrNull()?.let { return it.coerceAtLeast(0L) }
            var total = 0L
            var matched = false
            Regex("""(\d+)\s*d(?:ays?)?""", RegexOption.IGNORE_CASE).find(s)?.let {
                total += (it.groupValues[1].toLongOrNull() ?: 0L) * 86400L
                matched = true
            }
            Regex("""(\d+)\s*h(?:ours?|rs?)?""", RegexOption.IGNORE_CASE).find(s)?.let {
                total += (it.groupValues[1].toLongOrNull() ?: 0L) * 3600L
                matched = true
            }
            Regex("""(\d+)\s*m(?:ins?|inutes?)?(?!s)""", RegexOption.IGNORE_CASE).find(s)?.let {
                total += (it.groupValues[1].toLongOrNull() ?: 0L) * 60L
                matched = true
            }
            Regex("""(\d+)\s*s(?:ecs?|econds?)?""", RegexOption.IGNORE_CASE).find(s)?.let {
                total += (it.groupValues[1].toLongOrNull() ?: 0L)
                matched = true
            }
            if (matched) return total
            // HH:MM:SS or HH:MM format
            val parts = s.split(":").mapNotNull { it.trim().toLongOrNull() }
            return when (parts.size) {
                3 -> parts[0] * 3600L + parts[1] * 60L + parts[2]
                2 -> parts[0] * 3600L + parts[1] * 60L
                else -> 0L
            }
        }

        fun parseHostMetricsJson(raw: String): PeerHostMetrics? {
            if (raw.isBlank()) return null
            val resp = runCatching { lenientJson.decodeFromString<PeerHostMetricsResp>(raw) }.getOrNull()
                ?: return null
            if (!resp.ok) return null
            val parsedUptimeSec = if (resp.uptimeSeconds > 0L) {
                resp.uptimeSeconds
            } else {
                parseUptimeStringToSeconds(resp.uptime)
            }
            return PeerHostMetrics(
                os = resp.os,
                osVersion = resp.osVersion,
                hostname = resp.hostname,
                kernel = resp.kernel,
                arch = resp.arch,
                cpuModel = resp.cpuModel,
                cpuCores = resp.cpuCores,
                cpuPercent = resp.cpuPercent.takeIf { it.isFinite() } ?: 0.0,
                memUsedMb = resp.memUsedMb.takeIf { it.isFinite() } ?: 0.0,
                memTotalMb = resp.memTotalMb.takeIf { it.isFinite() } ?: 0.0,
                diskUsedPct = resp.diskUsedPct.takeIf { it.isFinite() } ?: 0.0,
                diskFreeGb = resp.diskFreeGb.takeIf { it.isFinite() } ?: 0.0,
                diskTotalGb = resp.diskTotalGb.takeIf { it.isFinite() } ?: 0.0,
                load1m = resp.load1m.takeIf { it.isFinite() } ?: 0.0,
                load5m = resp.load5m.takeIf { it.isFinite() } ?: 0.0,
                load15m = resp.load15m.takeIf { it.isFinite() } ?: 0.0,
                uptime = resp.uptime,
                uptimeSeconds = parsedUptimeSec,
                gpus = resp.gpus.mapIndexed { idx, g ->
                    PeerGpuMetrics(
                        index = if (g.index >= 0) g.index else idx,
                        name = g.name,
                        utilPercent = g.utilPercent?.takeIf { it.isFinite() && it >= 0.0 },
                        memUsedMb = g.memUsedMb?.takeIf { it.isFinite() && it >= 0.0 },
                        memTotalMb = g.memTotalMb?.takeIf { it.isFinite() && it > 0.0 },
                        tempC = g.tempC?.takeIf { it.isFinite() && it > 0.0 },
                        powerW = g.powerW?.takeIf { it.isFinite() && it > 0.0 }
                    )
                }
            )
        }
    }

    private val json = Json { ignoreUnknownKeys = true }

    suspend fun ping(
        host: String,
        authToken: String,
        clientToken: String = "",
        timeoutMs: Int = 1100,
        port: Int = PORT
    ): PeerPingInfo? =
        withContext(Dispatchers.IO) {
            if (host.isBlank() || authToken.isBlank()) return@withContext null
            runCatching {
                val conn = openConn("http://$host:$port/peer/v1/ping", "GET", authToken, timeoutMs, timeoutMs, clientToken)
                try {
                    if (conn.responseCode != 200) return@runCatching null
                    val body = conn.inputStream.bufferedReader(Charsets.UTF_8).use { it.readText() }
                    val resp = json.decodeFromString<PeerPingResp>(body)
                    if (!resp.ok) null else PeerPingInfo(
                        resp.platform,
                        resp.hostname,
                        resp.home,
                        resp.authRequired,
                        resp.authorized
                    )
                } finally {
                    conn.disconnect()
                }
            }.getOrNull()
        }

    /**
     * Live performance metrics (CPU / RAM / Disk / GPU / OS / Uptime) via PeerFS `GET /peer/v1/metrics`.
     * Works across Windows, macOS, and Linux hosts without requiring SSH.
     */
    suspend fun getHostMetrics(
        host: String,
        authToken: String,
        port: Int = PORT,
        clientToken: String = "",
        timeoutMs: Int = 3500
    ): PeerHostMetrics? = withContext(Dispatchers.IO) {
        if (host.isBlank() || authToken.isBlank()) return@withContext null
        runCatching {
            val conn = openConn("http://$host:$port/peer/v1/metrics", "GET", authToken, timeoutMs, timeoutMs, clientToken)
            try {
                if (conn.responseCode !in 200..299) return@runCatching null
                val body = conn.inputStream.bufferedReader(Charsets.UTF_8).use { it.readText() }
                parseHostMetricsJson(body)
            } finally {
                conn.disconnect()
            }
        }.getOrNull()
    }

    /**
     * Zero-password same-account auto-authorization:
     * When `/peer/v1/ping` reports `auth_required == false` (same-account auto-trust),
     * silently calls `/peer/v1/authorize` with empty password `""` + client cert + uniqueId +
     * `X-NodeDeck-Mesh-Auth` so mTLS pairing completes in 1 click without a password dialog.
     *
     * Returns:
     * - `PeerAuthorizeResult(ok = true, ...)` when silently authorized or already authorized
     * - `PeerAuthorizeResult(ok = false, code = "AUTH_REQUIRED", ...)` when host explicitly requires a password
     * - `null` when PeerFS is unreachable or `authToken` is blank
     */
    suspend fun trySilentSameAccountAuthorize(
        host: String,
        authToken: String,
        clientId: String,
        deviceName: String,
        uniqueId: String,
        certPem: String,
        existingClientToken: String = "",
        forceCertSync: Boolean = false,
        port: Int = PORT,
        timeoutMs: Int = 1500
    ): PeerAuthorizeResult? {
        if (host.isBlank() || authToken.isBlank()) return null
        val pingInfo = ping(host, authToken, clientToken = existingClientToken, timeoutMs = timeoutMs, port = port)
            ?: return null
        if (pingInfo.authRequired) {
            return if (pingInfo.authorized) {
                PeerAuthorizeResult(
                    ok = true,
                    clientToken = existingClientToken.ifBlank { null },
                    sunshinePaired = false,
                    code = "ALREADY_AUTHORIZED"
                )
            } else {
                PeerAuthorizeResult(
                    ok = false,
                    code = "AUTH_REQUIRED",
                    error = "需要输入此主机的访问密码"
                )
            }
        }
        if (!forceCertSync && pingInfo.authorized && existingClientToken.isNotBlank()) {
            return PeerAuthorizeResult(
                ok = true,
                clientToken = existingClientToken,
                sunshinePaired = false,
                code = "ALREADY_AUTHORIZED"
            )
        }
        return authorize(
            host = host,
            authToken = authToken,
            password = "",
            clientId = clientId,
            deviceName = deviceName,
            uniqueId = uniqueId,
            certPem = certPem,
            remember = true,
            port = port
        )
    }

    suspend fun authorize(
        host: String,
        authToken: String,
        password: String,
        clientId: String,
        deviceName: String,
        uniqueId: String,
        certPem: String,
        remember: Boolean = false,
        port: Int = PORT
    ): PeerAuthorizeResult = withContext(Dispatchers.IO) {
        if (host.isBlank() || authToken.isBlank()) {
            return@withContext PeerAuthorizeResult(ok = false, code = "INVALID_ARGS", error = "无效主机地址")
        }
        runCatching {
            val payload = JSONObject()
                .put("password", password)
                .put("client_id", clientId)
                .put("device_name", deviceName)
                .put("unique_id", uniqueId)
                .put("cert_pem", certPem)
                .put("remember", remember)
                .toString()
            val conn = openConn("http://$host:$port/peer/v1/authorize", "POST", authToken, 4000, 12000)
            try {
                conn.setRequestProperty("Content-Type", "application/json; charset=utf-8")
                conn.doOutput = true
                conn.outputStream.use { it.write(payload.toByteArray(Charsets.UTF_8)) }
                val code = conn.responseCode
                val raw = readStreamText(if (code in 200..299) conn.inputStream else conn.errorStream)
                val obj = runCatching { JSONObject(raw) }.getOrNull()
                val ok = code in 200..299 && (obj?.optBoolean("ok", false) == true)
                PeerAuthorizeResult(
                    ok = ok,
                    clientToken = obj?.optString("client_token")?.ifBlank { null },
                    sunshinePaired = obj?.optBoolean("sunshine_paired", false) ?: false,
                    code = obj?.optString("code")?.ifBlank { if (ok) "OK" else "HTTP_$code" } ?: "HTTP_$code",
                    error = obj?.optString("error")?.ifBlank { if (ok) "" else "访问密码错误" } ?: "访问密码错误"
                )
            } finally {
                conn.disconnect()
            }
        }.getOrElse { e ->
            PeerAuthorizeResult(ok = false, code = "NETWORK", error = e.message ?: "网络请求失败")
        }
    }

    suspend fun rememberSession(
        host: String,
        authToken: String,
        clientToken: String,
        port: Int = PORT
    ): Boolean = withContext(Dispatchers.IO) {
        if (host.isBlank() || authToken.isBlank() || clientToken.isBlank()) return@withContext false
        runCatching {
            val conn = openConn("http://$host:$port/peer/v1/remember", "POST", authToken, 3000, 4000, clientToken)
            try {
                conn.setRequestProperty("Content-Type", "application/json; charset=utf-8")
                conn.doOutput = true
                conn.outputStream.use { it.write("{}".toByteArray(Charsets.UTF_8)) }
                conn.responseCode in 200..299
            } finally {
                conn.disconnect()
            }
        }.getOrDefault(false)
    }

    suspend fun revokeSelf(
        host: String,
        authToken: String,
        clientToken: String,
        port: Int = PORT
    ): Boolean = withContext(Dispatchers.IO) {
        if (host.isBlank() || authToken.isBlank() || clientToken.isBlank()) return@withContext false
        runCatching {
            val conn = openConn("http://$host:$port/peer/v1/revoke_self", "POST", authToken, 3000, 4000, clientToken)
            try {
                conn.setRequestProperty("Content-Type", "application/json; charset=utf-8")
                conn.doOutput = true
                conn.outputStream.use { it.write("{}".toByteArray(Charsets.UTF_8)) }
                conn.responseCode in 200..299
            } finally {
                conn.disconnect()
            }
        }.getOrDefault(false)
    }

    suspend fun getClipboard(
        host: String,
        authToken: String,
        sinceHash: String? = null,
        port: Int = PORT,
        timeoutMs: Int = 1500,
        clientToken: String = ""
    ): PeerClipboardSnapshot = withContext(Dispatchers.IO) {
        val qs = if (!sinceHash.isNullOrBlank()) "?since=${URLEncoder.encode(sinceHash, "UTF-8")}" else ""
        val conn = openConn("http://$host:$port/peer/v1/clipboard$qs", "GET", authToken, timeoutMs, timeoutMs, clientToken)
        try {
            val code = conn.responseCode
            val raw = readStreamText(if (code in 200..299) conn.inputStream else conn.errorStream)
            if (code !in 200..299) {
                throwHttpFailure("Peer clipboard read failed", code, raw)
            }
            val resp = json.decodeFromString<PeerClipboardGetResp>(raw)
            if (!resp.ok) throw IllegalStateException(resp.error.ifBlank { "Peer clipboard read failed" })
            PeerClipboardSnapshot(
                changed = resp.changed,
                text = resp.text,
                hash = resp.hash,
                empty = resp.empty
            )
        } finally {
            conn.disconnect()
        }
    }

    suspend fun setClipboard(
        host: String,
        authToken: String,
        text: String,
        port: Int = PORT,
        timeoutMs: Int = 2000,
        clientToken: String = ""
    ): String = withContext(Dispatchers.IO) {
        val bytes = text.toByteArray(Charsets.UTF_8)
        if (bytes.size > MAX_CLIPBOARD_BYTES) {
            throw IllegalArgumentException("Clipboard text exceeds 256 KB limit")
        }
        val payload = JSONObject().put("text", text).toString()
        val conn = openConn("http://$host:$port/peer/v1/clipboard", "POST", authToken, timeoutMs, timeoutMs, clientToken)
        try {
            conn.setRequestProperty("Content-Type", "application/json; charset=utf-8")
            conn.doOutput = true
            conn.outputStream.use { it.write(payload.toByteArray(Charsets.UTF_8)) }
            val code = conn.responseCode
            val raw = readStreamText(if (code in 200..299) conn.inputStream else conn.errorStream)
            if (code !in 200..299) {
                throwHttpFailure("Peer clipboard write failed", code, raw)
            }
            val resp = json.decodeFromString<PeerClipboardSetResp>(raw)
            if (!resp.ok) throw IllegalStateException(resp.error.ifBlank { "Peer clipboard write failed" })
            resp.hash.ifBlank { clipboardHash(text) }
        } finally {
            conn.disconnect()
        }
    }

    data class DisplayPrivacyStatus(
        val ok: Boolean,
        val privacyActive: Boolean,
        val privacyMethod: String,
        val virtualDisplayActive: Boolean,
        val virtualDisplaySupported: Boolean,
        val message: String,
        val virtualDisplayMode: String = "none",
        val virtualDisplayPlacement: String = "right",
        val virtualDisplayWidth: Int = 0,
        val virtualDisplayHeight: Int = 0,
        val virtualDisplayFps: Int = 0,
        val virtualDisplayBackend: String = "none"
    )

    private fun parseDisplayPrivacyStatus(raw: String): DisplayPrivacyStatus {
        val obj = JSONObject(raw)
        return DisplayPrivacyStatus(
            ok = obj.optBoolean("ok", false),
            privacyActive = obj.optBoolean("privacy_active", false),
            privacyMethod = obj.optString("privacy_method", "none"),
            virtualDisplayActive = obj.optBoolean("virtual_display_active", false),
            virtualDisplaySupported = obj.optBoolean("virtual_display_supported", false),
            message = obj.optString("message", obj.optString("error", "")),
            virtualDisplayMode = obj.optString("virtual_display_mode", "none"),
            virtualDisplayPlacement = obj.optString("virtual_display_placement", "right"),
            virtualDisplayWidth = obj.optInt("virtual_display_width", 0),
            virtualDisplayHeight = obj.optInt("virtual_display_height", 0),
            virtualDisplayFps = obj.optInt("virtual_display_fps", 0),
            virtualDisplayBackend = obj.optString("virtual_display_backend", "none")
        )
    }

    suspend fun setPrivacyScreen(
        host: String,
        authToken: String,
        enabled: Boolean,
        port: Int = PORT,
        timeoutMs: Int = 4500,
        clientToken: String = ""
    ): DisplayPrivacyStatus = withContext(Dispatchers.IO) {
        val payload = JSONObject().put("enabled", enabled).toString()
        val conn = openConn("http://$host:$port/peer/v1/privacy", "POST", authToken, timeoutMs, timeoutMs, clientToken)
        try {
            conn.setRequestProperty("Content-Type", "application/json; charset=utf-8")
            conn.doOutput = true
            conn.outputStream.use { it.write(payload.toByteArray(Charsets.UTF_8)) }
            val code = conn.responseCode
            val raw = readStreamText(if (code in 200..299) conn.inputStream else conn.errorStream)
            if (code !in 200..299) {
                throwHttpFailure("Peer privacy control failed", code, raw)
            }
            parseDisplayPrivacyStatus(raw)
        } finally {
            conn.disconnect()
        }
    }

    suspend fun setVirtualDisplay(
        host: String,
        authToken: String,
        enabled: Boolean,
        width: Int = 1920,
        height: Int = 1200,
        fps: Int = 60,
        hiDPI: Boolean = true,
        mode: String = "extend",
        placement: String = "right",
        port: Int = PORT,
        timeoutMs: Int = 30_000,
        clientToken: String = ""
    ): DisplayPrivacyStatus = withContext(Dispatchers.IO) {
        val payload = JSONObject()
            .put("enabled", enabled)
            .put("mode", mode)
            .put("placement", placement)
            .put("width", width)
            .put("height", height)
            .put("fps", fps)
            .put("hidpi", hiDPI)
            .toString()
        val conn = openConn("http://$host:$port/peer/v1/virtual-display", "POST", authToken, timeoutMs, timeoutMs, clientToken)
        try {
            conn.setRequestProperty("Content-Type", "application/json; charset=utf-8")
            conn.doOutput = true
            conn.outputStream.use { it.write(payload.toByteArray(Charsets.UTF_8)) }
            val code = conn.responseCode
            val raw = readStreamText(if (code in 200..299) conn.inputStream else conn.errorStream)
            if (code !in 200..299) {
                throwHttpFailure("Peer virtual display control failed", code, raw)
            }
            parseDisplayPrivacyStatus(raw)
        } finally {
            conn.disconnect()
        }
    }

    suspend fun listDirectory(
        host: String,
        authToken: String,
        path: String,
        clientToken: String = ""
    ): Pair<String, List<RemoteFileEntry>> = withContext(Dispatchers.IO) {
        val payload = JSONObject().put("path", path.ifBlank { "~" }).toString()
        val conn = openConn("http://$host:$PORT/peer/v1/list", "POST", authToken, 3500, 10_000, clientToken)
        try {
            conn.setRequestProperty("Content-Type", "application/json; charset=utf-8")
            conn.doOutput = true
            conn.outputStream.use { it.write(payload.toByteArray(Charsets.UTF_8)) }
            val code = conn.responseCode
            val raw = readStreamText(if (code in 200..299) conn.inputStream else conn.errorStream)
            if (code !in 200..299) {
                throwHttpFailure("Peer list failed", code, raw)
            }
            val resp = json.decodeFromString<PeerListResp>(raw)
            if (!resp.ok) throw IllegalStateException(resp.error.ifBlank { "Peer list failed" })
            val items = resp.entries.map { dto ->
                RemoteFileEntry(
                    name = dto.name,
                    fullPath = dto.path,
                    isDirectory = dto.isDir,
                    sizeBytes = dto.size,
                    modifiedEpochSec = dto.modified,
                    permissions = if (dto.isDir) "dir" else "file"
                )
            }.sortedWith(compareByDescending<RemoteFileEntry> { it.isDirectory }.thenBy { it.name.lowercase() })
            Pair(resp.cwd.ifBlank { path }, items)
        } finally {
            conn.disconnect()
        }
    }

    suspend fun mkdir(host: String, authToken: String, path: String, clientToken: String = "") = withContext(Dispatchers.IO) {
        val payload = JSONObject().put("path", path).toString()
        val conn = openConn("http://$host:$PORT/peer/v1/mkdir", "POST", authToken, 3500, 10_000, clientToken)
        try {
            conn.setRequestProperty("Content-Type", "application/json; charset=utf-8")
            conn.doOutput = true
            conn.outputStream.use { it.write(payload.toByteArray(Charsets.UTF_8)) }
            val code = conn.responseCode
            val raw = readStreamText(if (code in 200..299) conn.inputStream else conn.errorStream)
            if (code !in 200..299) throwHttpFailure("Create folder failed", code, raw)
            val resp = json.decodeFromString<PeerSimpleResp>(raw)
            if (!resp.ok) throw IllegalStateException(resp.error.ifBlank { "Create folder failed" })
        } finally {
            conn.disconnect()
        }
    }

    suspend fun delete(host: String, authToken: String, path: String, clientToken: String = "") = withContext(Dispatchers.IO) {
        val payload = JSONObject().put("path", path).toString()
        val conn = openConn("http://$host:$PORT/peer/v1/delete", "POST", authToken, 3500, 10_000, clientToken)
        try {
            conn.setRequestProperty("Content-Type", "application/json; charset=utf-8")
            conn.doOutput = true
            conn.outputStream.use { it.write(payload.toByteArray(Charsets.UTF_8)) }
            val code = conn.responseCode
            val raw = readStreamText(if (code in 200..299) conn.inputStream else conn.errorStream)
            if (code !in 200..299) throwHttpFailure("Delete failed", code, raw)
            val resp = json.decodeFromString<PeerSimpleResp>(raw)
            if (!resp.ok) throw IllegalStateException(resp.error.ifBlank { "Delete failed" })
        } finally {
            conn.disconnect()
        }
    }

    suspend fun readPreviewBytes(
        host: String,
        authToken: String,
        remotePath: String,
        maxBytes: Int = 128 * 1024,
        clientToken: String = ""
    ): ByteArray = withContext(Dispatchers.IO) {
        val enc = URLEncoder.encode(remotePath, "UTF-8")
        val conn = openConn("http://$host:$PORT/peer/v1/download?path=$enc", "GET", authToken, 3500, 15_000, clientToken)
        try {
            val code = conn.responseCode
            if (code !in 200..299) {
                throw IllegalStateException("Preview failed (HTTP $code)")
            }
            val out = ByteArrayOutputStream()
            val buf = ByteArray(8192)
            conn.inputStream.use { inp ->
                var total = 0
                while (total < maxBytes) {
                    val n = inp.read(buf, 0, minOf(buf.size, maxBytes - total))
                    if (n <= 0) break
                    out.write(buf, 0, n)
                    total += n
                }
            }
            out.toByteArray()
        } finally {
            conn.disconnect()
        }
    }

    suspend fun uploadStream(
        host: String,
        authToken: String,
        remoteDir: String,
        fileName: String,
        totalBytes: Long,
        conflict: TransferConflictPolicy,
        inputStream: InputStream,
        cancelFlag: AtomicBoolean,
        clientToken: String = "",
        onProgress: (PeerTransferProgress) -> Unit
    ): Pair<String, Boolean> = withContext(Dispatchers.IO) {
        val encDir = URLEncoder.encode(remoteDir, "UTF-8")
        val encName = URLEncoder.encode(fileName, "UTF-8")
        val url = "http://$host:$PORT/peer/v1/upload?dir=$encDir&name=$encName&conflict=${conflict.wireValue}"
        val conn = openConn(url, "POST", authToken, 5000, 120_000, clientToken)
        try {
            conn.setRequestProperty("Content-Type", "application/octet-stream")
            conn.doOutput = true
            if (totalBytes >= 0L) {
                conn.setFixedLengthStreamingMode(totalBytes)
            } else {
                conn.setChunkedStreamingMode(CHUNK_BYTES)
            }

            val buf = ByteArray(CHUNK_BYTES)
            var sent = 0L
            val startedNs = System.nanoTime()
            var lastEmitNs = 0L
            BufferedOutputStream(conn.outputStream, CHUNK_BYTES).use { out ->
                BufferedInputStream(inputStream, CHUNK_BYTES).use { inp ->
                    while (true) {
                        currentCoroutineContext().ensureActive()
                        if (cancelFlag.get()) {
                            conn.disconnect()
                            throw kotlinx.coroutines.CancellationException("Transfer cancelled")
                        }
                        val n = inp.read(buf)
                        if (n <= 0) break
                        out.write(buf, 0, n)
                        sent += n
                        val now = System.nanoTime()
                        if (now - lastEmitNs >= 80_000_000L || (totalBytes > 0 && sent >= totalBytes)) {
                            lastEmitNs = now
                            val elapsedSec = ((now - startedNs) / 1_000_000_000.0).coerceAtLeast(0.05)
                            onProgress(PeerTransferProgress(sent, totalBytes.coerceAtLeast(sent), sent / elapsedSec))
                        }
                    }
                }
                out.flush()
            }

            val code = conn.responseCode
            val raw = readStreamText(if (code in 200..299) conn.inputStream else conn.errorStream)
            if (code !in 200..299) {
                throwHttpFailure("Upload failed", code, raw)
            }
            val resp = json.decodeFromString<PeerUploadResp>(raw)
            if (!resp.ok) throw IllegalStateException(resp.error.ifBlank { "Upload failed" })
            Pair(resp.path.ifBlank { fileName }, resp.skipped)
        } finally {
            conn.disconnect()
        }
    }

    suspend fun downloadStream(
        host: String,
        authToken: String,
        remotePath: String,
        expectedBytes: Long,
        outputStream: OutputStream,
        cancelFlag: AtomicBoolean,
        clientToken: String = "",
        onProgress: (PeerTransferProgress) -> Unit
    ): Long = withContext(Dispatchers.IO) {
        val encPath = URLEncoder.encode(remotePath, "UTF-8")
        val conn = openConn("http://$host:$PORT/peer/v1/download?path=$encPath", "GET", authToken, 5000, 120_000, clientToken)
        try {
            val code = conn.responseCode
            if (code !in 200..299) {
                val err = readStreamText(conn.errorStream)
                throwHttpFailure("Download failed", code, err)
            }
            val total = conn.contentLengthLong.takeIf { it > 0L } ?: expectedBytes.coerceAtLeast(0L)
            val buf = ByteArray(CHUNK_BYTES)
            var received = 0L
            val startedNs = System.nanoTime()
            var lastEmitNs = 0L
            BufferedInputStream(conn.inputStream, CHUNK_BYTES).use { inp ->
                BufferedOutputStream(outputStream, CHUNK_BYTES).use { out ->
                    while (true) {
                        currentCoroutineContext().ensureActive()
                        if (cancelFlag.get()) {
                            conn.disconnect()
                            throw kotlinx.coroutines.CancellationException("Transfer cancelled")
                        }
                        val n = inp.read(buf)
                        if (n <= 0) break
                        out.write(buf, 0, n)
                        received += n
                        val now = System.nanoTime()
                        if (now - lastEmitNs >= 80_000_000L || (total > 0 && received >= total)) {
                            lastEmitNs = now
                            val elapsedSec = ((now - startedNs) / 1_000_000_000.0).coerceAtLeast(0.05)
                            onProgress(PeerTransferProgress(received, total.coerceAtLeast(received), received / elapsedSec))
                        }
                    }
                    out.flush()
                }
            }
            received
        } finally {
            conn.disconnect()
        }
    }

    private fun openConn(
        urlStr: String,
        method: String,
        authToken: String,
        connectMs: Int,
        readMs: Int,
        clientToken: String = ""
    ): HttpURLConnection {
        val conn = URL(urlStr).openConnection() as HttpURLConnection
        conn.requestMethod = method
        conn.connectTimeout = connectMs
        conn.readTimeout = readMs
        conn.useCaches = false
        conn.setRequestProperty(AUTH_HEADER, authToken)
        if (clientToken.isNotBlank()) {
            conn.setRequestProperty(CLIENT_TOKEN_HEADER, clientToken)
        }
        conn.setRequestProperty("Connection", "close")
        return conn
    }

    private fun throwHttpFailure(prefix: String, code: Int, raw: String): Nothing {
        val errCode = runCatching { JSONObject(raw).optString("code") }.getOrDefault("")
        if (code == 403 && errCode == "HOST_AUTH_REQUIRED") {
            throw HostAuthRequiredException(extractError(raw).ifBlank { "需要输入此主机的访问密码" })
        }
        if (code == 403 && (errCode == "MACOS_PERMISSION_DENIED" || errCode == "PROTECTED_PATH")) {
            throw PeerPermissionDeniedException(errCode, extractError(raw).ifBlank { "受保护文件夹无权限访问" })
        }
        throw IllegalStateException("$prefix (HTTP $code): ${extractError(raw)}")
    }

    private fun readStreamText(stream: InputStream?): String {
        if (stream == null) return ""
        return runCatching { stream.bufferedReader(Charsets.UTF_8).use { it.readText() } }.getOrDefault("")
    }

    private fun extractError(raw: String): String {
        return runCatching { JSONObject(raw).optString("error").ifBlank { raw } }.getOrDefault(raw).take(320)
    }
}
