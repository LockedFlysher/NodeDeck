package com.nodedeck.android.stream

import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.os.Handler
import android.os.Looper
import android.view.Surface
import com.nodedeck.android.core.AppLocalization
import com.nodedeck.android.core.ClipboardSyncManager
import com.nodedeck.android.core.PeerClipboardSnapshot
import com.nodedeck.android.core.PeerFileClient
import com.nodedeck.android.core.SSHHost
import com.nodedeck.android.core.SecureStore
import com.nodedeck.android.core.SshManager
import com.nodedeck.android.core.StreamQualityMath
import com.nodedeck.android.core.StreamRefreshRate
import com.nodedeck.android.core.StreamResolutionPreset
import com.nodedeck.android.core.SunshineClient
import com.nodedeck.android.core.SunshineLaunchSession
import com.nodedeck.android.mesh.MeshRuntimeController
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicReference

sealed class StreamConnectionState {
    data object Idle : StreamConnectionState()
    data class Connecting(val message: String) : StreamConnectionState()
    data object Streaming : StreamConnectionState()
    data class Disconnected(val reason: String?) : StreamConnectionState()
}

data class RemoteDisplayInfo(
    val id: String,
    val label: String,
    val resolution: String,
    val isPrimary: Boolean,
    val isSelected: Boolean
)

