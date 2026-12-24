package com.nodedeck.nodedeck_flutter

import android.content.Intent
import android.media.MediaCodecList
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import org.json.JSONObject
import java.io.File
import java.util.concurrent.Executors

class MainActivity : FlutterActivity() {
    companion object {
        private const val ENGINE_CHANNEL = "com.nodedeck.app/engine"
        private const val DEEPLINK_CHANNEL = "com.nodedeck.app/deeplink"
        private const val MOBILE_MESH_CHANNEL = "com.nodedeck.app/mobile_mesh"
    }

    private val engineExecutor = Executors.newSingleThreadExecutor()
    private val mainHandler = Handler(Looper.getMainLooper())
    private var deepLinkChannel: MethodChannel? = null
    private var streamTexturePlugin: StreamTexturePlugin? = null
    private var pendingDeepLink: String? = null

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        captureDeepLinkFromIntent(intent)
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

        // Mobile Mesh & Hardware Decode capability probe (com.nodedeck.app/mobile_mesh)
        MethodChannel(messenger, MOBILE_MESH_CHANNEL).setMethodCallHandler { call, result ->
            when (call.method) {
                "getCapabilities" -> result.success(buildMobileCapabilities())
                "getStatus" -> result.success(
                    mapOf(
                        "platform" to "android",
                        "vpnServiceConfigured" to false,
                        "tunnelActive" to false,
                        "easytierEmbedded" to true,
                    ),
                )
                else -> result.notImplemented()
            }
        }

        // Embedded Rust nodedeck-engine bridge (com.nodedeck.app/engine)
        MethodChannel(messenger, ENGINE_CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "startEngine" -> {
                        val stateDir = File(filesDir, "nodedeck")
                        engineExecutor.execute {
                            try {
                                if (!stateDir.exists()) {
                                    stateDir.mkdirs()
                                }
                                val raw = EmbeddedEngineBridge.nativeStartEngine(stateDir.absolutePath)
                                val json = JSONObject(raw)
                                val ok = json.optBoolean("ok", false)
                                if (ok) {
                                    val port = json.optInt("port", 0)
                                    val token = json.optString("token", "")
                                    if (port > 0 && token.isNotEmpty()) {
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
            "deviceModel" to "${Build.MANUFACTURER} ${Build.MODEL}".trim(),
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
        deepLinkChannel?.setMethodCallHandler(null)
        deepLinkChannel = null
        streamTexturePlugin?.dispose()
        streamTexturePlugin = null
        engineExecutor.shutdown()
        super.onDestroy()
    }
}
