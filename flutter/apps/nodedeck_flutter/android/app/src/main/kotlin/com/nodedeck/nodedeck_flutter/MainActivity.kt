package com.nodedeck.nodedeck_flutter

import android.app.Activity
import android.content.Context
import android.content.Intent
import android.media.MediaCodecList
import android.net.Uri
import android.net.VpnService
import android.net.wifi.WifiManager
import android.os.Build
import android.os.Bundle
import android.os.Environment
import android.os.Handler
import android.os.Looper
import android.provider.OpenableColumns
import android.provider.Settings
import android.system.Os
import android.webkit.MimeTypeMap
import androidx.core.content.FileProvider
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import org.json.JSONObject
import java.io.File
import java.net.Inet4Address
import java.net.NetworkInterface
import java.util.concurrent.Executors

class MainActivity : FlutterActivity() {
    companion object {
        private const val ENGINE_CHANNEL = "com.nodedeck.app/engine"
        private const val DEEPLINK_CHANNEL = "com.nodedeck.app/deeplink"
        private const val MOBILE_MESH_CHANNEL = "com.nodedeck.app/mobile_mesh"
        private const val PLATFORM_CHANNEL = "com.nodedeck.app/platform"
        private const val REQ_VPN_CONSENT = 48091
        private const val REQ_PICK_FILES = 48092
    }