class StreamSession(
    private val context: Context,
    private val store: SecureStore,
    private val sshManager: SshManager,
    private val sunshineClient: SunshineClient,
    private val clipboardSyncManager: ClipboardSyncManager,
    private val peerFileClient: PeerFileClient = PeerFileClient()
) : MoonlightCallbackListener {

    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)

    private val _state = MutableStateFlow<StreamConnectionState>(StreamConnectionState.Idle)
    val state: StateFlow<StreamConnectionState> = _state.asStateFlow()

    private val _stats = MutableStateFlow(StreamPerformanceStats())
    val stats: StateFlow<StreamPerformanceStats> = _stats.asStateFlow()

    private val _targetWidth = MutableStateFlow(store.getStreamResolution().width)
    val targetWidth: StateFlow<Int> = _targetWidth.asStateFlow()

    private val _targetHeight = MutableStateFlow(store.getStreamResolution().height)
    val targetHeight: StateFlow<Int> = _targetHeight.asStateFlow()

    private val _targetFps = MutableStateFlow(store.getStreamRefreshRate().fps)
    val targetFps: StateFlow<Int> = _targetFps.asStateFlow()

    private val _streamTitle = MutableStateFlow("")
    val streamTitle: StateFlow<String> = _streamTitle.asStateFlow()

    private val _touchpadMode = MutableStateFlow(store.getTouchpadMode())
    val touchpadMode: StateFlow<Boolean> = _touchpadMode.asStateFlow()

    private val _privacyScreenEnabled = MutableStateFlow(false)
    val privacyScreenEnabled: StateFlow<Boolean> = _privacyScreenEnabled.asStateFlow()

    private val _privacyStatus = MutableStateFlow<String?>(null)
    val privacyStatus: StateFlow<String?> = _privacyStatus.asStateFlow()

    private val _bitrateCapNotice = MutableStateFlow<String?>(null)
    val bitrateCapNotice: StateFlow<String?> = _bitrateCapNotice.asStateFlow()

    private val _pendingFullBitrateKbps = MutableStateFlow<Int?>(null)
    val pendingFullBitrateKbps: StateFlow<Int?> = _pendingFullBitrateKbps.asStateFlow()

    private val _clipboardAutoSync = MutableStateFlow(store.getClipboardAutoSync())
    val clipboardAutoSync: StateFlow<Boolean> = _clipboardAutoSync.asStateFlow()

    private val _clipboardStatus = MutableStateFlow<String?>(null)
    val clipboardStatus: StateFlow<String?> = _clipboardStatus.asStateFlow()

    private val _audioMuted = MutableStateFlow(false)
    val audioMuted: StateFlow<Boolean> = _audioMuted.asStateFlow()

    private val _remoteDisplays = MutableStateFlow<List<RemoteDisplayInfo>>(emptyList())
    val remoteDisplays: StateFlow<List<RemoteDisplayInfo>> = _remoteDisplays.asStateFlow()

    private val _switchingDisplay = MutableStateFlow(false)
    val switchingDisplay: StateFlow<Boolean> = _switchingDisplay.asStateFlow()

    private val _displayStatus = MutableStateFlow<String?>(null)
    val displayStatus: StateFlow<String?> = _displayStatus.asStateFlow()

    private val _showRememberPasswordPrompt = MutableStateFlow(false)
    val showRememberPasswordPrompt: StateFlow<Boolean> = _showRememberPasswordPrompt.asStateFlow()
    private var hasHandledRememberPrompt = false

    private val videoDecoder = MediaCodecVideoDecoder { newStats ->
        _stats.value = newStats
    }
    private val audioPlayer = OpusAudioPlayer()

    private var launchJob: Job? = null
    private var clipboardSyncJob: Job? = null
    private var currentHost: SSHHost? = null
    private var allHosts: List<SSHHost> = emptyList()
    private var currentAddress = ""
    private var currentHttpPort = 47989
    @Volatile private var activeLaunch: SunshineLaunchSession? = null
    private val pendingCancelTarget = AtomicReference<Pair<String, Int>?>(null)
    private val clipboardSyncInFlight = AtomicBoolean(false)

    companion object {
        // Independent IO teardown scope so cancelling StreamSession.scope in destroy()
        // never drops Sunshine HTTPS /cancel or virtual-display / privacy restoration.
        private val teardownScope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    }

    private fun cancelSessionDetached(address: String, httpsPort: Int) {
        if (address.isBlank() || httpsPort <= 0) return
        teardownScope.launch {
            withContext(NonCancellable) {
                runCatching { sunshineClient.cancelSession(address, httpsPort) }
            }
        }
    }

    private fun cancelActiveSessionIfNeeded() {
        val target = pendingCancelTarget.getAndSet(null)
        val launched = activeLaunch
        activeLaunch = null
        val addr = launched?.address ?: target?.first.orEmpty()
        val httpsPort = launched?.httpsPort ?: target?.second ?: 0
        if (addr.isNotBlank() && httpsPort > 0) {
            cancelSessionDetached(addr, httpsPort)
        }
    }

    private suspend fun disableVirtualDisplayWithRetry(
        address: String,
        authToken: String,
        mode: String,
        placement: String,
        clientToken: String
    ) {
        if (address.isBlank() || authToken.isBlank()) return
        val firstAttempt = runCatching {
            peerFileClient.setVirtualDisplay(
                host = address,
                authToken = authToken,
                enabled = false,
                mode = mode,
                placement = placement,
                clientToken = clientToken
            )
        }
        if (firstAttempt.isFailure || firstAttempt.getOrNull()?.ok == false) {
            delay(350L)
            runCatching {
                peerFileClient.setVirtualDisplay(
                    host = address,
                    authToken = authToken,
                    enabled = false,
                    mode = mode,
                    placement = placement,
                    clientToken = clientToken
                )
            }
        }
    }

    private fun teardownVirtualDisplayDetached(
        address: String,
        authToken: String,
        mode: String,
        placement: String,
        clientToken: String
    ) {
        if (address.isBlank() || authToken.isBlank()) return
        teardownScope.launch {
            withContext(NonCancellable) {
                disableVirtualDisplayWithRetry(
                    address = address,
                    authToken = authToken,
                    mode = mode,
                    placement = placement,
                    clientToken = clientToken
                )
            }
        }
    }

    private fun teardownPrivacyDetached(
        address: String,
        authToken: String,
        clientToken: String,
        hostToRestore: SSHHost?,
        hostsSnapshot: List<SSHHost>
    ) {
        if ((address.isBlank() || authToken.isBlank()) && hostToRestore == null) return
        teardownScope.launch {
            withContext(NonCancellable) {
                if (address.isNotBlank() && authToken.isNotBlank()) {
                    runCatching {
                        peerFileClient.setPrivacyScreen(address, authToken, false, clientToken = clientToken)
                    }
                } else if (hostToRestore != null) {
                    runCatching {
                        sshManager.exec(
                            hostToRestore,
                            hostsSnapshot,
                            "brightnessctl -r >/dev/null 2>&1 || true",
                            timeoutMs = 5_000
                        )
                    }
                }
            }
        }
    }

    fun hasPendingRemoteDisplayTeardown(): Boolean =
        virtualDisplaySessionActive ||
            virtualDisplayRequested.get() ||
            _privacyScreenEnabled.value ||
            privacyScreenRequested.get()

    private fun cancelAndRestoreRemoteStateIfNeeded(cancelSunshine: Boolean = true) {
        val target = if (cancelSunshine) pendingCancelTarget.getAndSet(null) else null
        val launched = if (cancelSunshine) activeLaunch else null
        if (cancelSunshine) activeLaunch = null
        val cancelAddr = launched?.address ?: target?.first.orEmpty()
        val cancelHttpsPort = launched?.httpsPort ?: target?.second ?: 0

        val restorePrivacy = _privacyScreenEnabled.value || privacyScreenRequested.getAndSet(false)
        val restoreVirtual = virtualDisplaySessionActive || virtualDisplayRequested.getAndSet(false)

        val shouldCancel = cancelAddr.isNotBlank() && cancelHttpsPort > 0
        if (!shouldCancel && !restorePrivacy && !restoreVirtual) return

        val hostToRestore = if (restorePrivacy) currentHost else null
        val hostsSnapshot = allHosts
        val addr = currentAddress
        val meshTok = currentPeerAuthToken()
        val clientTok = currentPeerClientToken()
        val vdModeToRestore = virtualDisplayMode
        val vdPlacementToRestore = virtualDisplayPlacement

        if (restorePrivacy) _privacyScreenEnabled.value = false
        if (restoreVirtual) virtualDisplaySessionActive = false

        teardownScope.launch {
            withContext(NonCancellable) {
                if (shouldCancel) {
                    runCatching { sunshineClient.cancelSession(cancelAddr, cancelHttpsPort) }
                }
                if (restorePrivacy) {
                    if (addr.isNotBlank() && meshTok.isNotBlank()) {
                        runCatching {
                            peerFileClient.setPrivacyScreen(addr, meshTok, false, clientToken = clientTok)
                        }
                    } else if (hostToRestore != null) {
                        runCatching {
                            sshManager.exec(
                                hostToRestore,
                                hostsSnapshot,
                                "brightnessctl -r >/dev/null 2>&1 || true",
                                timeoutMs = 5_000
                            )
                        }
                    }
                }
                if (restoreVirtual && addr.isNotBlank() && meshTok.isNotBlank()) {
                    disableVirtualDisplayWithRetry(
                        address = addr,
                        authToken = meshTok,
                        mode = vdModeToRestore,
                        placement = vdPlacementToRestore,
                        clientToken = clientTok
                    )
                }
            }
        }
    }

    fun restoreRemoteDisplayAndPrivacyIfNeeded() {
        cancelAndRestoreRemoteStateIfNeeded(cancelSunshine = false)
    }

    fun cancelPendingLaunchAndRestoreDisplay() {
        sessionStopped = true
        MoonlightNative.nextGeneration()
        MoonlightNative.interruptAndDisableInput()
        launchJob?.cancel()
        launchJob = null
        clipboardSyncJob?.cancel()
        clipboardSyncJob = null
        unregisterClipListener()
        cancelAndRestoreRemoteStateIfNeeded(cancelSunshine = true)
        videoDecoder.cleanup()
        audioPlayer.cleanup()
        _state.value = StreamConnectionState.Disconnected(null)
    }

    private suspend fun trySilentSameAccountAutoPair(address: String, forceCertSync: Boolean): Boolean {
        val meshTok = currentPeerAuthToken()
        if (meshTok.isBlank() || address.isBlank()) return false
        val keys = currentHostAuthKeys()
        val savedTok = store.getHostClientToken(keys)
        val acct = store.loadAccountSession()
        val clientId = acct.deviceId.ifBlank { android.os.Build.MODEL }
        val deviceName = acct.deviceName.ifBlank { android.os.Build.MODEL }
        val (uid, certPem) = runCatching { sunshineClient.getPublicIdentity() }.getOrDefault("" to "")
        val resp = peerFileClient.trySilentSameAccountAuthorize(
            host = address,
            authToken = meshTok,
            clientId = clientId,
            deviceName = deviceName,
            uniqueId = uid,
            certPem = certPem,
            existingClientToken = savedTok,
            forceCertSync = forceCertSync
        ) ?: return false
        if (!resp.ok) return false
        resp.clientToken?.takeIf { it.isNotBlank() }?.let { tok ->
            store.saveRememberedHostToken(tok, keys)
        }
        if (resp.sunshinePaired) {
            delay(450L)
        }
        return true
    }
    @Volatile private var lastSyncedClipHash: String = ""
    @Volatile private var lastRemoteClipHash: String = ""
    @Volatile private var hasInitializedRemoteClipBaseline: Boolean = false
    @Volatile private var peerClipboardUnavailableUntilMs: Long = 0L
    @Volatile private var clipListenerRegistered: Boolean = false

    private val primaryClipListener = ClipboardManager.OnPrimaryClipChangedListener {
        if (_state.value == StreamConnectionState.Streaming && _clipboardAutoSync.value) {
            scope.launch(Dispatchers.IO) {
                syncLocalClipboardIfChanged()
            }
        }
    }

    private fun currentPeerAuthToken(): String {
        val cfg = store.loadMeshConfig()
        return PeerFileClient.deriveAuthToken(cfg.networkName, cfg.networkSecret)
    }

    private fun currentHostAuthKeys(): List<String> =
        listOfNotNull(currentHost?.id, currentHost?.alias, currentHost?.hostName, currentAddress)
            .filter { it.isNotBlank() }

    private fun currentPeerClientToken(): String =
        store.getHostClientToken(currentHostAuthKeys())

    fun rememberCurrentHostPassword() {
        _showRememberPasswordPrompt.value = false
        hasHandledRememberPrompt = true
        val keys = currentHostAuthKeys()
        val clientTok = store.getHostClientToken(keys)
        val meshTok = currentPeerAuthToken()
        val addr = currentAddress
        if (clientTok.isBlank()) return
        store.saveRememberedHostToken(clientTok, keys)
        if (addr.isNotBlank() && meshTok.isNotBlank()) {
            scope.launch(Dispatchers.IO) {
                peerFileClient.rememberSession(addr, meshTok, clientTok)
            }
        }
    }

    fun dismissRememberPasswordPrompt() {
        _showRememberPasswordPrompt.value = false
        hasHandledRememberPrompt = true
    }

    val hasSshHost: Boolean get() = currentHost != null
    val isRemoteMacOS: Boolean
        get() {
            val notes = (currentHost?.notes ?: "").lowercase()
            val alias = (currentHost?.alias ?: "").lowercase()
            return notes.contains("mac") || notes.contains("darwin") || alias.contains("mac")
        }
    val canTogglePrivacy: Boolean
        get() = (currentAddress.isNotBlank() && currentPeerAuthToken().isNotBlank()) || currentHost != null
    val canSyncClipboard: Boolean
        get() = (currentAddress.isNotBlank() && currentPeerAuthToken().isNotBlank()) || currentHost != null

    fun getPointerSensitivity(): Float = store.getPointerSensitivity()
    fun setPointerSensitivity(value: Float) = store.setPointerSensitivity(value)
    fun getScrollSensitivity(): Float = store.getScrollSensitivity()
    fun setScrollSensitivity(value: Float) = store.setScrollSensitivity(value)

    fun dismissBitrateCapNotice() {
        _bitrateCapNotice.value = null
        _pendingFullBitrateKbps.value = null
    }

    fun dismissPrivacyStatus() {
        _privacyStatus.value = null
    }

    fun overrideWithOriginalBitrate() {
        val full = _pendingFullBitrateKbps.value ?: return
        if (currentAddress.isBlank()) return
        _bitrateCapNotice.value = null
        _pendingFullBitrateKbps.value = null
        start(
            host = currentHost,
            hosts = allHosts,
            address = currentAddress,
            httpPort = currentHttpPort,
            width = _targetWidth.value,
            height = _targetHeight.value,
            fps = _targetFps.value,
            bitrateOverrideKbps = full,
            enableVirtualDisplay = currentEnableVirtualDisplay,
            vdMode = currentVdMode,
            vdPlacement = currentVdPlacement,
            isInternalRestart = true
        )
    }

    fun setClipboardAutoSync(enabled: Boolean) {
        _clipboardAutoSync.value = enabled
        store.setClipboardAutoSync(enabled)
        updateClipboardAutoSyncLoop()
    }

    fun onAppWindowFocusGained() {
        if (_state.value == StreamConnectionState.Streaming && _clipboardAutoSync.value && canSyncClipboard) {
            scope.launch(Dispatchers.IO) {
                syncLocalClipboardIfChanged()
            }
        }
    }

    fun attachSurface(surface: Surface?) {
        videoDecoder.attachSurface(surface)
    }

    fun setTouchpadMode(enabled: Boolean) {
        _touchpadMode.value = enabled
        store.setTouchpadMode(enabled)
    }

    fun setAudioMuted(muted: Boolean) {
        _audioMuted.value = muted
        audioPlayer.setMuted(muted)
    }

    @Volatile private var virtualDisplaySessionActive: Boolean = false
    private val virtualDisplayRequested = AtomicBoolean(false)
    private val privacyScreenRequested = AtomicBoolean(false)
    @Volatile private var virtualDisplayMode: String = "isolated"
    @Volatile private var virtualDisplayPlacement: String = "right"
    @Volatile private var currentEnableVirtualDisplay: Boolean = false
    @Volatile private var currentVdMode: String = "extend"
    @Volatile private var currentVdPlacement: String = "right"
    @Volatile private var sessionStopped: Boolean = false

    fun start(
        host: SSHHost?,
        hosts: List<SSHHost>,
        address: String,
        httpPort: Int,
        width: Int = store.getStreamResolution().width,
        height: Int = store.getStreamResolution().height,
        fps: Int = store.getStreamRefreshRate().fps,
        bitrateOverrideKbps: Int? = null,
        enableVirtualDisplay: Boolean = false,
        vdMode: String = "extend",
        vdPlacement: String = "right",
        isInternalRestart: Boolean = false
    ) {
        val prevAddr = currentAddress
        val prevVdMode = virtualDisplayMode
        val prevVdPlacement = virtualDisplayPlacement
        val prevPeerTok = currentPeerAuthToken()
        val prevClientTok = currentPeerClientToken()

        sessionStopped = false
        launchJob?.cancel()
        val gen = MoonlightNative.nextGeneration()
        MoonlightNative.interruptAndDisableInput()

        if (!isInternalRestart) {
            val hadVirtual = virtualDisplaySessionActive || virtualDisplayRequested.getAndSet(false)
            if (hadVirtual && (!enableVirtualDisplay || prevAddr != address)) {
                virtualDisplaySessionActive = false
                if (prevAddr.isNotBlank() && prevPeerTok.isNotBlank()) {
                    teardownVirtualDisplayDetached(
                        address = prevAddr,
                        authToken = prevPeerTok,
                        mode = prevVdMode,
                        placement = prevVdPlacement,
                        clientToken = prevClientTok
                    )
                }
            } else if (hadVirtual && enableVirtualDisplay && prevAddr == address) {
                virtualDisplaySessionActive = true
                virtualDisplayRequested.set(true)
            } else {
                virtualDisplaySessionActive = false
            }
        }

        currentHost = host
        allHosts = hosts
        currentAddress = address
        currentHttpPort = httpPort
        _targetWidth.value = width
        _targetHeight.value = height
        _targetFps.value = fps
        currentEnableVirtualDisplay = enableVirtualDisplay
        currentVdMode = vdMode
        currentVdPlacement = vdPlacement
        virtualDisplayMode = vdMode
        virtualDisplayPlacement = vdPlacement
        _streamTitle.value = if (enableVirtualDisplay && vdMode == "extend") {
            "${host?.alias ?: address} · ${AppLocalization.t("无线副屏", "Side Display")}"
        } else {
            host?.alias ?: address
        }

        if (!enableVirtualDisplay) {
            StreamResolutionPreset.fromDimensions(width, height)?.let { store.setStreamResolution(it) }
            store.setStreamRefreshRate(StreamRefreshRate.fromFps(fps))
        }

        val baseBitrateKbps = StreamQualityMath.recommendedBitrateKbps(width, height, fps)
        var bitrateKbps = bitrateOverrideKbps ?: baseBitrateKbps
        var capNotice: String? = null
        if (bitrateOverrideKbps == null && (address.startsWith("10.99.") || address.startsWith("10.100."))) {
            val peer = MeshRuntimeController.snapshot.value.peers.firstOrNull {
                it.virtualIpv4.equals(address, ignoreCase = true) ||
                    (host?.alias?.isNotBlank() == true && it.hostname.equals(host.alias, ignoreCase = true))
            }
            if (peer != null) {
                val lat = peer.latencyMs
                val lossPct = if (peer.lossRate <= 1.0f) peer.lossRate * 100.0 else peer.lossRate.toDouble()
                if (!peer.isDirect) {
                    val cap = if (peer.isTcpRelay) 5_000 else 8_000
                    if (bitrateKbps > cap) {
                        bitrateKbps = cap
                        capNotice = if (peer.isTcpRelay) {
                            AppLocalization.t("TCP Relay · 已自动适配 5 Mbps 防卡顿", "TCP Relay · Adapted to 5 Mbps")
                        } else {
                            AppLocalization.t("UDP Relay · 已自动适配 8 Mbps 防卡顿", "UDP Relay · Adapted to 8 Mbps")
                        }
                    }
                } else if (lossPct >= 5.0 || lat >= 80.0) {
                    if (bitrateKbps > 8_000) {
                        bitrateKbps = 8_000
                        capNotice = AppLocalization.t(
                            "网络波动 (RTT ${lat.toInt()}ms) · 已自动适配 8 Mbps",
                            "High RTT (${lat.toInt()}ms) · Adapted to 8 Mbps"
                        )
                    }
                } else if (lat >= 22.0 && bitrateKbps > 12_000) {
                    bitrateKbps = 12_000
                    capNotice = AppLocalization.t(
                        "WAN P2P (RTT ${lat.toInt()}ms) · 已自动适配 12 Mbps",
                        "WAN P2P (${lat.toInt()}ms) · Adapted to 12 Mbps"
                    )
                }
            }
        }
        _bitrateCapNotice.value = capNotice
        _pendingFullBitrateKbps.value = if (capNotice != null) baseBitrateKbps else null

        _state.value = StreamConnectionState.Connecting("Negotiating with $address:$httpPort…")
        if (host != null && host.user.isNotBlank() && _remoteDisplays.value.isEmpty()) {
            loadRemoteDisplays()
        }

        launchJob = scope.launch(Dispatchers.IO) {
            var issuedVirtualDisplayEnable = false
            var vdPeerTok = ""
            var vdClientTok = ""
            try {
                MoonlightNative.stopConnectionBlocking()
                if (!isActive || !MoonlightNative.isCurrent(gen)) return@launch

                if (enableVirtualDisplay) {
                    val peerTok = currentPeerAuthToken()
                    val clientTok = store.getHostClientToken(currentHostAuthKeys())
                    if (peerTok.isNotBlank() && address.isNotBlank()) {
                        _state.value = StreamConnectionState.Connecting(
                            AppLocalization.t("正在远端创建无线扩展副屏…", "Creating wireless secondary display…")
                        )
                        vdPeerTok = peerTok
                        vdClientTok = clientTok
                        virtualDisplayRequested.set(true)
                        issuedVirtualDisplayEnable = true
                        val vd = peerFileClient.setVirtualDisplay(
                            host = address,
                            authToken = peerTok,
                            enabled = true,
                            width = width,
                            height = height,
                            fps = fps,
                            hiDPI = true,
                            mode = vdMode,
                            placement = vdPlacement,
                            clientToken = clientTok
                        )
                        if (!isActive || !MoonlightNative.isCurrent(gen)) {
                            if (sessionStopped || !currentEnableVirtualDisplay || currentAddress != address) {
                                virtualDisplaySessionActive = false
                                virtualDisplayRequested.set(false)
                                teardownVirtualDisplayDetached(
                                    address = address,
                                    authToken = peerTok,
                                    mode = vdMode,
                                    placement = vdPlacement,
                                    clientToken = clientTok
                                )
                            } else if (vd.virtualDisplayActive) {
                                virtualDisplaySessionActive = true
                            }
                            return@launch
                        }
                        if (vd.virtualDisplayActive) {
                            virtualDisplaySessionActive = true
                            delay(1_100L)
                            if (!isActive || !MoonlightNative.isCurrent(gen)) {
                                if (sessionStopped || !currentEnableVirtualDisplay || currentAddress != address) {
                                    restoreRemoteDisplayAndPrivacyIfNeeded()
                                }
                                return@launch
                            }
                        } else {
                            virtualDisplayRequested.set(false)
                            virtualDisplaySessionActive = false
                            val errMsg = vd.message.ifBlank {
                                AppLocalization.t("远端未能开启无线扩展副屏", "Remote host could not enable secondary display")
                            }
                            if (vdMode == "extend") {
                                _state.value = StreamConnectionState.Disconnected(errMsg)
                                return@launch
                            }
                        }
                    }
                    if (!isActive || !MoonlightNative.isCurrent(gen)) {
                        if (sessionStopped || !currentEnableVirtualDisplay || currentAddress != address) {
                            restoreRemoteDisplayAndPrivacyIfNeeded()
                        }
                        return@launch
                    }
                }

                // Issue 7: If remote Sunshine does not yet recognize our mTLS cert and host allows
                // same-account auto-trust (`auth_required == false`), silently auto-pair before launch.
                val preflightInfo = runCatching { sunshineClient.fetchServerInfo(address, httpPort) }.getOrNull()
                if (preflightInfo != null && !preflightInfo.pairStatus) {
                    trySilentSameAccountAutoPair(address, forceCertSync = true)
                    if (!isActive || !MoonlightNative.isCurrent(gen)) {
                        if (sessionStopped || !currentEnableVirtualDisplay || currentAddress != address) {
                            restoreRemoteDisplayAndPrivacyIfNeeded()
                        }
                        return@launch
                    }
                }

                val guessedHttpsPort = preflightInfo?.httpsPort ?: (httpPort - 5).coerceAtLeast(1)
                pendingCancelTarget.set(address to guessedHttpsPort)

                val launched = try {
                    sunshineClient.launchStream(
                        address = address,
                        httpPort = httpPort,
                        width = width,
                        height = height,
                        fps = fps
                    )
                } catch (launchErr: Throwable) {
                    if (launchErr is CancellationException) throw launchErr
                    val msg = launchErr.message.orEmpty()
                    val looksUnpaired = launchErr is javax.net.ssl.SSLException ||
                        msg.contains("401", ignoreCase = true) ||
                        msg.contains("Unauthorized", ignoreCase = true) ||
                        msg.contains("pair", ignoreCase = true) ||
                        msg.contains("certificate", ignoreCase = true)
                    if (looksUnpaired && trySilentSameAccountAutoPair(address, forceCertSync = true)) {
                        if (!isActive || !MoonlightNative.isCurrent(gen)) {
                            if (sessionStopped || !currentEnableVirtualDisplay || currentAddress != address) {
                                restoreRemoteDisplayAndPrivacyIfNeeded()
                            }
                            return@launch
                        }
                        sunshineClient.launchStream(
                            address = address,
                            httpPort = httpPort,
                            width = width,
                            height = height,
                            fps = fps
                        )
                    } else {
                        throw launchErr
                    }
                }
                if (!isActive || !MoonlightNative.isCurrent(gen)) {
                    pendingCancelTarget.set(null)
                    activeLaunch = null
                    if (sessionStopped || !currentEnableVirtualDisplay || currentAddress != address) {
                        val restorePrivacy = _privacyScreenEnabled.value || privacyScreenRequested.getAndSet(false)
                        val restoreVirtual = virtualDisplaySessionActive || virtualDisplayRequested.getAndSet(false)
                        if (restorePrivacy) _privacyScreenEnabled.value = false
                        if (restoreVirtual) virtualDisplaySessionActive = false
                        val peerTok = vdPeerTok.ifBlank { currentPeerAuthToken() }
                        val clientTok = vdClientTok.ifBlank { currentPeerClientToken() }
                        val hostToRestore = if (restorePrivacy) currentHost else null
                        val hostsSnapshot = allHosts
                        teardownScope.launch {
                            withContext(NonCancellable) {
                                runCatching { sunshineClient.cancelSession(launched.address, launched.httpsPort) }
                                if (restorePrivacy) {
                                    if (address.isNotBlank() && peerTok.isNotBlank()) {
                                        runCatching { peerFileClient.setPrivacyScreen(address, peerTok, false, clientToken = clientTok) }
                                    } else if (hostToRestore != null) {
                                        runCatching { sshManager.exec(hostToRestore, hostsSnapshot, "brightnessctl -r >/dev/null 2>&1 || true", timeoutMs = 5_000) }
                                    }
                                }
                                if (restoreVirtual && address.isNotBlank() && peerTok.isNotBlank()) {
                                    disableVirtualDisplayWithRetry(address, peerTok, vdMode, vdPlacement, clientTok)
                                }
                            }
                        }
                    } else {
                        cancelSessionDetached(launched.address, launched.httpsPort)
                    }
                    return@launch
                }
                activeLaunch = launched
                pendingCancelTarget.set(launched.address to launched.httpsPort)
                _streamTitle.value = "${host?.alias ?: address} · ${launched.appTitle}"
                _state.value = StreamConnectionState.Connecting("Starting ${width}×${height} @ ${fps}Hz…")

                val rc = MoonlightNative.startConnectionBlocking(
                    generation = gen,
                    listener = this@StreamSession,
                    address = launched.address,
                    appVersion = launched.appVersion,
                    gfeVersion = launched.gfeVersion,
                    rtspUrl = launched.rtspSessionUrl,
                    serverCodecModeSupport = launched.serverCodecModeSupport,
                    width = width,
                    height = height,
                    fps = fps,
                    bitrateKbps = bitrateKbps,
                    rikey = launched.rikey,
                    rikeyId = launched.rikeyId,
                    enableHevc = true
                )
                if (rc == null) {
                    if (sessionStopped || !currentEnableVirtualDisplay || currentAddress != address) {
                        cancelAndRestoreRemoteStateIfNeeded(cancelSunshine = true)
                    } else {
                        cancelActiveSessionIfNeeded()
                    }
                    return@launch
                }

                if (rc != 0) {
                    cancelAndRestoreRemoteStateIfNeeded(cancelSunshine = true)
                    if (MoonlightNative.isCurrent(gen)) {
                        _state.value = StreamConnectionState.Disconnected("LiStartConnection failed ($rc)")
                    }
                }
            } catch (t: Throwable) {
                if (t is CancellationException) {
                    if (sessionStopped || !currentEnableVirtualDisplay || currentAddress != address) {
                        cancelAndRestoreRemoteStateIfNeeded(cancelSunshine = true)
                        if (issuedVirtualDisplayEnable && vdPeerTok.isNotBlank() && address.isNotBlank()) {
                            teardownVirtualDisplayDetached(
                                address = address,
                                authToken = vdPeerTok,
                                mode = vdMode,
                                placement = vdPlacement,
                                clientToken = vdClientTok
                            )
                        }
                    } else {
                        cancelActiveSessionIfNeeded()
                    }
                } else {
                    cancelAndRestoreRemoteStateIfNeeded(cancelSunshine = true)
                    if (MoonlightNative.isCurrent(gen)) {
                        _state.value = StreamConnectionState.Disconnected(t.message ?: "Connection failed")
                    }
                }
            }
        }
    }

    fun switchResolution(preset: StreamResolutionPreset) {
        if (preset.width == _targetWidth.value && preset.height == _targetHeight.value) return
        if (currentAddress.isBlank()) return
        start(
            host = currentHost,
            hosts = allHosts,
            address = currentAddress,
            httpPort = currentHttpPort,
            width = preset.width,
            height = preset.height,
            fps = _targetFps.value,
            enableVirtualDisplay = currentEnableVirtualDisplay,
            vdMode = currentVdMode,
            vdPlacement = currentVdPlacement,
            isInternalRestart = true
        )
    }

    fun switchRefreshRate(rate: StreamRefreshRate) {
        if (rate.fps == _targetFps.value) return
        if (currentAddress.isBlank()) return
        start(
            host = currentHost,
            hosts = allHosts,
            address = currentAddress,
            httpPort = currentHttpPort,
            width = _targetWidth.value,
            height = _targetHeight.value,
            fps = rate.fps,
            enableVirtualDisplay = currentEnableVirtualDisplay,
            vdMode = currentVdMode,
            vdPlacement = currentVdPlacement,
            isInternalRestart = true
        )
    }

    fun loadRemoteDisplays() {
        val host = currentHost ?: return
        scope.launch(Dispatchers.IO) {
            val script = """
                python3 - <<'PY'
                import json, os, re, subprocess
                from pathlib import Path

                sysname = os.uname().sysname
                selected = ""
                if sysname == "Darwin":
                    conf = Path.home() / "Library/Application Support/NodeDeck/host/host.conf"
                    if conf.exists():
                        m = re.search(r"^\s*output_name\s*=\s*(.+)$", conf.read_text(errors="ignore"), re.M)
                        if m: selected = m.group(1).strip()
                    log_path = Path.home() / "Library/Logs/nodedeck-host.log"
                    displays = []
                    if log_path.exists():
                        txt = log_path.read_text(errors="ignore")
                        marker = "Currently available display devices:"
                        idx = txt.rfind(marker)
                        if idx >= 0:
                            chunk = txt[idx + len(marker):]
                            s = chunk.find("[")
                            if s >= 0:
                                depth, end = 0, -1
                                for i, ch in enumerate(chunk[s:]):
                                    if ch == "[": depth += 1
                                    elif ch == "]":
                                        depth -= 1
                                        if depth == 0:
                                            end = s + i + 1
                                            break
                                if end > s:
                                    arr = json.loads(chunk[s:end])
                                    for item in arr:
                                        name = str(item.get("display_name") or item.get("friendly_name") or "")
                                        info = item.get("info") or {}
                                        res = info.get("resolution") or {}
                                        w, h = res.get("width", 0), res.get("height", 0)
                                        prim = bool(info.get("primary"))
                                        displays.append((name, f"Display {name}", f"{w}x{h}" if w and h else "", prim))
                    for d_id, lbl, res_s, prim in displays:
                        sel = (selected == d_id) or (not selected and prim)
                        print(f"DISP|{d_id}|{lbl}|{res_s}|{1 if prim else 0}|{1 if sel else 0}")
                else:
                    for cpath in (Path.home() / ".config/nodedeck/host/host.conf", Path.home() / ".config/sunshine/sunshine.conf"):
                        if cpath.exists():
                            m = re.search(r"^\s*output_name\s*=\s*(.+)$", cpath.read_text(errors="ignore"), re.M)
                            if m:
                                selected = m.group(1).strip()
                                break
                    lines = []
                    for cand_disp in (os.environ.get("DISPLAY", ""), ":0", ":99", ":1"):
                        if not cand_disp:
                            continue
                        env = os.environ.copy()
                        env["DISPLAY"] = cand_disp
                        out = subprocess.run(["xrandr", "--listmonitors"], env=env, capture_output=True, text=True).stdout
                        found = [ln.strip() for ln in out.splitlines() if ":" in ln and not ln.startswith("Monitors:")]
                        if found:
                            lines = found
                            break
                    for idx, ln in enumerate(lines):
                        parts = ln.split()
                        if len(parts) >= 4:
                            d_id = parts[-1]
                            prim = "*" in parts[1]
                            geom = re.sub(r"/\d+", "", parts[2]).split("+")[0]
                            sel = (selected == d_id) or (selected == str(idx)) or (not selected and prim)
                            print(f"DISP|{d_id}|{d_id}|{geom}|{1 if prim else 0}|{1 if sel else 0}")
                PY
            """.trimIndent()

            val res = runCatching { sshManager.exec(host, allHosts, "/bin/sh -s", stdinText = script, timeoutMs = 8_000) }.getOrNull()
            if (res != null && res.exitCode == 0) {
                val parsed = res.stdout.lines()
                    .filter { it.startsWith("DISP|") }
                    .mapNotNull { line ->
                        val p = line.split("|")
                        if (p.size >= 6) {
                            RemoteDisplayInfo(
                                id = p[1],
                                label = p[2],
                                resolution = p[3],
                                isPrimary = p[4] == "1",
                                isSelected = p[5] == "1"
                            )
                        } else null
                    }
                _remoteDisplays.value = parsed
            }
        }
    }

    fun switchRemoteDisplay(display: RemoteDisplayInfo) {
        val host = currentHost ?: return
        if (_switchingDisplay.value) return
        _switchingDisplay.value = true
        _displayStatus.value = "Switching to ${display.label}…"
        _state.value = StreamConnectionState.Connecting("Switching to ${display.label}…")

        // Gracefully tear down active Moonlight session BEFORE restarting remote host
        // so killing nodedeck-host never flashes a false "Stream Disconnected" dialog.
        launchJob?.cancel()
        launchJob = null
        val switchGen = MoonlightNative.nextGeneration()
        MoonlightNative.interruptAndDisableInput()

        scope.launch(Dispatchers.IO) {
            try {
                MoonlightNative.stopConnectionBlocking()
                cancelActiveSessionIfNeeded()
                videoDecoder.cleanup()
                audioPlayer.cleanup()

                val safeId = display.id.replace("'", "").replace("\"", "").replace("\n", "")
                val script = """
                    python3 - <<'PY'
                    import http.client, os, re, subprocess, time
                    from pathlib import Path

                    target = "$safeId"
                    sysname = os.uname().sysname
                    if sysname == "Darwin":
                        conf = Path.home() / "Library/Application Support/NodeDeck/host/host.conf"
                    else:
                        c1 = Path.home() / ".config/nodedeck/host/host.conf"
                        c2 = Path.home() / ".config/sunshine/sunshine.conf"
                        conf = c1 if c1.exists() else c2

                    if not conf.exists():
                        raise SystemExit("Host config not found")

                    txt = conf.read_text(encoding="utf-8", errors="ignore")
                    port_m = re.search(r"^\s*port\s*=\s*(\d+)", txt, re.M)
                    port = int(port_m.group(1)) if port_m else 47989

                    if re.search(r"^\s*output_name\s*=", txt, re.M):
                        txt = re.sub(r"^\s*output_name\s*=.*$", f"output_name = {target}", txt, flags=re.M)
                    else:
                        if txt and not txt.endswith("\n"):
                            txt += "\n"
                        txt += f"output_name = {target}\n"
                    conf.write_text(txt, encoding="utf-8")

                    def get_pids():
                        r = subprocess.run(["pgrep", "-x", "nodedeck-host"], capture_output=True, text=True)
                        return {p.strip() for p in r.stdout.splitlines() if p.strip()}

                    def probe_local_serverinfo(p):
                        # Direct http.client bypasses macOS/Linux system HTTP proxies completely
                        conn = None
                        try:
                            conn = http.client.HTTPConnection("127.0.0.1", p, timeout=1.0)
                            conn.request("GET", "/serverinfo")
                            resp = conn.getresponse()
                            resp.read()
                            return resp.status == 200
                        except Exception:
                            return False
                        finally:
                            if conn is not None:
                                try:
                                    conn.close()
                                except Exception:
                                    pass

                    if sysname == "Darwin":
                        old_pids = get_pids()
                        # NodeDeck.app supervises nodedeck-host and automatically respawns it with intact TCC permissions
                        subprocess.run(["pkill", "-x", "nodedeck-host"], check=False)

                        # Wait until a NEW nodedeck-host PID is running and direct /serverinfo returns 200
                        deadline = time.time() + 10.0
                        ready = False
                        while time.time() < deadline:
                            cur_pids = get_pids()
                            if cur_pids and not cur_pids.issubset(old_pids):
                                if probe_local_serverinfo(port):
                                    ready = True
                                    break
                            time.sleep(0.2)
                        if not ready:
                            raise SystemExit("Timed out waiting for Mac nodedeck-host to restart")
                    else:
                        for svc in ("nodedeck-host", "foundation-sunshine", "sunshine"):
                            r = subprocess.run(["systemctl", "--user", "is-active", "--quiet", svc])
                            if r.returncode == 0:
                                subprocess.run(["systemctl", "--user", "restart", svc], check=False)
                                break
                        time.sleep(0.4)
                        deadline = time.time() + 10.0
                        while time.time() < deadline:
                            if probe_local_serverinfo(port):
                                break
                            time.sleep(0.2)
                    print("SWITCH_OK")
                    PY
                """.trimIndent()
                val res = sshManager.exec(host, allHosts, "/bin/sh -s", stdinText = script, timeoutMs = 20_000)
                if (!MoonlightNative.isCurrent(switchGen)) {
                    _switchingDisplay.value = false
                    _displayStatus.value = null
                    return@launch
                }
                if (res.exitCode == 0 && res.stdout.contains("SWITCH_OK")) {
                    _remoteDisplays.value = _remoteDisplays.value.map {
                        it.copy(isSelected = it.id == display.id)
                    }
                    _displayStatus.value = "Switched to ${display.label}, reconnecting…"
                    _state.value = StreamConnectionState.Connecting("Connecting to ${display.label}…")

                    // Extra readiness probe over mesh before launching Moonlight handshake
                    repeat(6) { attempt ->
                        val ok = runCatching {
                            sunshineClient.fetchServerInfo(currentAddress, currentHttpPort)
                        }.isSuccess
                        if (ok) return@repeat
                        if (attempt < 5) delay(400L)
                    }

                    _displayStatus.value = null
                    _switchingDisplay.value = false
                    start(
                        host = currentHost,
                        hosts = allHosts,
                        address = currentAddress,
                        httpPort = currentHttpPort,
                        width = _targetWidth.value,
                        height = _targetHeight.value,
                        fps = _targetFps.value
                    )
                } else {
                    val err = res.stderr.trim().ifBlank { "Display switch failed" }
                    _displayStatus.value = err
                    _switchingDisplay.value = false
                    _state.value = StreamConnectionState.Disconnected(err)
                }
            } catch (t: Throwable) {
                val err = t.message ?: "Display switch failed"
                _displayStatus.value = err
                _switchingDisplay.value = false
                _state.value = StreamConnectionState.Disconnected(err)
            }
        }
    }

    fun togglePrivacyScreen() {
        val next = !_privacyScreenEnabled.value
        val addr = currentAddress
        val token = currentPeerAuthToken()
        val clientTok = currentPeerClientToken()
        val host = currentHost
        val hostsSnapshot = allHosts
        scope.launch(Dispatchers.IO) {
            var peerError: String? = null
            var issuedPeerEnable = false
            var issuedSshEnable = false
            try {
                if (addr.isNotBlank() && token.isNotBlank()) {
                    if (next) {
                        privacyScreenRequested.set(true)
                        issuedPeerEnable = true
                    }
                    val res = runCatching {
                        peerFileClient.setPrivacyScreen(addr, token, next, clientToken = clientTok)
                    }
                    if (next && (!isActive || sessionStopped || _state.value is StreamConnectionState.Disconnected)) {
                        _privacyScreenEnabled.value = false
                        privacyScreenRequested.set(false)
                        teardownPrivacyDetached(addr, token, clientTok, null, hostsSnapshot)
                        return@launch
                    }
                    res.onSuccess { st ->
                        _privacyScreenEnabled.value = st.privacyActive
                        if (!st.privacyActive) {
                            privacyScreenRequested.set(false)
                        }
                        _privacyStatus.value = st.message.ifBlank {
                            if (st.privacyActive) AppLocalization.t("隐私屏已开启", "Privacy Screen On")
                            else AppLocalization.t("隐私屏已关闭", "Privacy Screen Off")
                        }
                        return@launch
                    }.onFailure { err ->
                        if (err is CancellationException) throw err
                        peerError = err.message
                    }
                }
                if (host != null && host.user.isNotBlank()) {
                    if (next) {
                        privacyScreenRequested.set(true)
                        issuedSshEnable = true
                    }
                    val cmd = if (next) {
                        "if command -v brightnessctl >/dev/null 2>&1; then brightnessctl -s >/dev/null 2>&1 && brightnessctl set 0 >/dev/null 2>&1; else exit 2; fi"
                    } else {
                        "if command -v brightnessctl >/dev/null 2>&1; then brightnessctl -r >/dev/null 2>&1; else exit 2; fi"
                    }
                    val res = runCatching { sshManager.exec(host, hostsSnapshot, cmd, timeoutMs = 6_000) }
                        .onFailure { err -> if (err is CancellationException) throw err }
                        .getOrNull()
                    if (next && (!isActive || sessionStopped || _state.value is StreamConnectionState.Disconnected)) {
                        _privacyScreenEnabled.value = false
                        privacyScreenRequested.set(false)
                        teardownPrivacyDetached("", "", "", host, hostsSnapshot)
                        return@launch
                    }
                    if (res != null && res.exitCode == 0) {
                        _privacyScreenEnabled.value = next
                        if (!next) {
                            privacyScreenRequested.set(false)
                        }
                        _privacyStatus.value = if (next) AppLocalization.t("隐私屏已开启（SSH 背光）", "Privacy Screen On (SSH)")
                        else AppLocalization.t("隐私屏已关闭", "Privacy Screen Off")
                        return@launch
                    }
                }
                if (!next && !_privacyScreenEnabled.value) {
                    privacyScreenRequested.set(false)
                }
                _privacyStatus.value = peerError?.takeIf { it.isNotBlank() }
                    ?: AppLocalization.t("远端暂不支持隐私屏控制或通道未就绪", "Remote host privacy screen unavailable")
            } catch (ce: CancellationException) {
                if (next && (issuedPeerEnable || issuedSshEnable)) {
                    _privacyScreenEnabled.value = false
                    privacyScreenRequested.set(false)
                    teardownPrivacyDetached(
                        address = if (issuedPeerEnable) addr else "",
                        authToken = if (issuedPeerEnable) token else "",
                        clientToken = clientTok,
                        hostToRestore = if (issuedSshEnable) host else null,
                        hostsSnapshot = hostsSnapshot
                    )
                }
                throw ce
            }
        }
    }

    private fun shouldTryPeerClipboard(): Boolean =
        currentAddress.isNotBlank() &&
            currentPeerAuthToken().isNotBlank() &&
            System.currentTimeMillis() >= peerClipboardUnavailableUntilMs

    private suspend fun readLocalClipboardText(): String = withContext(Dispatchers.Main) {
        runCatching {
            val cm = context.getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
            cm.primaryClip?.getItemAt(0)?.coerceToText(context)?.toString().orEmpty()
        }.getOrDefault("")
    }

    private suspend fun writeLocalClipboardText(text: String) = withContext(Dispatchers.Main) {
        runCatching {
            val cm = context.getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
            cm.setPrimaryClip(ClipData.newPlainText("NodeDeck", text))
        }
    }

    private suspend fun pushClipboardText(text: String): String {
        val token = currentPeerAuthToken()
        val clientTok = currentPeerClientToken()
        if (shouldTryPeerClipboard() && token.isNotBlank()) {
            val peerResult = runCatching {
                peerFileClient.setClipboard(currentAddress, token, text, clientToken = clientTok)
            }
            if (peerResult.isSuccess) {
                return peerResult.getOrThrow()
            }
            peerClipboardUnavailableUntilMs = System.currentTimeMillis() + 30_000L
            if (currentHost == null) {
                throw peerResult.exceptionOrNull() ?: IllegalStateException("Peer clipboard push failed")
            }
        }
        val host = currentHost ?: throw IllegalStateException("No clipboard transport available")
        clipboardSyncManager.pushText(text, host, allHosts)
        return PeerFileClient.clipboardHash(text)
    }

    private suspend fun pullClipboardText(sinceHash: String?): PeerClipboardSnapshot {
        val token = currentPeerAuthToken()
        val clientTok = currentPeerClientToken()
        if (shouldTryPeerClipboard() && token.isNotBlank()) {
            val peerResult = runCatching {
                peerFileClient.getClipboard(currentAddress, token, sinceHash = sinceHash, clientToken = clientTok)
            }
            if (peerResult.isSuccess) {
                return peerResult.getOrThrow()
            }
            peerClipboardUnavailableUntilMs = System.currentTimeMillis() + 30_000L
            if (currentHost == null) {
                throw peerResult.exceptionOrNull() ?: IllegalStateException("Peer clipboard pull failed")
            }
        }
        val host = currentHost ?: throw IllegalStateException("No clipboard transport available")
        val remoteText = clipboardSyncManager.pullText(host, allHosts)
        if (remoteText.isEmpty()) {
            return PeerClipboardSnapshot(changed = false, text = "", hash = "", empty = true)
        }
        val hash = PeerFileClient.clipboardHash(remoteText)
        if (!sinceHash.isNullOrBlank() && sinceHash == hash) {
            return PeerClipboardSnapshot(changed = false, text = null, hash = hash, empty = false)
        }
        return PeerClipboardSnapshot(changed = true, text = remoteText, hash = hash, empty = false)
    }

    private suspend fun syncLocalClipboardIfChanged() {
        if (!_clipboardAutoSync.value || !canSyncClipboard) return
        if (!clipboardSyncInFlight.compareAndSet(false, true)) return
        try {
            val text = readLocalClipboardText()
            if (text.isEmpty() || text.toByteArray(Charsets.UTF_8).size > PeerFileClient.MAX_CLIPBOARD_BYTES) {
                return
            }
            val hash = PeerFileClient.clipboardHash(text)
            if (hash == lastSyncedClipHash) return
            val remoteHash = runCatching { pushClipboardText(text) }.getOrNull() ?: return
            lastSyncedClipHash = hash
            lastRemoteClipHash = remoteHash.ifBlank { hash }
            hasInitializedRemoteClipBaseline = true
            val lang = AppLocalization.language.value
            _clipboardStatus.value = AppLocalization.t(
                "已无感同步到远端 (${text.length} 字)",
                "Synced to host (${text.length} chars)",
                lang
            )
        } finally {
            clipboardSyncInFlight.set(false)
        }
    }

    private suspend fun syncRemoteClipboardIfChanged() {
        if (!_clipboardAutoSync.value || !canSyncClipboard) return
        if (!clipboardSyncInFlight.compareAndSet(false, true)) return
        try {
            val since = if (hasInitializedRemoteClipBaseline && lastRemoteClipHash.isNotBlank()) {
                lastRemoteClipHash
            } else {
                null
            }
            val snap = runCatching { pullClipboardText(since) }.getOrNull() ?: return
            if (snap.empty) {
                hasInitializedRemoteClipBaseline = true
                lastRemoteClipHash = ""
                return
            }
            if (!hasInitializedRemoteClipBaseline) {
                hasInitializedRemoteClipBaseline = true
                lastRemoteClipHash = snap.hash
                return
            }
            if (!snap.changed) {
                if (snap.hash.isNotBlank()) lastRemoteClipHash = snap.hash
                return
            }
            val remoteText = snap.text.orEmpty()
            if (remoteText.isEmpty() || remoteText.toByteArray(Charsets.UTF_8).size > PeerFileClient.MAX_CLIPBOARD_BYTES) {
                return
            }
            val hash = snap.hash.ifBlank { PeerFileClient.clipboardHash(remoteText) }
            if (hash == lastRemoteClipHash || hash == lastSyncedClipHash) {
                lastRemoteClipHash = hash
                return
            }
            lastSyncedClipHash = hash
            lastRemoteClipHash = hash
            writeLocalClipboardText(remoteText)
            val lang = AppLocalization.language.value
            _clipboardStatus.value = AppLocalization.t(
                "已无感同步到本机 (${remoteText.length} 字)",
                "Synced to device (${remoteText.length} chars)",
                lang
            )
        } finally {
            clipboardSyncInFlight.set(false)
        }
    }

    private fun registerClipListenerIfNeeded() {
        if (clipListenerRegistered || sessionStopped) return
        scope.launch(Dispatchers.Main) {
            if (!clipListenerRegistered && !sessionStopped && isActive) {
                runCatching {
                    val cm = context.getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
                    cm.addPrimaryClipChangedListener(primaryClipListener)
                    clipListenerRegistered = true
                }
            }
        }
    }

    private fun unregisterClipListener() {
        if (!clipListenerRegistered) return
        clipListenerRegistered = false
        val unregisterAction = {
            runCatching {
                val cm = context.getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
                cm.removePrimaryClipChangedListener(primaryClipListener)
            }
        }
        if (Looper.myLooper() == Looper.getMainLooper()) {
            unregisterAction()
        } else {
            Handler(Looper.getMainLooper()).post { unregisterAction() }
        }
    }

    private fun updateClipboardAutoSyncLoop() {
        clipboardSyncJob?.cancel()
        clipboardSyncJob = null
        hasInitializedRemoteClipBaseline = false
        lastRemoteClipHash = ""
        lastSyncedClipHash = ""
        peerClipboardUnavailableUntilMs = 0L

        if (!_clipboardAutoSync.value || !canSyncClipboard || _state.value != StreamConnectionState.Streaming) {
            unregisterClipListener()
            if (!_clipboardAutoSync.value) {
                _clipboardStatus.value = null
            }
            return
        }

        val lang = AppLocalization.language.value
        _clipboardStatus.value = AppLocalization.t("已开启 · 双向无感同步", "Active · Seamless bidirectional sync", lang)
        registerClipListenerIfNeeded()

        clipboardSyncJob = scope.launch(Dispatchers.IO) {
            // Sync initial local clipboard if user copied something right before entering stream
            syncLocalClipboardIfChanged()
            var tick = 0
            while (isActive && _state.value == StreamConnectionState.Streaming && _clipboardAutoSync.value) {
                delay(550L)
                if (!isActive || _state.value != StreamConnectionState.Streaming || !_clipboardAutoSync.value) break
                syncLocalClipboardIfChanged()
                tick += 1
                if (shouldTryPeerClipboard() || tick % 4 == 0) {
                    if (!isActive || _state.value != StreamConnectionState.Streaming || !_clipboardAutoSync.value) break
                    syncRemoteClipboardIfChanged()
                }
            }
        }
    }

    fun stop(quitRemoteApp: Boolean = true) {
        sessionStopped = true
        MoonlightNative.nextGeneration()
        MoonlightNative.interruptAndDisableInput()
        launchJob?.cancel()
        launchJob = null
        clipboardSyncJob?.cancel()
        clipboardSyncJob = null
        unregisterClipListener()
        val target = pendingCancelTarget.getAndSet(null)
        val launched = activeLaunch
        activeLaunch = null
        val cancelAddr = launched?.address ?: target?.first.orEmpty()
        val cancelHttpsPort = launched?.httpsPort ?: target?.second ?: 0
        val restorePrivacy = _privacyScreenEnabled.value || privacyScreenRequested.getAndSet(false)
        val restoreVirtual = virtualDisplaySessionActive || virtualDisplayRequested.getAndSet(false)
        val hostToRestore = if (restorePrivacy) currentHost else null
        val hostsSnapshot = allHosts
        _privacyScreenEnabled.value = false
        virtualDisplaySessionActive = false
        _showRememberPasswordPrompt.value = false

        val keys = currentHostAuthKeys()
        val shouldRevoke = store.isEphemeralHostAuth(keys)
        val revokeAddr = currentAddress
        val revokeMeshTok = currentPeerAuthToken()
        val revokeClientTok = store.getHostClientToken(keys)
        val vdModeToRestore = virtualDisplayMode
        val vdPlacementToRestore = virtualDisplayPlacement
        if (shouldRevoke) {
            store.clearHostTokens(keys)
        }

        // Issue 8: Run teardown & Sunshine HTTPS /cancel on an independent scope inside NonCancellable
        // so cancelling StreamSession.scope (e.g., destroy() / back-press / finish()) NEVER drops /cancel.
        teardownScope.launch {
            withContext(NonCancellable) {
                MoonlightNative.stopConnectionBlocking()
                // 1. Always invoke Sunshine HTTPS /cancel BEFORE privacy/virtual-display restoration and revokeSelf
                if (cancelAddr.isNotBlank() && cancelHttpsPort > 0) {
                    runCatching { sunshineClient.cancelSession(cancelAddr, cancelHttpsPort) }
                }
                // 2. Restore remote privacy screen
                if (restorePrivacy) {
                    if (revokeAddr.isNotBlank() && revokeMeshTok.isNotBlank()) {
                        runCatching {
                            peerFileClient.setPrivacyScreen(revokeAddr, revokeMeshTok, false, clientToken = revokeClientTok)
                        }
                    } else if (hostToRestore != null) {
                        runCatching {
                            sshManager.exec(hostToRestore, hostsSnapshot, "brightnessctl -r >/dev/null 2>&1 || true", timeoutMs = 5_000)
                        }
                    }
                }
                // 3. Disable remote virtual display (with 1 retry)
                if (restoreVirtual && revokeAddr.isNotBlank() && revokeMeshTok.isNotBlank()) {
                    disableVirtualDisplayWithRetry(
                        address = revokeAddr,
                        authToken = revokeMeshTok,
                        mode = vdModeToRestore,
                        placement = vdPlacementToRestore,
                        clientToken = revokeClientTok
                    )
                }
                // 4. Revoke ephemeral host auth LAST
                if (shouldRevoke && revokeAddr.isNotBlank() && revokeMeshTok.isNotBlank() && revokeClientTok.isNotBlank()) {
                    runCatching { peerFileClient.revokeSelf(revokeAddr, revokeMeshTok, revokeClientTok) }
                }
            }
        }
        videoDecoder.cleanup()
        audioPlayer.cleanup()
        _state.value = StreamConnectionState.Disconnected(null)
    }

    fun destroy() {
        stop(quitRemoteApp = true)
        scope.cancel()
    }

    // MARK: - MoonlightCallbackListener

    override fun onVideoSetup(videoFormat: Int, width: Int, height: Int, redrawRate: Int): Int =
        videoDecoder.setup(videoFormat, width, height, redrawRate)

    override fun onVideoCleanup() = videoDecoder.cleanup()

    override fun onSubmitDecodeUnit(data: ByteArray, frameType: Int, hostLatencyTenthsMs: Int, presentationTimeUs: Long): Int =
        videoDecoder.submitDecodeUnit(data, frameType, hostLatencyTenthsMs, presentationTimeUs)

    override fun onAudioInit(sampleRate: Int, channelCount: Int, samplesPerFrame: Int): Int =
        audioPlayer.init(sampleRate, channelCount, samplesPerFrame)

    override fun onAudioDecodeAndPlay(data: ByteArray) = audioPlayer.decodeAndPlay(data)

    override fun onAudioCleanup() = audioPlayer.cleanup()

    override fun onStageStarting(stageName: String) {
        _state.value = StreamConnectionState.Connecting("Connecting: $stageName…")
    }

    override fun onStageFailed(stageName: String, errorCode: Int) {
        if (_switchingDisplay.value) return
        cancelAndRestoreRemoteStateIfNeeded(cancelSunshine = true)
        _state.value = StreamConnectionState.Disconnected("$stageName failed (error $errorCode)")
    }

    override fun onConnectionStarted() {
        _state.value = StreamConnectionState.Streaming
        updateClipboardAutoSyncLoop()
        if (!hasHandledRememberPrompt && store.isEphemeralHostAuth(currentHostAuthKeys())) {
            _showRememberPasswordPrompt.value = true
        }
    }

    override fun onConnectionTerminated(errorCode: Int) {
        if (_switchingDisplay.value) return
        if (errorCode != 0) {
            cancelAndRestoreRemoteStateIfNeeded(cancelSunshine = true)
        } else {
            pendingCancelTarget.set(null)
            activeLaunch = null
            restoreRemoteDisplayAndPrivacyIfNeeded()
        }
        val lang = com.nodedeck.android.core.AppLocalization.language.value
        val reason = when (errorCode) {
            0 -> com.nodedeck.android.core.AppLocalization.t(
                "远程桌面会话已被远端结束（可能被其他设备接管连接，或远端桌面服务已停止/重启）。",
                "Remote session ended by host (another device may have taken over the session, or the remote host stopped/restarted).",
                lang
            )
            -1 -> com.nodedeck.android.core.AppLocalization.t(
                "与远端主机的控制通道已断开（可能是网络波动、组网重连，或会话被其他设备抢占）。",
                "Lost control connection to host (network drop, mesh reconnect, or session taken over by another device).",
                lang
            )
            -100 -> com.nodedeck.android.core.AppLocalization.t(
                "未收到远端视频流数据（UDP 47998 可能被防火墙拦截或丢包严重，错误码 -100）。",
                "No video traffic received from host (UDP 47998 may be blocked or severe packet loss, error -100).",
                lang
            )
            -101 -> com.nodedeck.android.core.AppLocalization.t(
                "未能解出完整视频帧（中继拥塞或远端无可用显示器/编码器异常，错误码 -101）。建议降低分辨率或帧率后重试。",
                "No decodable video frame received (relay congestion or remote display/encoder issue, error -101). Try lowering resolution or FPS.",
                lang
            )
            -102 -> com.nodedeck.android.core.AppLocalization.t(
                "远端主机在建立画面后意外中止了串流（编码器异常、无可用屏幕或会话被抢占，错误码 -102）。",
                "Host unexpectedly terminated the stream right after start (encoder error, no display, or preempted, error -102).",
                lang
            )
            -103 -> com.nodedeck.android.core.AppLocalization.t(
                "远端正在播放受 DRM 版权保护的内容，系统禁止捕获该画面（错误码 -103）。",
                "Stream stopped because the host is displaying DRM-protected content (error -103).",
                lang
            )
            -104 -> com.nodedeck.android.core.AppLocalization.t(
                "远端视频帧格式/色彩空间转换失败（建议在远端切换编码器或关闭 HDR，错误码 -104）。",
                "Remote host failed to convert video frame format (try changing encoder or disabling HDR, error -104).",
                lang
            )
            else -> com.nodedeck.android.core.AppLocalization.t(
                "远程桌面连接意外中断（错误码 $errorCode），请检查网络或远端主机状态后重连。",
                "Remote desktop connection terminated unexpectedly (error $errorCode). Check network or host status and reconnect.",
                lang
            )
        }
        _state.value = StreamConnectionState.Disconnected(reason)
    }
}
