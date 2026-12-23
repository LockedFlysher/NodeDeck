package com.nodedeck.nodedeck_flutter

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
    }

    private val engineExecutor = Executors.newSingleThreadExecutor()
    private val mainHandler = Handler(Looper.getMainLooper())

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, ENGINE_CHANNEL)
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

    override fun onDestroy() {
        engineExecutor.shutdown()
        super.onDestroy()
    }
}