    private val engineExecutor = Executors.newSingleThreadExecutor()
    private val mainHandler = Handler(Looper.getMainLooper())
    private var deepLinkChannel: MethodChannel? = null
    private var streamTexturePlugin: StreamTexturePlugin? = null
    private var pendingDeepLink: String? = null
    private var multicastLock: WifiManager.MulticastLock? = null
    private var pendingMeshStartArgs: Map<String, String>? = null
    private var pendingMeshResult: MethodChannel.Result? = null
    private var pendingPickFilesDestDir: File? = null
    private var pendingPickFilesResult: MethodChannel.Result? = null
    @Volatile
    private var activeEnginePort: Int = 0
    @Volatile
    private var activeEngineToken: String = ""

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        captureDeepLinkFromIntent(intent)
    }

    override fun onResume() {
        super.onResume()
        acquireMulticastLock()
    }

    override fun onPause() {
        releaseMulticastLock()
        super.onPause()
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        captureDeepLinkFromIntent(intent)
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        val messenger = flutterEngine.dartExecutor.binaryMessenger

        // Native SurfaceTexture loopback video bridge (com.nodedeck.app/stream_texture)
        streamTexturePlugin?.dispose()
        streamTexturePlugin = StreamTexturePlugin(
            textureRegistry = flutterEngine.renderer,
            messenger = messenger,
        )

        // Deep-link MethodChannel (com.nodedeck.app/deeplink)
        val dlChannel = MethodChannel(messenger, DEEPLINK_CHANNEL)
        dlChannel.setMethodCallHandler { call, result ->
            when (call.method) {
                "getInitialDeepLink" -> {
                    val initial = pendingDeepLink
                    pendingDeepLink = null
                    result.success(initial)
                }
                else -> result.notImplemented()
            }
        }
        deepLinkChannel = dlChannel
        pendingDeepLink?.let { deliverDeepLink(it) }

        // Native Android platform utilities: APK installer (FileProvider) & URL launcher
        MethodChannel(messenger, PLATFORM_CHANNEL).setMethodCallHandler { call, result ->
            when (call.method) {
                "installApk" -> {
                    val path = call.argument<String>("path")?.trim().orEmpty()
                    if (path.isEmpty()) {
                        result.error("INVALID_PATH", "APK path is empty", null)
                        return@setMethodCallHandler
                    }
                    try {
                        val status = launchApkInstaller(File(path))
                        result.success(status)
                    } catch (t: Throwable) {
                        result.error("INSTALL_APK_FAILED", t.message ?: t.javaClass.simpleName, null)
                    }
                }
                "shareFile" -> {
                    val path = call.argument<String>("path")?.trim().orEmpty()
                    if (path.isEmpty()) {
                        result.error("INVALID_PATH", "File path is empty", null)
                        return@setMethodCallHandler
                    }
                    try {
                        val status = launchShareSheet(File(path))
                        result.success(status)
                    } catch (t: Throwable) {
                        result.error("SHARE_FILE_FAILED", t.message ?: t.javaClass.simpleName, null)
                    }
                }
                "pickFilesToDir" -> {
                    val destRaw = call.argument<String>("destDir")?.trim().orEmpty()
                    if (destRaw.isEmpty()) {
                        result.error("INVALID_ARGS", "Missing destDir", null)
                        return@setMethodCallHandler
                    }
                    val destDir = File(destRaw).apply { mkdirs() }
                    pendingPickFilesResult?.success(emptyList<String>())
                    pendingPickFilesDestDir = destDir
                    pendingPickFilesResult = result
                    try {
                        val pickIntent = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
                            addCategory(Intent.CATEGORY_OPENABLE)
                            type = "*/*"
                            putExtra(Intent.EXTRA_ALLOW_MULTIPLE, true)
                        }
                        @Suppress("DEPRECATION")
                        startActivityForResult(pickIntent, REQ_PICK_FILES)
                    } catch (t: Throwable) {
                        pendingPickFilesDestDir = null
                        pendingPickFilesResult = null
                        result.error("PICK_FILES_FAILED", t.message ?: t.javaClass.simpleName, null)
                    }
                }
                "openUrl" -> {
                    val url = call.argument<String>("url")?.trim().orEmpty()
                    if (url.isEmpty()) {
                        result.error("INVALID_URL", "URL is empty", null)
                        return@setMethodCallHandler
                    }
                    try {
                        val viewIntent = Intent(Intent.ACTION_VIEW, Uri.parse(url)).apply {
                            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                        }
                        startActivity(viewIntent)
                        result.success(true)
                    } catch (t: Throwable) {
                        result.error("OPEN_URL_FAILED", t.message ?: t.javaClass.simpleName, null)
                    }
                }
                else -> result.notImplemented()
            }
        }

        // Mobile Mesh & Hardware Decode capability probe (com.nodedeck.app/mobile_mesh)
        MethodChannel(messenger, MOBILE_MESH_CHANNEL).setMethodCallHandler { call, result ->
            when (call.method) {
                "getCapabilities" -> result.success(buildMobileCapabilities())
                "getStatus" -> result.success(
                    mapOf(
                        "platform" to "android",
                        "vpnServiceConfigured" to true,
                        "tunnelActive" to NodeDeckMeshVpnService.isRunning,
                        "easytierEmbedded" to true,
                        "activeIpv4" to NodeDeckMeshVpnService.activeIpv4,
                        "peersCount" to NodeDeckMeshVpnService.peersCount,
                        "lastError" to (NodeDeckMeshVpnService.lastError ?: ""),
                    ),
                )
                "startMesh" -> {
                    val instanceName = call.argument<String>("instanceName")?.trim().orEmpty().ifEmpty { "nodedeck-mesh" }
                    val ipv4 = call.argument<String>("ipv4")?.trim().orEmpty()
                    val hostname = call.argument<String>("hostname")?.trim().orEmpty()
                    val toml = call.argument<String>("toml")?.trim().orEmpty()
                    if (ipv4.isEmpty() || toml.isEmpty()) {
                        result.error("INVALID_MESH_CONFIG", "Missing ipv4 or EasyTier TOML", null)
                        return@setMethodCallHandler
                    }
                    val meshArgs = mapOf(
                        "instanceName" to instanceName,
                        "ipv4" to ipv4,
                        "hostname" to hostname,
                        "toml" to toml,
                    )
                    val consentIntent = VpnService.prepare(this)
                    if (consentIntent == null) {
                        startMeshVpnService(meshArgs)
                        result.success(mapOf("ok" to true, "status" to "started"))
                    } else {
                        pendingMeshResult?.success(mapOf("ok" to false, "status" to "superseded"))
                        pendingMeshStartArgs = meshArgs
                        pendingMeshResult = result
                        @Suppress("DEPRECATION")
                        startActivityForResult(consentIntent, REQ_VPN_CONSENT)
                    }
                }
                "stopMesh" -> {
                    val stopIntent = Intent(this, NodeDeckMeshVpnService::class.java).apply {
                        action = NodeDeckMeshVpnService.ACTION_STOP
                    }
                    runCatching { startService(stopIntent) }
                    result.success(true)
                }
                else -> result.notImplemented()
            }
        }

        // Embedded Rust nodedeck-engine bridge (com.nodedeck.app/engine)
        MethodChannel(messenger, ENGINE_CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "startEngine" -> {
                        val stateDir = File(filesDir, "nodedeck")
                        val modelName = buildFriendlyDeviceName()
                        engineExecutor.execute {
                            try {
                                if (!stateDir.exists()) {
                                    stateDir.mkdirs()
                                }
                                runCatching {
                                    if (modelName.isNotEmpty()) {
                                        Os.setenv("NODEDECK_DEVICE_NAME", modelName, true)
                                    }
                                    val wifiLanIps = discoverWifiLanIps()
                                    if (wifiLanIps.isNotEmpty()) {
                                        Os.setenv("NODEDECK_LAN_IP", wifiLanIps.joinToString(","), true)
                                    }
                                    Os.setenv("NODEDECK_UPDATE_DIR", File(stateDir, "updates").absolutePath, true)
                                    val localFilesDir = (getExternalFilesDir(Environment.DIRECTORY_DOWNLOADS)
                                        ?: File(stateDir, "files")).apply { mkdirs() }
                                    Os.setenv("NODEDECK_LOCAL_FILES_DIR", localFilesDir.absolutePath, true)
                                }
                                val raw = EmbeddedEngineBridge.nativeStartEngine(stateDir.absolutePath)
                                val json = JSONObject(raw)
                                val ok = json.optBoolean("ok", false)
                                if (ok) {
                                    val port = json.optInt("port", 0)
                                    val token = json.optString("token", "")
                                    if (port > 0 && token.isNotEmpty()) {
                                        activeEnginePort = port
                                        activeEngineToken = token
                                        val payload = mapOf(
                                            "baseUrl" to "http://127.0.0.1:$port",
                                            "port" to port,
                                            "token" to token,
                                        )
                                        mainHandler.post { result.success(payload) }
                                    } else {
                                        mainHandler.post {
                                            result.error(
                                                "ENGINE_START_FAILED",
                                                "Invalid port/token returned by embedded engine",
                                                raw,
                                            )
                                        }
                                    }
                                } else {
                                    val errMsg = json.optString("error", "Unknown embedded engine error")
                                    mainHandler.post {
                                        result.error("ENGINE_START_FAILED", errMsg, raw)
                                    }
                                }
                            } catch (t: Throwable) {
                                mainHandler.post {
                                    result.error(
                                        "ENGINE_START_EXCEPTION",
                                        t.message ?: t.javaClass.simpleName,
                                        null,
                                    )
                                }
                            }
                        }
                    }

                    "stopEngine" -> {
                        engineExecutor.execute {
                            try {
                                EmbeddedEngineBridge.nativeStopEngine()
                                mainHandler.post { result.success(true) }
                            } catch (t: Throwable) {
                                mainHandler.post {
                                    result.error(
                                        "ENGINE_STOP_EXCEPTION",
                                        t.message ?: t.javaClass.simpleName,
                                        null,
                                    )
                                }
                            }
                        }
                    }

                    else -> result.notImplemented()
                }
            }
    }

    private fun launchApkInstaller(apkFile: File): String {
        if (!apkFile.isFile || apkFile.length() <= 0L) {
            throw IllegalStateException("APK file not found: ${apkFile.absolutePath}")
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O &&
            !packageManager.canRequestPackageInstalls()
        ) {
            val permIntent = Intent(
                Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
                Uri.parse("package:$packageName"),
            ).apply {
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            }
            startActivity(permIntent)
            return "needs_permission"
        }
        val contentUri = FileProvider.getUriForFile(
            this,
            "$packageName.fileprovider",
            apkFile,
        )
        val installIntent = Intent(Intent.ACTION_VIEW).apply {
            setDataAndType(contentUri, "application/vnd.android.package-archive")
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        }
        startActivity(installIntent)
        return "launched"
    }

    private fun launchShareSheet(file: File): String {
        if (!file.isFile || !file.exists()) {
            throw IllegalStateException("File not found: ${file.absolutePath}")
        }
        val contentUri = FileProvider.getUriForFile(
            this,
            "$packageName.fileprovider",
            file,
        )
        val ext = file.extension.lowercase()
        val mime = if (ext.isNotEmpty()) {
            MimeTypeMap.getSingleton().getMimeTypeFromExtension(ext) ?: "*/*"
        } else {
            "*/*"
        }
        val sendIntent = Intent(Intent.ACTION_SEND).apply {
            type = mime
            putExtra(Intent.EXTRA_STREAM, contentUri)
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        }
        val chooser = Intent.createChooser(sendIntent, file.name).apply {
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        }
        startActivity(chooser)
        return "shared"
    }

    private fun queryDisplayName(uri: Uri): String {
        runCatching {
            contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use { cursor ->
                if (cursor.moveToFirst()) {
                    val idx = cursor.getColumnIndex(OpenableColumns.DISPLAY_NAME)
                    if (idx >= 0) {
                        val name = cursor.getString(idx)?.trim().orEmpty()
                        if (name.isNotEmpty()) return name
                    }
                }
            }
        }
        return uri.lastPathSegment?.substringAfterLast('/')?.takeIf { it.isNotBlank() } ?: "imported_file"
    }

    private fun uniqueDestinationFile(dir: File, preferredName: String): File {
        val safeName = preferredName.replace('/', '_').replace('\\', '_').ifBlank { "imported_file" }
        var candidate = File(dir, safeName)
        if (!candidate.exists()) return candidate
        val dot = safeName.lastIndexOf('.')
        val stem = if (dot > 0) safeName.substring(0, dot) else safeName
        val ext = if (dot > 0) safeName.substring(dot) else ""
        for (i in 1..999) {
            candidate = File(dir, "$stem ($i)$ext")
            if (!candidate.exists()) return candidate
        }
        return File(dir, "${stem}-${System.currentTimeMillis()}$ext")
    }

    private fun acquireMulticastLock() {
        runCatching {
            if (multicastLock == null) {
                val wifi = applicationContext.getSystemService(Context.WIFI_SERVICE) as? WifiManager
                multicastLock = wifi?.createMulticastLock("NodeDeckLanDiscovery")?.apply {
                    setReferenceCounted(false)
                }
            }
            if (multicastLock?.isHeld == false) {
                multicastLock?.acquire()
            }
        }
    }

    private fun releaseMulticastLock() {
        runCatching {
            if (multicastLock?.isHeld == true) {
                multicastLock?.release()
            }
        }
    }

    private fun discoverWifiLanIps(): List<String> {
        val skipPrefixes = listOf("lo", "tun", "utun", "wg", "et", "dummy", "p2p", "rmnet", "ccmni", "v4-", "clat")
        val preferred = mutableListOf<String>()
        val fallback = mutableListOf<String>()
        runCatching {
            val ifaces = NetworkInterface.getNetworkInterfaces() ?: return emptyList()
            while (ifaces.hasMoreElements()) {
                val nif = ifaces.nextElement()
                if (!nif.isUp || nif.isLoopback) continue
                val name = nif.name.orEmpty().lowercase()
                if (skipPrefixes.any { name.startsWith(it) }) continue
                val addrs = nif.inetAddresses
                while (addrs.hasMoreElements()) {
                    val addr = addrs.nextElement()
                    if (addr is Inet4Address && !addr.isLoopbackAddress) {
                        val ip = addr.hostAddress.orEmpty()
                        if (ip.isEmpty() || ip.startsWith("127.") || ip.startsWith("169.254.") ||
                            ip.startsWith("198.18.") || ip.startsWith("198.19.") ||
                            ip.startsWith("10.99.") || ip.startsWith("10.100.")
                        ) {
                            continue
                        }
                        if (name.startsWith("wlan") || name.startsWith("eth") || name.startsWith("en")) {
                            if (!preferred.contains(ip)) preferred.add(ip)
                        } else {
                            if (!fallback.contains(ip)) fallback.add(ip)
                        }
                    }
                }
            }
        }
        return if (preferred.isNotEmpty()) preferred else fallback
    }

    private fun buildFriendlyDeviceName(): String {
        val mfr = Build.MANUFACTURER?.trim().orEmpty()
        val model = Build.MODEL?.trim().orEmpty()
        return when {
            model.isEmpty() -> mfr
            mfr.isEmpty() || model.startsWith(mfr, ignoreCase = true) -> model
            else -> "$mfr $model"
        }
    }

    private fun captureDeepLinkFromIntent(intent: Intent?) {
        val raw = intent?.dataString?.trim() ?: return
        if (raw.lowercase().startsWith("nodedeck://")) {
            deliverDeepLink(raw)
        }
    }

    private fun deliverDeepLink(rawUrl: String) {
        pendingDeepLink = rawUrl
        val channel = deepLinkChannel ?: return
        mainHandler.post {
            channel.invokeMethod(
                "onDeepLink",
                rawUrl,
                object : MethodChannel.Result {
                    override fun success(result: Any?) {
                        if (result == true && pendingDeepLink == rawUrl) {
                            pendingDeepLink = null
                        }
                    }

                    override fun error(errorCode: String, errorMessage: String?, errorDetails: Any?) {
                        // Keep pendingDeepLink so getInitialDeepLink can still consume it.
                    }

                    override fun notImplemented() {
                        // Keep pendingDeepLink until DesktopShell registers its handler.
                    }
                },
            )
        }
    }

    @Suppress("DEPRECATION")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        if (requestCode == REQ_VPN_CONSENT) {
            val args = pendingMeshStartArgs
            val cb = pendingMeshResult
            pendingMeshStartArgs = null
            pendingMeshResult = null
            if (resultCode == Activity.RESULT_OK && args != null) {
                startMeshVpnService(args)
                cb?.success(mapOf("ok" to true, "status" to "started"))
            } else {
                cb?.success(mapOf("ok" to false, "status" to "denied"))
            }
            return
        }
        if (requestCode == REQ_PICK_FILES) {
            val destDir = pendingPickFilesDestDir
            val cb = pendingPickFilesResult
            pendingPickFilesDestDir = null
            pendingPickFilesResult = null
            if (resultCode != Activity.RESULT_OK || destDir == null || data == null) {
                cb?.success(emptyList<String>())
                return
            }
            val uris = mutableListOf<Uri>()
            val clip = data.clipData
            if (clip != null && clip.itemCount > 0) {
                for (i in 0 until clip.itemCount) {
                    clip.getItemAt(i)?.uri?.let { uris.add(it) }
                }
            } else {
                data.data?.let { uris.add(it) }
            }
            val copied = mutableListOf<String>()
            for (uri in uris) {
                runCatching {
                    val dst = uniqueDestinationFile(destDir, queryDisplayName(uri))
                    contentResolver.openInputStream(uri)?.use { input ->
                        dst.outputStream().use { output ->
                            input.copyTo(output)
                        }
                    }
                    if (dst.exists()) {
                        copied.add(dst.absolutePath)
                    }
                }
            }
            cb?.success(copied)
            return
        }
        super.onActivityResult(requestCode, resultCode, data)
    }

    private fun startMeshVpnService(args: Map<String, String>) {
        val intent = Intent(this, NodeDeckMeshVpnService::class.java).apply {
            action = NodeDeckMeshVpnService.ACTION_START
            putExtra(NodeDeckMeshVpnService.EXTRA_INSTANCE_NAME, args["instanceName"])
            putExtra(NodeDeckMeshVpnService.EXTRA_IPV4, args["ipv4"])
            putExtra(NodeDeckMeshVpnService.EXTRA_HOSTNAME, args["hostname"])
            putExtra(NodeDeckMeshVpnService.EXTRA_TOML, args["toml"])
            if (activeEnginePort > 0 && activeEngineToken.isNotEmpty()) {
                putExtra(NodeDeckMeshVpnService.EXTRA_ENGINE_PORT, activeEnginePort)
                putExtra(NodeDeckMeshVpnService.EXTRA_ENGINE_TOKEN, activeEngineToken)
            }
        }
        startForegroundService(intent)
    }

    private fun buildMobileCapabilities(): Map<String, Any> {
        val hwCodecs = detectHardwareDecodeCodecs()
        return mapOf(
            "platform" to "android",
            "vpnServiceSupported" to true,
            "easytierEmbedded" to true,
            "mediaCodecAvailable" to hwCodecs.isNotEmpty(),
            "hardwareDecodeCodecs" to hwCodecs,
            "nativeTextureSupported" to true,
            "deepLinkSupported" to true,
            "sdkInt" to Build.VERSION.SDK_INT,
            "deviceModel" to buildFriendlyDeviceName(),
        )
    }

    private fun detectHardwareDecodeCodecs(): List<String> {
        val detected = LinkedHashSet<String>()
        runCatching {
            val codecList = MediaCodecList(MediaCodecList.REGULAR_CODECS)
            for (info in codecList.codecInfos) {
                if (info.isEncoder) continue
                val isHw = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                    info.isHardwareAccelerated
                } else {
                    !info.name.lowercase().startsWith("omx.google.") &&
                        !info.name.lowercase().startsWith("c2.android.")
                }
                if (!isHw) continue
                for (mime in info.supportedTypes) {
                    when (mime.lowercase()) {
                        "video/avc" -> detected.add("h264")
                        "video/hevc" -> detected.add("hevc")
                        "video/av01" -> detected.add("av1")
                    }
                }
            }
        }
        return detected.toList()
    }

    override fun onDestroy() {
        pendingMeshResult = null
        pendingMeshStartArgs = null
        pendingPickFilesResult = null
        pendingPickFilesDestDir = null
        releaseMulticastLock()
        deepLinkChannel?.setMethodCallHandler(null)
        deepLinkChannel = null
        streamTexturePlugin?.dispose()
        streamTexturePlugin = null
        engineExecutor.shutdown()
        super.onDestroy()
    }
}
