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
import java.security.MessageDigest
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

        fun deriveAuthToken(networkName: String, networkSecret: String): String =
            uniffi.nodedeck_ffi.ffiDerivePeerAuthToken(networkName, networkSecret)

        fun clipboardHash(text: String): String =
            uniffi.nodedeck_ffi.ffiClipboardContentHash(text)
    }

    private val json = Json { ignoreUnknownKeys = true }

    suspend fun ping(
        host: String,
        authToken: String,
        clientToken: String = "",
        timeoutMs: Int = 1100
    ): PeerPingInfo? =
        withContext(Dispatchers.IO) {
            if (host.isBlank() || authToken.isBlank()) return@withContext null
            runCatching {
                val conn = openConn("http://$host:$PORT/peer/v1/ping", "GET", authToken, timeoutMs, timeoutMs, clientToken)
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

    suspend fun getDisplayStatus(
        host: String,
        authToken: String,
        port: Int = PORT,
        timeoutMs: Int = 4000,
        clientToken: String = ""
    ): DisplayPrivacyStatus = withContext(Dispatchers.IO) {
        val conn = openConn("http://$host:$port/peer/v1/display/status", "GET", authToken, timeoutMs, timeoutMs, clientToken)
        try {
            val code = conn.responseCode
            val raw = readStreamText(if (code in 200..299) conn.inputStream else conn.errorStream)
            if (code !in 200..299) {
                throwHttpFailure("Peer display status query failed", code, raw)
            }
            parseDisplayPrivacyStatus(raw)
        } finally {
            conn.disconnect()
        }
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
