package com.nodedeck.nodedeck_flutter

import android.os.Handler
import android.os.Looper
import android.util.Log
import android.view.Surface
import com.nodedeck.android.stream.MediaCodecVideoDecoder
import com.nodedeck.android.stream.MoonlightCallbackListener
import com.nodedeck.android.stream.MoonlightNative
import com.nodedeck.android.stream.OpusAudioPlayer
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.view.TextureRegistry
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors

/**
 * Native Android [TextureRegistry.SurfaceTextureEntry] bridge running in-process
 * Moonlight (`MoonlightNative`) + zero-copy hardware `MediaCodec` video + `OpusAudioPlayer`.
 */
class StreamTexturePlugin(
    private val textureRegistry: TextureRegistry,
    messenger: BinaryMessenger,
) : MethodChannel.MethodCallHandler, EventChannel.StreamHandler {

    companion object {
        const val METHOD_CHANNEL_NAME = "com.nodedeck.app/stream_texture"
        const val EVENT_CHANNEL_NAME = "com.nodedeck.app/stream_texture/events"
    }

    private val methodChannel = MethodChannel(messenger, METHOD_CHANNEL_NAME)
    private val eventChannel = EventChannel(messenger, EVENT_CHANNEL_NAME)
    private val mainHandler = Handler(Looper.getMainLooper())
    private val moonlightExecutor: ExecutorService = Executors.newSingleThreadExecutor { r ->
        Thread(r, "nd-moonlight-connect").apply { isDaemon = true }
    }
    private val stateLock = Any()

    @Volatile
    private var eventSink: EventChannel.EventSink? = null

    @Volatile
    private var nativeMoonlightActive: Boolean = false
    private var nativeVideoDecoder: MediaCodecVideoDecoder? = null
    private var nativeAudioPlayer: OpusAudioPlayer? = null
    private var nativeStreamWidth: Int = 1920
    private var nativeStreamHeight: Int = 1080
    private var nativeRouteBadge: String = ""

    private var surfaceEntry: TextureRegistry.SurfaceTextureEntry? = null
    private var renderSurface: Surface? = null

    init {
        methodChannel.setMethodCallHandler(this)
        eventChannel.setStreamHandler(this)
    }

    fun dispose() {
        methodChannel.setMethodCallHandler(null)
        eventChannel.setStreamHandler(null)
        teardownSessionInternal()
        moonlightExecutor.shutdown()
    }

    // -------------------------------------------------------------------------
    // EventChannel.StreamHandler
    // -------------------------------------------------------------------------

    override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
        eventSink = events
    }

    override fun onCancel(arguments: Any?) {
        eventSink = null
    }

    // -------------------------------------------------------------------------
    // MethodChannel.MethodCallHandler
    // -------------------------------------------------------------------------

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "createSession" -> handleCreateSession(result)
            "startNativeMoonlight" -> {
                val args = call.arguments as? Map<*, *>
                if (args == null) {
                    result.error("INVALID_ARGS", "startNativeMoonlight expects a map argument", null)
                    return
                }
                handleStartNativeMoonlight(args, result)
            }
            "sendInput" -> {
                val args = call.arguments as? Map<*, *>
                if (args == null) {
                    result.error("INVALID_ARGS", "sendInput expects a map argument", null)
                    return
                }
                result.success(if (nativeMoonlightActive) handleNativeMoonlightInput(args) else false)
            }
            "destroySession" -> {
                val reqTid = ((call.arguments as? Map<*, *>)?.get("textureId") as? Number)?.toLong()
                if (reqTid != null) {
                    val curTid = synchronized(stateLock) { surfaceEntry?.id() }
                    if (curTid != null && curTid != reqTid) {
                        result.success(true)
                        return
                    }
                }
                teardownSessionInternal()
                result.success(true)
            }
            else -> result.notImplemented()
        }
    }

    private fun handleCreateSession(result: MethodChannel.Result) {
        teardownSessionInternal()

        val entry = textureRegistry.createSurfaceTexture()
        val textureId = entry.id()

        synchronized(stateLock) {
            surfaceEntry = entry
            renderSurface = null
            nativeMoonlightActive = false
        }

        result.success(
            mapOf(
                "textureId" to textureId,
                "port" to 0,
                "token" to "",
                "mode" to "native",
                "supported" to true,
            ),
        )
    }

    private fun teardownSessionInternal() {
        val wasNative = nativeMoonlightActive
        nativeMoonlightActive = false

        val oldDecoder: MediaCodecVideoDecoder?
        val oldAudio: OpusAudioPlayer?
        val oldSurface: Surface?
        val oldEntry: TextureRegistry.SurfaceTextureEntry?

        synchronized(stateLock) {
            oldDecoder = nativeVideoDecoder
            nativeVideoDecoder = null
            oldAudio = nativeAudioPlayer
            nativeAudioPlayer = null
            oldSurface = renderSurface
            renderSurface = null
            oldEntry = surfaceEntry
            surfaceEntry = null
        }

        if (wasNative || oldDecoder != null || oldAudio != null) {
            MoonlightNative.interruptAndDisableInput()
            // Strictly order teardown: stop Moonlight + release MediaCodec BEFORE releasing
            // Surface / SurfaceTextureEntry so MediaCodec never renders to a freed ANativeWindow.
            moonlightExecutor.execute {
                runCatching { MoonlightNative.stopConnectionBlocking() }
                runCatching { oldDecoder?.cleanup() }
                runCatching { oldAudio?.cleanup() }
                runCatching { oldSurface?.release() }
                if (oldEntry != null) {
                    mainHandler.post { runCatching { oldEntry.release() } }
                }
            }
        } else {
            runCatching { oldSurface?.release() }
            if (oldEntry != null) {
                if (Looper.myLooper() == Looper.getMainLooper()) {
                    runCatching { oldEntry.release() }
                } else {
                    mainHandler.post { runCatching { oldEntry.release() } }
                }
            }
        }
    }

    // -------------------------------------------------------------------------
    // Native Android Moonlight + Hardware MediaCodec (Zero-Copy onto Flutter SurfaceTexture)
    // -------------------------------------------------------------------------

    private fun handleStartNativeMoonlight(args: Map<*, *>, result: MethodChannel.Result) {
        val entry = synchronized(stateLock) { surfaceEntry }
        if (entry == null) {
            result.error("NO_SESSION", "Call createSession before startNativeMoonlight", null)
            return
        }

        val address = (args["address"] ?: "").toString().trim()
        val appVersion = (args["app_version"] ?: args["appVersion"] ?: "").toString().trim()
        val gfeVersion = (args["gfe_version"] ?: args["gfeVersion"] ?: "").toString().trim()
        val rtspUrl = (args["rtsp_session_url"] ?: args["rtspUrl"] ?: "").toString().trim()
        val rikeyHex = (args["rikey_hex"] ?: args["rikeyHex"] ?: "").toString().trim()
        val rikeyId = ((args["rikey_id"] ?: args["rikeyId"]) as? Number)?.toInt()
            ?: (args["rikey_id"] ?: args["rikeyId"])?.toString()?.toIntOrNull()
            ?: 0
        val codecSupport = ((args["server_codec_mode_support"] ?: args["serverCodecModeSupport"]) as? Number)?.toInt() ?: 0
        val width = (((args["width"]) as? Number)?.toInt() ?: 1920).coerceIn(320, 4096)
        val height = (((args["height"]) as? Number)?.toInt() ?: 1080).coerceIn(240, 2160)
        val fps = (((args["fps"]) as? Number)?.toInt() ?: 60).coerceIn(24, 120)
        val bitrateKbps = (((args["bitrate_kbps"] ?: args["bitrateKbps"]) as? Number)?.toInt() ?: 10000).coerceIn(1000, 100000)
        val enableHevc = (args["enable_hevc"] ?: args["enableHevc"]) == true
        val routeBadge = (args["route_badge"] ?: args["routeBadge"] ?: "").toString().trim()

        val rikeyBytes = decodeHexBytes(rikeyHex)
        if (address.isEmpty() || rtspUrl.isEmpty() || rikeyBytes.size != 16) {
            result.error("INVALID_LAUNCH", "Missing address, rtsp_session_url, or 16-byte rikey_hex", null)
            return
        }

        // Prepare zero-copy hardware Surface backed by Flutter's SurfaceTexture.
        val surfTex = entry.surfaceTexture()
        surfTex.setDefaultBufferSize(width, height)
        val surface = Surface(surfTex)

        val decoder = MediaCodecVideoDecoder { stats ->
            if (!nativeMoonlightActive) return@MediaCodecVideoDecoder
            val dims = stats.resolution.split("×")
            val curW = dims.getOrNull(0)?.toIntOrNull() ?: nativeStreamWidth
            val curH = dims.getOrNull(1)?.toIntOrNull() ?: nativeStreamHeight
            emitEvent(
                mapOf(
                    "type" to "telemetry",
                    "data" to mapOf(
                        "width" to curW,
                        "height" to curH,
                        "fps" to stats.fps.toDouble(),
                        "bitrate_kbps" to (stats.bitrateMbps * 1000.0).toInt(),
                        "rtt_ms" to stats.networkRttMs.toDouble(),
                        "decode_ms" to stats.hostLatencyMs,
                        "codec" to stats.codec,
                        "hwaccel" to stats.rendererStatus,
                        "route" to nativeRouteBadge,
                    ),
                ),
            )
        }
        val audio = OpusAudioPlayer()
        decoder.attachSurface(surface)

        val oldSurface: Surface?
        val oldDecoder: MediaCodecVideoDecoder?
        val oldAudio: OpusAudioPlayer?
        synchronized(stateLock) {
            oldSurface = renderSurface
            oldDecoder = nativeVideoDecoder
            oldAudio = nativeAudioPlayer
            renderSurface = surface
            nativeStreamWidth = width
            nativeStreamHeight = height
            nativeRouteBadge = routeBadge
            nativeVideoDecoder = decoder
            nativeAudioPlayer = audio
            nativeMoonlightActive = true
        }
        if (oldDecoder != null || oldAudio != null || oldSurface != null) {
            moonlightExecutor.execute {
                runCatching { oldDecoder?.cleanup() }
                runCatching { oldAudio?.cleanup() }
                runCatching { oldSurface?.release() }
            }
        }

        val gen = MoonlightNative.nextGeneration()
        val listener = object : MoonlightCallbackListener {
            override fun onVideoSetup(videoFormat: Int, w: Int, h: Int, redrawRate: Int): Int {
                nativeStreamWidth = w.coerceAtLeast(16)
                nativeStreamHeight = h.coerceAtLeast(16)
                mainHandler.post {
                    runCatching { entry.surfaceTexture().setDefaultBufferSize(nativeStreamWidth, nativeStreamHeight) }
                }
                return decoder.setup(videoFormat, nativeStreamWidth, nativeStreamHeight, redrawRate)
            }

            override fun onVideoCleanup() {
                decoder.cleanup()
            }

            override fun onSubmitDecodeUnit(
                data: ByteArray,
                frameType: Int,
                hostLatencyTenthsMs: Int,
                presentationTimeUs: Long,
            ): Int = decoder.submitDecodeUnit(data, frameType, hostLatencyTenthsMs, presentationTimeUs)

            override fun onAudioInit(sampleRate: Int, channelCount: Int, samplesPerFrame: Int): Int =
                audio.init(sampleRate, channelCount, samplesPerFrame)

            override fun onAudioDecodeAndPlay(data: ByteArray) {
                audio.decodeAndPlay(data)
            }

            override fun onAudioCleanup() {
                audio.cleanup()
            }

            override fun onStageStarting(stageName: String) {
                Log.i("NodeDeckStream", "Moonlight stage starting: $stageName")
            }

            override fun onStageFailed(stageName: String, errorCode: Int) {
                Log.e("NodeDeckStream", "Moonlight stage failed: $stageName ($errorCode)")
                emitEvent(mapOf("type" to "error", "message" to "Moonlight stage $stageName failed ($errorCode)"))
            }

            override fun onConnectionStarted() {
                Log.i("NodeDeckStream", "Moonlight hardware MediaCodec stream connected (${width}x${height}@${fps})")
                emitEvent(mapOf("type" to "connected"))
            }

            override fun onConnectionTerminated(errorCode: Int) {
                Log.w("NodeDeckStream", "Moonlight stream terminated (code=$errorCode)")
                nativeMoonlightActive = false
                emitEvent(mapOf("type" to "disconnected", "reason" to "terminated:$errorCode"))
            }
        }

        // Start Limelight handshake asynchronously so Flutter UI stays responsive.
        moonlightExecutor.execute {
            try {
                val rc = MoonlightNative.startConnectionBlocking(
                    generation = gen,
                    listener = listener,
                    address = address,
                    appVersion = appVersion,
                    gfeVersion = gfeVersion,
                    rtspUrl = rtspUrl,
                    serverCodecModeSupport = codecSupport,
                    width = width,
                    height = height,
                    fps = fps,
                    bitrateKbps = bitrateKbps,
                    rikey = rikeyBytes,
                    rikeyId = rikeyId,
                    enableHevc = enableHevc,
                )
                if (rc == 0) {
                    mainHandler.post { result.success(true) }
                } else {
                    nativeMoonlightActive = false
                    decoder.cleanup()
                    audio.cleanup()
                    val msg = "Moonlight connection failed (rc=$rc)"
                    emitEvent(mapOf("type" to "error", "message" to msg))
                    mainHandler.post { result.error("MOONLIGHT_CONNECT_FAILED", msg, null) }
                }
            } catch (t: Throwable) {
                nativeMoonlightActive = false
                decoder.cleanup()
                audio.cleanup()
                val msg = t.message ?: t.javaClass.simpleName
                emitEvent(mapOf("type" to "error", "message" to msg))
                mainHandler.post { result.error("MOONLIGHT_EXCEPTION", msg, null) }
            }
        }
    }

    private fun handleNativeMoonlightInput(args: Map<*, *>): Boolean {
        val op = (args["op"] ?: "").toString()
        when (op) {
            "mouse_abs" -> {
                val xNorm = (args["x"] as? Number)?.toDouble() ?: return false
                val yNorm = (args["y"] as? Number)?.toDouble() ?: return false
                val refW = ((args["w"] as? Number)?.toInt() ?: nativeStreamWidth).coerceAtLeast(1)
                val refH = ((args["h"] as? Number)?.toInt() ?: nativeStreamHeight).coerceAtLeast(1)
                val px = (xNorm.coerceIn(0.0, 1.0) * refW).toInt()
                val py = (yNorm.coerceIn(0.0, 1.0) * refH).toInt()
                MoonlightNative.sendMousePosition(px, py, refW, refH)
                return true
            }
            "mouse_rel" -> {
                val dx = (args["dx"] as? Number)?.toInt() ?: 0
                val dy = (args["dy"] as? Number)?.toInt() ?: 0
                MoonlightNative.sendMouseMove(dx, dy)
                return true
            }
            "mouse_btn", "mouse_button" -> {
                val btn = (args["button"] as? Number)?.toInt() ?: 1
                val down = args["down"] == true
                val mapped = when (btn) {
                    2 -> MoonlightNative.BUTTON_MIDDLE
                    3 -> MoonlightNative.BUTTON_RIGHT
                    else -> MoonlightNative.BUTTON_LEFT
                }
                MoonlightNative.sendMouseButton(down, mapped)
                return true
            }
            "scroll" -> {
                val dx = (args["dx"] as? Number)?.toInt() ?: 0
                val dy = (args["dy"] as? Number)?.toInt() ?: 0
                if (dy != 0) MoonlightNative.sendScroll(dy)
                if (dx != 0) MoonlightNative.sendHScroll(dx)
                return true
            }
            "key" -> {
                val vk = (args["vk"] as? Number)?.toInt() ?: return false
                val down = args["down"] == true
                val mods = ((args["mods"] as? Number)?.toInt() ?: 0).toByte()
                val isExtended = (args["extended"] == true) || vk in setOf(
                    0x21, 0x22, 0x23, 0x24, 0x25, 0x26, 0x27, 0x28,
                    0x2C, 0x2D, 0x2E, 0x5B, 0x5C, 0x5D, 0x6F, 0xA1, 0xA3, 0xA5,
                )
                MoonlightNative.sendVirtualKey(vk, down, isExtended, mods)
                return true
            }
            "text" -> {
                val text = (args["text"] ?: "").toString()
                if (text.isNotEmpty()) MoonlightNative.sendUtf8Text(text)
                return true
            }
            "release_modifiers" -> {
                MoonlightNative.releaseAllRemoteModifiers()
                return true
            }
            "stop" -> {
                teardownSessionInternal()
                return true
            }
            else -> return false
        }
    }

    private fun decodeHexBytes(hex: String): ByteArray {
        val clean = hex.trim()
        if (clean.length % 2 != 0) return ByteArray(0)
        val out = ByteArray(clean.length / 2)
        for (i in out.indices) {
            val hi = Character.digit(clean[i * 2], 16)
            val lo = Character.digit(clean[i * 2 + 1], 16)
            if (hi < 0 || lo < 0) return ByteArray(0)
            out[i] = ((hi shl 4) or lo).toByte()
        }
        return out
    }

    private fun emitEvent(event: Map<String, Any>) {
        mainHandler.post {
            eventSink?.success(event)
        }
    }
}
