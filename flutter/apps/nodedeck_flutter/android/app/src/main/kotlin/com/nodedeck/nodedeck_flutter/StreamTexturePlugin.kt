package com.nodedeck.nodedeck_flutter

import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Rect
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
import org.json.JSONArray
import org.json.JSONObject
import java.io.BufferedInputStream
import java.io.EOFException
import java.io.InputStream
import java.io.OutputStream
import java.net.InetAddress
import java.net.ServerSocket
import java.net.Socket
import java.security.SecureRandom
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors

/**
 * Native Android [TextureRegistry.SurfaceTextureEntry] + [Canvas] bridge
 * implementing the NodeDeck loopback binary texture pipe (`NDFR` framing +
 * `AUTH <token>\n` handshake).
 */
class StreamTexturePlugin(
    private val textureRegistry: TextureRegistry,
    messenger: BinaryMessenger,
) : MethodChannel.MethodCallHandler, EventChannel.StreamHandler {

    companion object {
        const val METHOD_CHANNEL_NAME = "com.nodedeck.app/stream_texture"
        const val EVENT_CHANNEL_NAME = "com.nodedeck.app/stream_texture/events"
        private const val MAX_PAYLOAD_BYTES = 128 * 1024 * 1024
    }

    private val methodChannel = MethodChannel(messenger, METHOD_CHANNEL_NAME)
    private val eventChannel = EventChannel(messenger, EVENT_CHANNEL_NAME)
    private val mainHandler = Handler(Looper.getMainLooper())
    private val acceptExecutor: ExecutorService = Executors.newSingleThreadExecutor()
    private val readerExecutor: ExecutorService = Executors.newSingleThreadExecutor()
    private val moonlightExecutor: ExecutorService = Executors.newSingleThreadExecutor { r ->
        Thread(r, "nd-moonlight-connect").apply { isDaemon = true }
    }
    private val stateLock = Any()
    private val writeLock = Any()
    private val secureRandom = SecureRandom()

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
    private var surfaceWidth: Int = 0
    private var surfaceHeight: Int = 0
    private var frameBitmap: Bitmap? = null
    private var argbPixels: IntArray = IntArray(0)

    private var serverSocket: ServerSocket? = null
    private var clientSocket: Socket? = null
    private var clientOutput: OutputStream? = null
    private var authToken: String = ""
    private var sessionGeneration: Long = 0L

    init {
        methodChannel.setMethodCallHandler(this)
        eventChannel.setStreamHandler(this)
    }

    fun dispose() {
        methodChannel.setMethodCallHandler(null)
        eventChannel.setStreamHandler(null)
        teardownSessionInternal(sendStopPacket = false)
        acceptExecutor.shutdownNow()
        readerExecutor.shutdownNow()
        moonlightExecutor.shutdownNow()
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
                if (nativeMoonlightActive) {
                    result.success(handleNativeMoonlightInput(args))
                } else {
                    result.success(sendControlJson(args))
                }
            }
            "destroySession" -> {
                teardownSessionInternal(sendStopPacket = true)
                result.success(true)
            }
            else -> result.notImplemented()
        }
    }

    private fun handleCreateSession(result: MethodChannel.Result) {
        teardownSessionInternal(sendStopPacket = false)

        val token = generateRandomHexToken(16)
        val socket: ServerSocket
        try {
            socket = ServerSocket(0, 4, InetAddress.getByName("127.0.0.1"))
            socket.reuseAddress = true
        } catch (t: Throwable) {
            result.error(
                "SOCKET_FAILED",
                "Failed to bind loopback texture socket: ${t.message ?: t.javaClass.simpleName}",
                null,
            )
            return
        }

        val boundPort = socket.localPort
        val entry = textureRegistry.createSurfaceTexture()
        val textureId = entry.id()

        val currentGen: Long
        synchronized(stateLock) {
            sessionGeneration += 1L
            currentGen = sessionGeneration
            surfaceEntry = entry
            renderSurface = null
            surfaceWidth = 0
            surfaceHeight = 0
            frameBitmap = null
            serverSocket = socket
            clientSocket = null
            clientOutput = null
            authToken = token
        }

        acceptExecutor.execute {
            acceptLoop(expectedGeneration = currentGen, listenSocket = socket)
        }

        result.success(
            mapOf(
                "textureId" to textureId,
                "port" to boundPort,
                "token" to token,
                "supported" to true,
            ),
        )
    }

    private fun teardownSessionInternal(sendStopPacket: Boolean) {
        val wasNative = nativeMoonlightActive
        nativeMoonlightActive = false
        if (wasNative) {
            MoonlightNative.interruptAndDisableInput()
            val oldDecoder = synchronized(stateLock) {
                val d = nativeVideoDecoder
                nativeVideoDecoder = null
                d
            }
            val oldAudio = synchronized(stateLock) {
                val a = nativeAudioPlayer
                nativeAudioPlayer = null
                a
            }
            moonlightExecutor.execute {
                runCatching { MoonlightNative.stopConnectionBlocking() }
                runCatching { oldDecoder?.cleanup() }
                runCatching { oldAudio?.cleanup() }
            }
        } else if (sendStopPacket) {
            sendControlJson(mapOf("op" to "stop"))
        }

        val oldServer: ServerSocket?
        val oldClient: Socket?
        val oldSurface: Surface?
        val oldEntry: TextureRegistry.SurfaceTextureEntry?
        val oldBitmap: Bitmap?

        synchronized(stateLock) {
            sessionGeneration += 1L
            oldServer = serverSocket
            serverSocket = null
            oldClient = clientSocket
            clientSocket = null
            clientOutput = null
            oldSurface = renderSurface
            renderSurface = null
            surfaceWidth = 0
            surfaceHeight = 0
            oldEntry = surfaceEntry
            surfaceEntry = null
            oldBitmap = frameBitmap
            frameBitmap = null
            argbPixels = IntArray(0)
            authToken = ""
        }

        runCatching { oldClient?.close() }
        runCatching { oldServer?.close() }
        runCatching { oldSurface?.release() }
        runCatching { oldBitmap?.recycle() }

        if (oldEntry != null) {
            if (Looper.myLooper() == Looper.getMainLooper()) {
                runCatching { oldEntry.release() }
            } else {
                mainHandler.post { runCatching { oldEntry.release() } }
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
        synchronized(stateLock) {
            oldSurface = renderSurface
            renderSurface = surface
            surfaceWidth = width
            surfaceHeight = height
            nativeStreamWidth = width
            nativeStreamHeight = height
            nativeRouteBadge = routeBadge
            nativeVideoDecoder = decoder
            nativeAudioPlayer = audio
            nativeMoonlightActive = true
        }
        runCatching { oldSurface?.release() }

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
                MoonlightNative.sendVirtualKey(vk, down, false, mods)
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
                teardownSessionInternal(sendStopPacket = false)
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

    // -------------------------------------------------------------------------
    // Loopback TCP Server & Binary NDFR Protocol
    // -------------------------------------------------------------------------

    private fun acceptLoop(expectedGeneration: Long, listenSocket: ServerSocket) {
        while (!listenSocket.isClosed) {
            val accepted: Socket = try {
                listenSocket.accept()
            } catch (_: Throwable) {
                break
            }

            val (isCurrent, expectedToken) = synchronized(stateLock) {
                (sessionGeneration == expectedGeneration) to authToken
            }
            if (!isCurrent || expectedToken.isEmpty()) {
                runCatching { accepted.close() }
                break
            }

            runCatching { accepted.tcpNoDelay = true }
            readerExecutor.execute {
                handleClientConnection(
                    socket = accepted,
                    expectedGeneration = expectedGeneration,
                    expectedToken = expectedToken,
                )
            }
        }
    }

    private fun handleClientConnection(
        socket: Socket,
        expectedGeneration: Long,
        expectedToken: String,
    ) {
        var disconnectReason = "eof"
        try {
            val input = BufferedInputStream(socket.getInputStream(), 65536)
            val output = socket.getOutputStream()

            val authLine = readLine(input, maxBytes = 256) ?: run {
                runCatching { socket.close() }
                return
            }

            val expectedLine = "AUTH $expectedToken"
            if (!constantTimeEquals(authLine, expectedLine)) {
                runCatching { socket.close() }
                return
            }

            output.write("OK\n".toByteArray(Charsets.UTF_8))
            output.flush()

            val previousClient: Socket?
            synchronized(stateLock) {
                if (sessionGeneration != expectedGeneration) {
                    runCatching { socket.close() }
                    return
                }
                previousClient = clientSocket
                clientSocket = socket
                clientOutput = output
            }
            runCatching { previousClient?.close() }

            emitEvent(mapOf("type" to "connected"))

            val header = ByteArray(9)
            var payloadBuffer = ByteArray(0)

            while (true) {
                if (!readExact(input, header, 0, 9)) {
                    disconnectReason = "closed"
                    break
                }

                // Verify "NDFR" magic
                if (header[0] != 0x4E.toByte() ||
                    header[1] != 0x44.toByte() ||
                    header[2] != 0x46.toByte() ||
                    header[3] != 0x52.toByte()
                ) {
                    disconnectReason = "invalid_magic"
                    break
                }

                val kind = header[4].toInt() and 0xFF
                val payloadLen = readUInt32LE(header, 5)
                if (payloadLen < 0L || payloadLen > MAX_PAYLOAD_BYTES.toLong()) {
                    disconnectReason = "invalid_payload_length"
                    break
                }

                val lenInt = payloadLen.toInt()
                if (payloadBuffer.size < lenInt) {
                    payloadBuffer = ByteArray(lenInt)
                }

                if (lenInt > 0 && !readExact(input, payloadBuffer, 0, lenInt)) {
                    disconnectReason = "truncated_payload"
                    break
                }

                val stillActive = synchronized(stateLock) {
                    sessionGeneration == expectedGeneration
                }
                if (!stillActive) {
                    disconnectReason = "session_closed"
                    break
                }

                if (kind == 1) {
                    // BGRA Video Frame: [u32 width][u32 height][u32 stride][pixels]
                    if (lenInt >= 12) {
                        val width = readUInt32LE(payloadBuffer, 0).toInt()
                        val height = readUInt32LE(payloadBuffer, 4).toInt()
                        val stride = readUInt32LE(payloadBuffer, 8).toInt()
                        val required = 12L + height.toLong() * stride.toLong()
                        if (width in 1..16384 &&
                            height in 1..16384 &&
                            stride >= width * 4 &&
                            lenInt.toLong() >= required
                        ) {
                            renderBgraFrame(
                                expectedGeneration = expectedGeneration,
                                width = width,
                                height = height,
                                stride = stride,
                                payload = payloadBuffer,
                            )
                        }
                    }
                } else if (kind == 2) {
                    // JSON Telemetry
                    val jsonString = String(payloadBuffer, 0, lenInt, Charsets.UTF_8)
                    val eventPayload = HashMap<String, Any>()
                    eventPayload["type"] = "telemetry"
                    eventPayload["json"] = jsonString
                    runCatching {
                        val obj = JSONObject(jsonString)
                        eventPayload["data"] = jsonObjectToMap(obj)
                    }
                    emitEvent(eventPayload)
                }
            }
        } catch (_: EOFException) {
            disconnectReason = "eof"
        } catch (_: Throwable) {
            disconnectReason = "closed"
        } finally {
            var shouldEmitDisconnect = false
            synchronized(stateLock) {
                if (clientSocket === socket) {
                    clientSocket = null
                    clientOutput = null
                    shouldEmitDisconnect = (sessionGeneration == expectedGeneration)
                }
            }
            runCatching { socket.close() }
            if (shouldEmitDisconnect) {
                emitEvent(
                    mapOf(
                        "type" to "disconnected",
                        "reason" to disconnectReason,
                    ),
                )
            }
        }
    }

    private fun renderBgraFrame(
        expectedGeneration: Long,
        width: Int,
        height: Int,
        stride: Int,
        payload: ByteArray,
    ) {
        val surface: Surface
        val bitmap: Bitmap
        val pixels: IntArray

        synchronized(stateLock) {
            if (sessionGeneration != expectedGeneration) return
            val entry = surfaceEntry ?: return

            if (renderSurface == null || surfaceWidth != width || surfaceHeight != height) {
                runCatching { renderSurface?.release() }
                val st = entry.surfaceTexture()
                st.setDefaultBufferSize(width, height)
                renderSurface = Surface(st)
                surfaceWidth = width
                surfaceHeight = height
            }

            val existingBmp = frameBitmap
            if (existingBmp == null || existingBmp.width != width || existingBmp.height != height || existingBmp.isRecycled) {
                runCatching { existingBmp?.recycle() }
                frameBitmap = Bitmap.createBitmap(width, height, Bitmap.Config.ARGB_8888)
            }

            val totalPixels = width * height
            if (argbPixels.size < totalPixels) {
                argbPixels = IntArray(totalPixels)
            }

            surface = renderSurface ?: return
            bitmap = frameBitmap ?: return
            pixels = argbPixels
        }

        // Convert BGRA byte rows ([B, G, R, A]) to Android ARGB_8888 ints (0xAARRGGBB).
        var dstIdx = 0
        for (row in 0 until height) {
            var srcOffset = 12 + row * stride
            for (col in 0 until width) {
                val b = payload[srcOffset].toInt() and 0xFF
                val g = payload[srcOffset + 1].toInt() and 0xFF
                val r = payload[srcOffset + 2].toInt() and 0xFF
                val a = payload[srcOffset + 3].toInt() and 0xFF
                pixels[dstIdx++] = (a shl 24) or (r shl 16) or (g shl 8) or b
                srcOffset += 4
            }
        }

        bitmap.setPixels(pixels, 0, width, 0, 0, width, height)

        if (!surface.isValid) return
        val canvas: Canvas = try {
            surface.lockCanvas(Rect(0, 0, width, height))
        } catch (_: Throwable) {
            return
        }
        try {
            canvas.drawBitmap(bitmap, 0f, 0f, null)
        } finally {
            runCatching { surface.unlockCanvasAndPost(canvas) }
        }
    }

    private fun sendControlJson(payload: Map<*, *>): Boolean {
        val jsonBytes: ByteArray = try {
            JSONObject(payload).toString().toByteArray(Charsets.UTF_8)
        } catch (_: Throwable) {
            return false
        }

        val out = synchronized(stateLock) { clientOutput } ?: return false
        val bodyLen = jsonBytes.size
        val packet = ByteArray(9 + bodyLen)
        packet[0] = 0x4E.toByte() // 'N'
        packet[1] = 0x44.toByte() // 'D'
        packet[2] = 0x46.toByte() // 'F'
        packet[3] = 0x52.toByte() // 'R'
        packet[4] = 0x03.toByte() // kind = 3 (control / input)
        packet[5] = (bodyLen and 0xFF).toByte()
        packet[6] = ((bodyLen ushr 8) and 0xFF).toByte()
        packet[7] = ((bodyLen ushr 16) and 0xFF).toByte()
        packet[8] = ((bodyLen ushr 24) and 0xFF).toByte()
        System.arraycopy(jsonBytes, 0, packet, 9, bodyLen)

        return synchronized(writeLock) {
            try {
                out.write(packet)
                out.flush()
                true
            } catch (_: Throwable) {
                false
            }
        }
    }

    private fun emitEvent(event: Map<String, Any>) {
        mainHandler.post {
            eventSink?.success(event)
        }
    }

    // -------------------------------------------------------------------------
    // Helpers
    // -------------------------------------------------------------------------

    private fun generateRandomHexToken(byteCount: Int): String {
        val bytes = ByteArray(byteCount)
        secureRandom.nextBytes(bytes)
        val sb = StringBuilder(byteCount * 2)
        for (b in bytes) {
            sb.append(String.format("%02x", b.toInt() and 0xFF))
        }
        return sb.toString()
    }

    private fun constantTimeEquals(a: String, b: String): Boolean {
        val aBytes = a.toByteArray(Charsets.UTF_8)
        val bBytes = b.toByteArray(Charsets.UTF_8)
        if (aBytes.size != bBytes.size) return false
        var diff = 0
        for (i in aBytes.indices) {
            diff = diff or ((aBytes[i].toInt() and 0xFF) xor (bBytes[i].toInt() and 0xFF))
        }
        return diff == 0
    }

    private fun readLine(input: InputStream, maxBytes: Int): String? {
        val buf = ByteArray(maxBytes)
        var len = 0
        while (len < maxBytes) {
            val ch = input.read()
            if (ch < 0) return null
            if (ch == 0x0A) break
            if (ch != 0x0D) {
                buf[len++] = ch.toByte()
            }
        }
        return String(buf, 0, len, Charsets.UTF_8)
    }

    private fun readExact(input: InputStream, dst: ByteArray, offset: Int, count: Int): Boolean {
        var readSoFar = 0
        while (readSoFar < count) {
            val n = input.read(dst, offset + readSoFar, count - readSoFar)
            if (n < 0) return false
            readSoFar += n
        }
        return true
    }

    private fun readUInt32LE(bytes: ByteArray, offset: Int): Long {
        return (bytes[offset].toLong() and 0xFFL) or
            ((bytes[offset + 1].toLong() and 0xFFL) shl 8) or
            ((bytes[offset + 2].toLong() and 0xFFL) shl 16) or
            ((bytes[offset + 3].toLong() and 0xFFL) shl 24)
    }

    private fun jsonObjectToMap(obj: JSONObject): Map<String, Any?> {
        val map = HashMap<String, Any?>()
        val keys = obj.keys()
        while (keys.hasNext()) {
            val k = keys.next()
            map[k] = jsonValueToKotlin(obj.opt(k))
        }
        return map
    }

    private fun jsonArrayToList(arr: JSONArray): List<Any?> {
        val list = ArrayList<Any?>(arr.length())
        for (i in 0 until arr.length()) {
            list.add(jsonValueToKotlin(arr.opt(i)))
        }
        return list
    }

    private fun jsonValueToKotlin(value: Any?): Any? {
        return when (value) {
            null, JSONObject.NULL -> null
            is JSONObject -> jsonObjectToMap(value)
            is JSONArray -> jsonArrayToList(value)
            else -> value
        }
    }
}
