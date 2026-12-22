package com.nodedeck.android.ui

import android.app.Application
import androidx.lifecycle.AndroidViewModel
import androidx.lifecycle.viewModelScope
import com.nodedeck.android.NodeDeckApp
import com.nodedeck.android.core.AccountSession
import com.nodedeck.android.core.AppLanguage
import com.nodedeck.android.core.AppLocalization
import com.nodedeck.android.core.AppUpdateState
import com.nodedeck.android.core.AppUpdater
import com.nodedeck.android.core.ControlPlaneClient
import com.nodedeck.android.core.ControlPlaneDevice
import com.nodedeck.android.core.ControlPlaneHttpException
import com.nodedeck.android.core.ControlPlaneStateResponse
import com.nodedeck.android.core.HostConnectionState
import com.nodedeck.android.core.HostFilter
import com.nodedeck.android.core.HostSnapshot
import com.nodedeck.android.core.LinuxHostProfile
import com.nodedeck.android.core.PeerFileClient
import com.nodedeck.android.core.PortForwardService
import com.nodedeck.android.core.SSHAuthType
import com.nodedeck.android.core.SSHHost
import com.nodedeck.android.core.SSHPortForwardConfig
import com.nodedeck.android.core.SshConfigParser
import com.nodedeck.android.core.StreamRefreshRate
import com.nodedeck.android.core.StreamResolutionPreset
import com.nodedeck.android.core.SunshineHostConfig
import com.nodedeck.android.mesh.MeshConfig
import com.nodedeck.android.mesh.MeshConfigCodec
import com.nodedeck.android.mesh.MeshConnectionState
import com.nodedeck.android.mesh.MeshRuntimeController
import com.nodedeck.android.mesh.MeshRuntimeSnapshot
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Semaphore
import kotlinx.coroutines.sync.withPermit
import kotlinx.coroutines.withContext

data class HostAccessPromptState(
    val host: SSHHost,
    val peerAddress: String,
    val onAuthorized: () -> Unit
)

data class StreamBusyPromptState(
    val host: SSHHost,
    val onTakeover: () -> Unit
)

class MainViewModel(application: Application) : AndroidViewModel(application) {
    private val app = application as NodeDeckApp
    val store = app.store
    val sshManager = app.sshManager
    val sunshineClient = app.sunshineClient
    val hostProfileManager = app.hostProfileManager
    val controlPlaneClient = app.controlPlaneClient
    val peerFileClient = PeerFileClient()

    private val consecutiveOfflineMisses = mutableMapOf<String, Int>()
    private val consecutiveFileAgentMisses = mutableMapOf<String, Int>()
    private val pendingConfirmReprobes = mutableSetOf<String>()
    private val autoSyncedCertHosts = java.util.Collections.synchronizedSet(mutableSetOf<String>())

    companion object {
        const val CURRENT_TERMS_VERSION = "2026-12-v1"
    }

    private val _hasAcceptedUserAgreement = MutableStateFlow(store.getAcceptedTermsVersion() == CURRENT_TERMS_VERSION)
    val hasAcceptedUserAgreement: StateFlow<Boolean> = _hasAcceptedUserAgreement.asStateFlow()

    private val _showUserAgreement = MutableStateFlow(store.getAcceptedTermsVersion() != CURRENT_TERMS_VERSION)
    val showUserAgreement: StateFlow<Boolean> = _showUserAgreement.asStateFlow()

    private val _showCoopRooms = MutableStateFlow(false)
    val showCoopRooms: StateFlow<Boolean> = _showCoopRooms.asStateFlow()

    private val _showRemoteAssist = MutableStateFlow(false)
    val showRemoteAssist: StateFlow<Boolean> = _showRemoteAssist.asStateFlow()

    private val _pendingDeepLink = MutableStateFlow<String?>(null)
    val pendingDeepLink: StateFlow<String?> = _pendingDeepLink.asStateFlow()

    fun openCoopRooms() { _showCoopRooms.value = true }
    fun closeCoopRooms() { _showCoopRooms.value = false }
    fun openRemoteAssist() { _showRemoteAssist.value = true }
    fun closeRemoteAssist() { _showRemoteAssist.value = false }

    fun handleIncomingDeepLink(url: String?) {
        val trimmed = url?.trim().orEmpty()
        if (trimmed.isEmpty()) return
        val parsed = uniffi.nodedeck_ffi.ffiParseNodedeckInviteLink(
            trimmed,
            _accountSession.value.serverUrl.ifBlank { ControlPlaneClient.DEFAULT_SERVER_URL }
        ) ?: return
        _pendingDeepLink.value = trimmed
        if (parsed.kind == "collab") {
            _showRemoteAssist.value = true
        } else {
            _showCoopRooms.value = true
        }
    }

    fun updateAccountProfileLocal(displayName: String, avatar: String) {
        val current = _accountSession.value
        if (!current.isLoggedIn) return
        val updated = current.copy(displayName = displayName, avatar = avatar)
        _accountSession.value = updated
        store.saveAccountSession(updated)
    }

    fun consumePendingDeepLink(): String? {
        val v = _pendingDeepLink.value
        _pendingDeepLink.value = null
        return v
    }

    suspend fun getPublicIdentityForCollab(): Pair<String, String> = withContext(Dispatchers.IO) {
        runCatching { sunshineClient.getPublicIdentity() }.getOrDefault("" to "")
    }

    fun acceptUserAgreement() {
        store.setAcceptedTermsVersion(CURRENT_TERMS_VERSION)
        _hasAcceptedUserAgreement.value = true
        _showUserAgreement.value = false
    }

    fun openUserAgreement() {
        _showUserAgreement.value = true
    }

    fun closeUserAgreement() {
        if (_hasAcceptedUserAgreement.value) {
            _showUserAgreement.value = false
        }
    }

    private val _pendingHostAccess = MutableStateFlow<HostAccessPromptState?>(null)
    val pendingHostAccess: StateFlow<HostAccessPromptState?> = _pendingHostAccess.asStateFlow()

    private val _pendingStreamBusy = MutableStateFlow<StreamBusyPromptState?>(null)
    val pendingStreamBusy: StateFlow<StreamBusyPromptState?> = _pendingStreamBusy.asStateFlow()

    fun dismissStreamBusyPrompt() {
        _pendingStreamBusy.value = null
    }

    fun confirmStreamBusyTakeover() {
        val st = _pendingStreamBusy.value ?: return
        _pendingStreamBusy.value = null
        st.onTakeover()
    }

    fun checkHostStreamBusyOrLaunch(host: SSHHost, sunshine: SunshineHostConfig, onProceed: () -> Unit) {
        viewModelScope.launch {
            val liveInfo = withContext(Dispatchers.IO) {
                runCatching { sunshineClient.fetchServerInfo(sunshine.address, sunshine.httpPort) }.getOrNull()
            }
            val cachedBusy = _snapshots.value[host.id]?.sunshineBusy == true
            val isBusy = (liveInfo?.currentGame ?: 0) != 0 || (liveInfo == null && cachedBusy)
            if (liveInfo != null) {
                _snapshots.update { cur ->
                    val snap = cur[host.id] ?: HostSnapshot(host = host)
                    cur + (host.id to snap.copy(sunshineBusy = liveInfo.currentGame != 0))
                }
            }
            if (isBusy) {
                _pendingStreamBusy.value = StreamBusyPromptState(host = host, onTakeover = onProceed)
            } else {
                onProceed()
            }
        }
    }

    fun currentPeerAuthToken(): String {
        val cfg = store.loadMeshConfig()
        return PeerFileClient.deriveAuthToken(cfg.networkName, cfg.networkSecret)
    }

    fun hostAuthKeys(host: SSHHost, extraAddress: String = ""): List<String> =
        listOf(host.id, host.alias, host.hostName, extraAddress).filter { it.isNotBlank() }

    fun getHostClientToken(host: SSHHost, extraAddress: String = ""): String =
        store.getHostClientToken(hostAuthKeys(host, extraAddress))

    fun isEphemeralHostAuth(host: SSHHost, extraAddress: String = ""): Boolean =
        store.isEphemeralHostAuth(hostAuthKeys(host, extraAddress))

    fun rememberHostAuth(host: SSHHost, peerAddress: String = host.hostName) {
        val keys = hostAuthKeys(host, peerAddress)
        val clientTok = store.getHostClientToken(keys)
        val meshTok = currentPeerAuthToken()
        if (clientTok.isBlank()) return
        store.saveRememberedHostToken(clientTok, keys)
        if (peerAddress.isNotBlank() && meshTok.isNotBlank()) {
            viewModelScope.launch(Dispatchers.IO) {
                peerFileClient.rememberSession(peerAddress, meshTok, clientTok)
            }
        }
    }

    fun revokeEphemeralHostAuth(host: SSHHost, peerAddress: String = host.hostName) {
        val keys = hostAuthKeys(host, peerAddress)
        if (!store.isEphemeralHostAuth(keys)) return
        val clientTok = store.getHostClientToken(keys)
        val meshTok = currentPeerAuthToken()
        store.clearHostTokens(keys)
        if (peerAddress.isNotBlank() && meshTok.isNotBlank() && clientTok.isNotBlank()) {
            viewModelScope.launch(Dispatchers.IO) {
                peerFileClient.revokeSelf(peerAddress, meshTok, clientTok)
            }
        }
    }

    fun dismissHostAccessPrompt() {
        _pendingHostAccess.value = null
    }

    fun checkHostAccessOrPrompt(host: SSHHost, peerAddress: String = host.hostName, onAuthorized: () -> Unit) {
        val meshTok = currentPeerAuthToken()
        val targetAddr = peerAddress.ifBlank { host.hostName }
        if (meshTok.isBlank() || targetAddr.isBlank()) {
            onAuthorized()
            return
        }
        val keys = hostAuthKeys(host, targetAddr)
        val savedTok = store.getHostClientToken(keys)
        viewModelScope.launch {
            val ping = peerFileClient.ping(targetAddr, meshTok, clientToken = savedTok, timeoutMs = 1500)
            if (ping != null && ping.authRequired && !ping.authorized) {
                if (savedTok.isNotBlank()) {
                    store.clearHostTokens(keys)
                }
                _pendingHostAccess.value = HostAccessPromptState(
                    host = host,
                    peerAddress = targetAddr,
                    onAuthorized = onAuthorized
                )
            } else if (ping != null && !ping.authRequired) {
                // Same-account auto-trust: silently authorize with empty password "" + mTLS cert
                // so 1-click connect/pair works without popping any password/pairing-code dialog.
                val addrKey = targetAddr.trim().lowercase()
                val needsCertSync = savedTok.isBlank() || addrKey !in autoSyncedCertHosts
                if (needsCertSync) {
                    val acct = store.loadAccountSession()
                    val clientId = acct.deviceId.ifBlank { android.os.Build.MODEL }
                    val deviceName = acct.deviceName.ifBlank { android.os.Build.MODEL }
                    val (uid, certPem) = withContext(Dispatchers.IO) {
                        runCatching { sunshineClient.getPublicIdentity() }.getOrDefault("" to "")
                    }
                    val resp = peerFileClient.authorize(
                        host = targetAddr,
                        authToken = meshTok,
                        password = "",
                        clientId = clientId,
                        deviceName = deviceName,
                        uniqueId = uid,
                        certPem = certPem,
                        remember = true
                    )
                    if (resp.ok) {
                        resp.clientToken?.takeIf { it.isNotBlank() }?.let { tok ->
                            store.saveRememberedHostToken(tok, keys)
                        }
                        autoSyncedCertHosts.add(addrKey)
                        if (resp.sunshinePaired) {
                            delay(400L)
                        }
                    }
                }
                onAuthorized()
            } else {
                onAuthorized()
            }
        }
    }

    /**
     * Attempts zero-password same-account auto-pairing when the target host reports `auth_required == false`.
     * Falls back to `onNeedManualDialog` when the host explicitly requires a password/pairing code or PeerFS is unreachable.
     */
    fun tryAutoPairOrOpenDialog(
        host: SSHHost,
        existingConfig: SunshineHostConfig?,
        onNeedManualDialog: () -> Unit
    ) {
        val meshTok = currentPeerAuthToken()
        val targetAddr = existingConfig?.address?.ifBlank { host.hostName } ?: host.hostName
        val httpPort = existingConfig?.httpPort ?: 47989
        if (meshTok.isBlank() || targetAddr.isBlank()) {
            onNeedManualDialog()
            return
        }
        viewModelScope.launch {
            val keys = hostAuthKeys(host, targetAddr)
            val savedTok = store.getHostClientToken(keys)
            val acct = store.loadAccountSession()
            val clientId = acct.deviceId.ifBlank { android.os.Build.MODEL }
            val deviceName = acct.deviceName.ifBlank { android.os.Build.MODEL }
            val (uid, certPem) = withContext(Dispatchers.IO) {
                runCatching { sunshineClient.getPublicIdentity() }.getOrDefault("" to "")
            }
            val resp = peerFileClient.trySilentSameAccountAuthorize(
                host = targetAddr,
                authToken = meshTok,
                clientId = clientId,
                deviceName = deviceName,
                uniqueId = uid,
                certPem = certPem,
                existingClientToken = savedTok,
                forceCertSync = true
            )
            if (resp != null && resp.ok) {
                resp.clientToken?.takeIf { it.isNotBlank() }?.let { tok ->
                    store.saveRememberedHostToken(tok, keys)
                }
                autoSyncedCertHosts.add(targetAddr.trim().lowercase())
                val cfg = SunshineHostConfig(
                    hostAlias = host.alias,
                    address = targetAddr,
                    httpPort = httpPort,
                    httpsPort = existingConfig?.httpsPort ?: (httpPort - 5).coerceAtLeast(1),
                    serverName = existingConfig?.serverName?.ifBlank { host.alias } ?: host.alias,
                    isPaired = true
                )
                upsertSunshineConfig(cfg)
                if (resp.sunshinePaired) {
                    delay(500L)
                }
                refreshHost(host.id)
                postFeedback(
                    AppLocalization.t(
                        "已自动完成同账号免密配对 (${host.alias})",
                        "Auto-paired same-account host (${host.alias})"
                    )
                )
            } else {
                onNeedManualDialog()
            }
        }
    }

    suspend fun verifyHostAccessPassword(password: String, req: HostAccessPromptState, remember: Boolean = true): String? {
        val meshTok = currentPeerAuthToken()
        val acct = store.loadAccountSession()
        val clientId = acct?.deviceId?.ifBlank { android.os.Build.MODEL } ?: android.os.Build.MODEL
        val deviceName = acct?.deviceName?.ifBlank { android.os.Build.MODEL } ?: android.os.Build.MODEL
        val (uid, certPem) = runCatching { sunshineClient.getPublicIdentity() }.getOrDefault("" to "")
        val resp = peerFileClient.authorize(
            host = req.peerAddress,
            authToken = meshTok,
            password = password,
            clientId = clientId,
            deviceName = deviceName,
            uniqueId = uid,
            certPem = certPem,
            remember = remember
        )
        val tok = resp.clientToken
        if (!resp.ok || tok.isNullOrBlank()) {
            return resp.error.ifBlank { "访问密码错误" }
        }
        val keys = hostAuthKeys(req.host, req.peerAddress)
        if (remember) {
            store.saveRememberedHostToken(tok, keys)
        } else {
            store.saveEphemeralHostToken(tok, keys)
        }
        _pendingHostAccess.value = null
        if (resp.sunshinePaired) {
            delay(350L)
        }
        req.onAuthorized()
        return null
    }

    fun pairWithAccessPassword(
        host: SSHHost,
        address: String,
        httpPort: Int,
        password: String,
        remember: Boolean,
        onResult: (Result<Unit>) -> Unit
    ) {
        viewModelScope.launch {
            val meshTok = currentPeerAuthToken()
            if (meshTok.isBlank()) {
                onResult(Result.failure(IllegalStateException("未登录组网账号，无法使用配对码通道")))
                return@launch
            }
            val targetAddr = address.trim().ifBlank { host.hostName }
            val acct = store.loadAccountSession()
            val clientId = acct?.deviceId?.ifBlank { android.os.Build.MODEL } ?: android.os.Build.MODEL
            val deviceName = acct?.deviceName?.ifBlank { android.os.Build.MODEL } ?: android.os.Build.MODEL
            val (uid, certPem) = runCatching { sunshineClient.getPublicIdentity() }.getOrDefault("" to "")
            val resp = peerFileClient.authorize(
                host = targetAddr,
                authToken = meshTok,
                password = password.trim(),
                clientId = clientId,
                deviceName = deviceName,
                uniqueId = uid,
                certPem = certPem,
                remember = remember
            )
            val tok = resp.clientToken
            if (!resp.ok || tok.isNullOrBlank()) {
                onResult(Result.failure(IllegalStateException(resp.error.ifBlank { "配对码错误，或对方主机未开启配对服务（:48025）" })))
                return@launch
            }
            val keys = hostAuthKeys(host, targetAddr)
            if (remember) {
                store.saveRememberedHostToken(tok, keys)
            } else {
                store.saveEphemeralHostToken(tok, keys)
            }
            val cfg = SunshineHostConfig(
                hostAlias = host.alias,
                address = targetAddr,
                httpPort = httpPort,
                httpsPort = (httpPort - 5).coerceAtLeast(1),
                serverName = host.alias
            )
            upsertSunshineConfig(cfg)
            if (resp.sunshinePaired) {
                delay(550L)
            }
            refreshHost(host.id)
            onResult(Result.success(Unit))
        }
    }

    private val _hosts = MutableStateFlow<List<SSHHost>>(emptyList())
    val hosts: StateFlow<List<SSHHost>> = _hosts.asStateFlow()

    private val _snapshots = MutableStateFlow<Map<String, HostSnapshot>>(emptyMap())
    val snapshots: StateFlow<Map<String, HostSnapshot>> = _snapshots.asStateFlow()

    private val _sunshineConfigs = MutableStateFlow<List<SunshineHostConfig>>(emptyList())
    val sunshineConfigs: StateFlow<List<SunshineHostConfig>> = _sunshineConfigs.asStateFlow()

    private val _portForwards = MutableStateFlow<List<SSHPortForwardConfig>>(emptyList())
    val portForwards: StateFlow<List<SSHPortForwardConfig>> = _portForwards.asStateFlow()

    private val _activeForwardIds = MutableStateFlow<Set<String>>(emptySet())
    val activeForwardIds: StateFlow<Set<String>> = _activeForwardIds.asStateFlow()

    private val _hostProfiles = MutableStateFlow<List<LinuxHostProfile>>(emptyList())

    private val _pinnedAliases = MutableStateFlow<Set<String>>(emptySet())
    val pinnedAliases: StateFlow<Set<String>> = _pinnedAliases.asStateFlow()

    private val _filter = MutableStateFlow(HostFilter.ALL)
    val filter: StateFlow<HostFilter> = _filter.asStateFlow()

    private val _searchQuery = MutableStateFlow("")
    val searchQuery: StateFlow<String> = _searchQuery.asStateFlow()

    private val _streamResolution = MutableStateFlow(store.getStreamResolution())
    val streamResolution: StateFlow<StreamResolutionPreset> = _streamResolution.asStateFlow()

    private val _streamRefreshRate = MutableStateFlow(store.getStreamRefreshRate())
    val streamRefreshRate: StateFlow<StreamRefreshRate> = _streamRefreshRate.asStateFlow()

    fun reloadStreamPreferences() {
        _streamResolution.value = store.getStreamResolution()
        _streamRefreshRate.value = store.getStreamRefreshRate()
    }

    private var isRefreshingAllHosts = false
    private val revokingDeviceIds = mutableSetOf<String>()
    private val revokingVirtualIps = mutableSetOf<String>()
    private var cloudMutationEpoch = 0L

    private val _feedbackMessage = MutableStateFlow<String?>(null)
    val feedbackMessage: StateFlow<String?> = _feedbackMessage.asStateFlow()

    private val _accountSession = MutableStateFlow(AccountSession())
    val accountSession: StateFlow<AccountSession> = _accountSession.asStateFlow()

    private val _accountDevices = MutableStateFlow<List<ControlPlaneDevice>>(emptyList())
    val accountDevices: StateFlow<List<ControlPlaneDevice>> = _accountDevices.asStateFlow()

    val meshSnapshot: StateFlow<MeshRuntimeSnapshot> = MeshRuntimeController.snapshot

    private val _updateState = MutableStateFlow<AppUpdateState>(AppUpdateState.Idle)
    val updateState: StateFlow<AppUpdateState> = _updateState.asStateFlow()
    private var updateDownloadJob: Job? = null

    private val refreshSemaphore = Semaphore(4)
    private var autoRefreshJob: Job? = null
    private var accountHeartbeatJob: Job? = null
    private val meshTriggeredHostIds = mutableSetOf<String>()

    init {
        loadFromStore()
        observeMeshPeersForRefresh()
        if (_hosts.value.isNotEmpty()) {
            refreshAllHosts()
        }
        if (_accountSession.value.isLoggedIn) {
            syncAccountState()
            startAccountHeartbeatLoop()
        }
        restartAutoRefreshLoop()
        viewModelScope.launch {
            val restored = runCatching { AppUpdater.restoreCachedUpdateState(app) }.getOrNull()
            if (restored != null && _updateState.value is AppUpdateState.Idle) {
                _updateState.value = restored
            }
            delay(5_000L)
            checkForUpdates(userInitiated = false)
        }
    }

    fun currentVersionName(): String = AppUpdater.currentAppVersion(app)

    fun checkForUpdates(userInitiated: Boolean = true) {
        if (_updateState.value.isBusy) return
        viewModelScope.launch {
            val previous = _updateState.value
            if (userInitiated || previous is AppUpdateState.Idle) {
                _updateState.value = AppUpdateState.Checking
            }
            try {
                val cur = AppUpdater.currentAppVersion(app)
                val info = AppUpdater.checkLatestRelease(cur)
                _updateState.value = if (info != null) {
                    AppUpdater.resolveUpdateStateForRelease(app, info)
                } else {
                    AppUpdater.cleanupAllCachedUpdates(app)
                    AppUpdateState.UpToDate(cur)
                }
            } catch (e: Exception) {
                // If we already have a verified cached APK or partial download on disk, preserve it!
                val restored = runCatching { AppUpdater.restoreCachedUpdateState(app) }.getOrNull()
                if (restored != null) {
                    _updateState.value = restored
                } else if (userInitiated) {
                    _updateState.value = AppUpdateState.Error(e.message ?: "Update check failed")
                } else if (_updateState.value is AppUpdateState.Checking) {
                    _updateState.value = AppUpdateState.Idle
                }
            }
        }
    }

    fun startUpdateDownloadAndInstall() {
        val current = _updateState.value
        if (current is AppUpdateState.ReadyToInstall) {
            installDownloadedApk()
            return
        }
        val info = current.availableInfo ?: return
        if (current.isBusy) return
        updateDownloadJob?.cancel()
        val initialBytes = current.cachedBytes.coerceAtLeast(0L)
        _updateState.value = AppUpdateState.Downloading(info, initialBytes, info.assetSizeBytes.coerceAtLeast(initialBytes))
        updateDownloadJob = viewModelScope.launch {
            try {
                val apkFile = AppUpdater.downloadAndVerifyApk(
                    context = app,
                    info = info,
                    onProgress = { received, total ->
                        _updateState.value = AppUpdateState.Downloading(info, received, total)
                    },
                    onVerifying = {
                        _updateState.value = AppUpdateState.Verifying(info)
                    }
                )
                _updateState.value = AppUpdateState.ReadyToInstall(info, apkFile)
                val launched = AppUpdater.triggerApkInstall(app, apkFile)
                if (!launched) {
                    _feedbackMessage.value = AppLocalization.t(
                        "请在系统设置中允许 NodeDeck 安装应用，返回后点击「立即安装」即可升级（安装包已缓存在本地，无需重新下载）",
                        "Enable 'Install unknown apps' for NodeDeck, then return and tap Install (APK is cached locally)"
                    )
                }
            } catch (_: kotlinx.coroutines.CancellationException) {
                val refreshed = runCatching { AppUpdater.resolveUpdateStateForRelease(app, info) }
                    .getOrElse { AppUpdateState.Available(info, 0L) }
                _updateState.value = refreshed
            } catch (e: Exception) {
                val cachedBytes = when (val cached = runCatching { AppUpdater.inspectCachedUpdate(app, info) }.getOrNull()) {
                    is com.nodedeck.android.core.CachedUpdateStatus.Complete -> {
                        _updateState.value = AppUpdateState.ReadyToInstall(info, cached.apkFile)
                        return@launch
                    }
                    is com.nodedeck.android.core.CachedUpdateStatus.Partial -> cached.downloadedBytes
                    else -> 0L
                }
                _updateState.value = AppUpdateState.Error(
                    message = e.message ?: "Download failed",
                    info = info,
                    cachedPartialBytes = cachedBytes
                )
            }
        }
    }

    fun installDownloadedApk() {
        val st = _updateState.value as? AppUpdateState.ReadyToInstall ?: return
        val launched = AppUpdater.triggerApkInstall(app, st.apkFile)
        if (!launched) {
            _feedbackMessage.value = AppLocalization.t(
                "请在系统设置中允许 NodeDeck 安装应用，返回后再次点击安装（安装包已缓存，无需重下）",
                "Enable 'Install unknown apps' for NodeDeck, then tap Install again (APK cached locally)"
            )
        }
    }

    fun cancelUpdateDownload() {
        val info = _updateState.value.availableInfo
        val lastBytes = _updateState.value.cachedBytes.coerceAtLeast(0L)
        updateDownloadJob?.cancel()
        updateDownloadJob = null
        if (info != null) {
            _updateState.value = AppUpdateState.Available(info, lastBytes)
            viewModelScope.launch {
                val refreshed = runCatching { AppUpdater.resolveUpdateStateForRelease(app, info) }.getOrNull()
                if (refreshed != null && !_updateState.value.isBusy) {
                    _updateState.value = refreshed
                }
            }
        }
    }

    private fun observeMeshPeersForRefresh() {
        viewModelScope.launch {
            MeshRuntimeController.snapshot.collect { snap ->
                if (snap.state != MeshConnectionState.CONNECTED) {
                    meshTriggeredHostIds.clear()
                    return@collect
                }
                val peerIps = snap.peers.mapNotNull { p ->
                    p.virtualIpv4.takeIf { it.isNotBlank() && it != "—" }
                }.toSet()
                if (peerIps.isEmpty()) return@collect

                for (host in _hosts.value) {
                    if (host.hostName !in peerIps) continue
                    val current = _snapshots.value[host.id]
                    val needsRefresh = current == null ||
                        current.state == HostConnectionState.OFFLINE ||
                        (current.state == HostConnectionState.ONLINE && (current.latencyMs ?: 0.0) > 500.0)
                    if (needsRefresh && meshTriggeredHostIds.add(host.id)) {
                        refreshHost(host.id)
                    }
                }
            }
        }
    }

    private fun loadFromStore() {
        val syncedIds = store.loadSyncedAccountHostIds()
        var hostsBackfilled = false
        val loadedHosts = store.loadHosts().map { host ->
            if ((host.id in syncedIds || host.deviceId.isNotBlank()) && host.source != "account") {
                hostsBackfilled = true
                host.copy(source = "account")
            } else {
                host
            }
        }
        if (hostsBackfilled) {
            store.saveHosts(loadedHosts)
        }
        _hosts.value = loadedHosts
        _snapshots.value = loadedHosts.associate { it.id to HostSnapshot(host = it) }
        _sunshineConfigs.value = store.loadSunshineHosts()
        _portForwards.value = store.loadPortForwards()
        _hostProfiles.value = store.loadHostProfiles()
        _pinnedAliases.value = store.getPinnedAliases()
        _activeForwardIds.value = sshManager.activeForwardIds()
        _accountSession.value = store.loadAccountSession()
    }

    // MARK: - Unified Account & Built-in Mesh

    fun registerAccount(
        serverUrl: String,
        username: String,
        password: String,
        inviteCode: String,
        onResult: (Result<Unit>) -> Unit
    ) {
        viewModelScope.launch {
            val deviceId = store.getOrCreateDeviceId()
            val res = runCatching {
                val resp = controlPlaneClient.register(
                    serverUrl = serverUrl,
                    username = username,
                    password = password,
                    inviteCode = inviteCode,
                    deviceId = deviceId
                )
                applyControlPlaneAuth(serverUrl, resp)
            }
            onResult(res)
        }
    }

    fun loginAccount(
        serverUrl: String,
        username: String,
        password: String,
        onResult: (Result<Unit>) -> Unit
    ) {
        viewModelScope.launch {
            val deviceId = store.getOrCreateDeviceId()
            val res = runCatching {
                val resp = controlPlaneClient.login(
                    serverUrl = serverUrl,
                    username = username,
                    password = password,
                    deviceId = deviceId
                )
                applyControlPlaneAuth(serverUrl, resp)
            }
            onResult(res)
        }
    }

    fun syncAccountState() {
        val sess = _accountSession.value
        if (!sess.isLoggedIn) return
        val expectedToken = sess.token
        val epochAtStart = cloudMutationEpoch
        viewModelScope.launch {
            try {
                val lanIps = MeshConfigCodec.discoverLanIps(sess.virtualCidr)
                val resp = controlPlaneClient.heartbeat(
                    serverUrl = sess.serverUrl,
                    token = expectedToken,
                    deviceName = sess.deviceName.ifBlank { ControlPlaneClient.defaultDeviceName() },
                    lanIps = lanIps
                )
                // Guard against concurrent logout, account switch, or cloud deletion while heartbeat was in flight
                if (_accountSession.value.token != expectedToken) return@launch
                if (epochAtStart != cloudMutationEpoch) return@launch
                applyControlPlaneAuth(sess.serverUrl, resp, keepToken = expectedToken)
            } catch (e: CancellationException) {
                throw e
            } catch (err: ControlPlaneHttpException) {
                if (err.statusCode == 401) {
                    handleUnauthorizedAccountSession(expectedToken)
                } else {
                    postFeedback(err.message ?: "Account sync failed")
                }
            } catch (err: Exception) {
                postFeedback(err.message ?: "Account sync failed")
            }
        }
    }

    private fun clearAccountSessionLocally(): AccountSession {
        val sess = _accountSession.value
        val prevDevices = _accountDevices.value
        accountHeartbeatJob?.cancel()
        accountHeartbeatJob = null
        revokingDeviceIds.clear()
        revokingVirtualIps.clear()
        cloudMutationEpoch++
        MeshRuntimeController.stop(getApplication())
        val cleared = AccountSession(serverUrl = sess.serverUrl.ifBlank { ControlPlaneClient.DEFAULT_SERVER_URL })
        _accountSession.value = cleared
        _accountDevices.value = emptyList()
        store.saveAccountSession(cleared)
        store.saveMeshConfig(MeshConfig())
        store.clearAllRememberedHostTokens()
        autoSyncedCertHosts.clear()
        purgeSyncedAccountHosts(prevDevices)
        return sess
    }

    private fun handleUnauthorizedAccountSession(expectedToken: String) {
        if (_accountSession.value.token != expectedToken) return
        clearAccountSessionLocally()
        postFeedback(
            AppLocalization.t(
                "登录已失效或本设备已被移除，已自动退出登录",
                "Session expired or device revoked; signed out automatically"
            )
        )
    }

    fun logoutAccount() {
        val prevSess = clearAccountSessionLocally()
        viewModelScope.launch {
            if (prevSess.isLoggedIn) {
                controlPlaneClient.logout(prevSess.serverUrl, prevSess.token)
            }
        }
        postFeedback(AppLocalization.t("已退出登录并清理该账号设备缓存", "Signed out and cleared account devices"))
    }

    private fun purgeSyncedAccountHosts(extraDevices: List<ControlPlaneDevice> = emptyList()) {
        val syncedIds = store.loadSyncedAccountHostIds().toMutableSet()
        val extraIps = extraDevices.mapNotNull { it.virtualIp.takeIf { ip -> ip.isNotBlank() }?.lowercase() }.toSet()
        val extraAliases = extraDevices.mapNotNull { it.deviceName.takeIf { n -> n.isNotBlank() }?.lowercase() }.toSet()
        val removedHosts = _hosts.value.filter { h ->
            h.id in syncedIds ||
                h.source == "account" ||
                h.deviceId.isNotBlank() ||
                (h.hostName.lowercase() in extraIps && h.alias.lowercase() in extraAliases)
        }
        val removedIds = removedHosts.map { it.id }.toSet()
        val removedAliases = removedHosts.map { it.alias.lowercase() }.toSet()
        val removedIps = removedHosts.map { it.hostName.lowercase() }.toSet()
        val nextHosts = _hosts.value.filterNot { it.id in removedIds }
        val nextSunshine = _sunshineConfigs.value.filterNot {
            it.hostAlias.lowercase() in removedAliases || it.address.lowercase() in removedIps
        }
        _hosts.value = nextHosts
        store.saveHosts(nextHosts)
        _snapshots.update { map ->
            nextHosts.associate { h -> h.id to (map[h.id]?.copy(host = h) ?: HostSnapshot(host = h)) }
        }
        _sunshineConfigs.value = nextSunshine
        store.saveSunshineHosts(nextSunshine)
        store.saveSyncedAccountHostIds(emptySet())

        val affectedKeys = removedAliases + extraAliases + removedIps + extraIps
        val forwardsToStop = _portForwards.value.filter { it.hostAlias.lowercase() in affectedKeys }
        if (forwardsToStop.isNotEmpty()) {
            forwardsToStop.forEach { sshManager.stopPortForward(it.id) }
            syncForwardService()
        } else if (removedHosts.isNotEmpty()) {
            syncForwardService()
        }
    }

    private fun filterRevokingDevices(devices: List<ControlPlaneDevice>): List<ControlPlaneDevice> =
        devices.filterNot { dev ->
            (dev.deviceId.isNotBlank() && dev.deviceId.lowercase() in revokingDeviceIds) ||
                (dev.virtualIp.isNotBlank() && dev.virtualIp.lowercase() in revokingVirtualIps)
        }

    private fun isHostBeingRevoked(host: SSHHost): Boolean =
        (host.deviceId.isNotBlank() && host.deviceId.lowercase() in revokingDeviceIds) ||
            (host.hostName.isNotBlank() && host.hostName.lowercase() in revokingVirtualIps)

    private suspend fun applyControlPlaneAuth(
        serverUrl: String,
        resp: ControlPlaneStateResponse,
        keepToken: String? = null
    ) {
        val prevSess = _accountSession.value
        val prevDevices = _accountDevices.value
        val token = resp.token?.takeIf { it.isNotBlank() } ?: keepToken.orEmpty()
        val switchedAccount = prevSess.isLoggedIn && (
            !prevSess.username.equals(resp.user.username, ignoreCase = true) ||
                (token.isNotBlank() && prevSess.token != token)
            )
        if (switchedAccount) {
            if (!prevSess.username.equals(resp.user.username, ignoreCase = true)) {
                store.clearAllRememberedHostTokens()
                autoSyncedCertHosts.clear()
            }
            purgeSyncedAccountHosts(prevDevices)
            if (prevSess.token.isNotBlank() && prevSess.token != token) {
                viewModelScope.launch { controlPlaneClient.logout(prevSess.serverUrl, prevSess.token) }
            }
        }
        val session = AccountSession(
            serverUrl = serverUrl.trimEnd('/'),
            username = resp.user.username,
            displayName = resp.user.displayName,
            avatar = resp.user.avatar,
            token = token,
            deviceId = resp.device.deviceId,
            deviceName = resp.device.deviceName,
            virtualIp = resp.device.virtualIp,
            virtualCidr = resp.device.virtualCidr.ifBlank { "${resp.device.virtualIp}/24" }
        )
        val visibleDevices = filterRevokingDevices(resp.devices)
        _accountSession.value = session
        _accountDevices.value = visibleDevices
        store.saveAccountSession(session)

        // Persist built-in EasyTier mesh config automatically (invisible to the user)
        val prevMesh = store.loadMeshConfig()
        val meshCfg = MeshConfig(
            hostname = resp.device.deviceName.ifBlank { "android" },
            ipv4 = session.virtualCidr,
            networkName = resp.mesh.networkName,
            networkSecret = resp.mesh.networkSecret,
            seedUri = resp.mesh.seedUri,
            port = resp.mesh.listenPort
        )
        store.saveMeshConfig(meshCfg)
        val meshChanged = prevMesh.seedUri != meshCfg.seedUri ||
            prevMesh.networkName != meshCfg.networkName ||
            prevMesh.networkSecret != meshCfg.networkSecret ||
            prevMesh.ipv4 != meshCfg.ipv4
        val curState = meshSnapshot.value.state
        if (meshChanged && (curState == MeshConnectionState.CONNECTED || curState == MeshConnectionState.CONNECTING)) {
            if (MeshRuntimeController.prepareVpnIntent(getApplication()) == null) {
                MeshRuntimeController.start(getApplication())
            }
        }

        // Auto-sync host devices from this account into host list + Sunshine remote desktop configs
        // (Zero-Trust: never auto-upload certs/SSH keys to bypass per-host pairing codes).
        mergeAccountHostDevices(visibleDevices, selfDeviceId = session.deviceId)
        startAccountHeartbeatLoop()
    }

    private fun mergeAccountHostDevices(devices: List<ControlPlaneDevice>, selfDeviceId: String) {
        val desktopPlatforms = setOf("linux", "macos", "windows")
        // Sort so online devices are applied last and always overwrite stale offline duplicates with the same name
        val hostDevices = filterRevokingDevices(devices)
            .filter {
                it.deviceId != selfDeviceId &&
                    (it.role == "host" || it.role == "both" || it.platform.lowercase() in desktopPlatforms) &&
                    it.virtualIp.isNotBlank()
            }
            .sortedWith(compareBy<ControlPlaneDevice> { it.online }.thenBy { it.lastSeen })

        val prevSyncedIds = store.loadSyncedAccountHostIds()
        val nextHosts = _hosts.value.map { host ->
            if ((host.id in prevSyncedIds || host.deviceId.isNotBlank()) && host.source != "account") {
                host.copy(source = "account")
            } else {
                host
            }
        }.toMutableList()
        val nextSunshine = _sunshineConfigs.value.toMutableList()
        val defaultKey = store.listPrivateKeys().firstOrNull { it == "id_ed25519" || it == "id_rsa" }.orEmpty()
        val activeSyncedIds = mutableSetOf<String>()
        val activeDeviceIdsLower = hostDevices.mapNotNull { it.deviceId.takeIf { id -> id.isNotBlank() }?.lowercase() }.toSet()
        val activeAliasesLower = hostDevices.map { it.deviceName.lowercase() }.toSet()
        val activeIpsLower = hostDevices.map { it.virtualIp.lowercase() }.toSet()

        // First prune any previously cloud-synced hosts that are no longer in the current account's device list,
        // while leaving any host currently mid-revocation untouched until revokeDevice settles.
        val staleSynced = nextHosts.filter { h ->
            !isHostBeingRevoked(h) &&
                (h.id in prevSyncedIds || h.source == "account") &&
                (h.deviceId.isBlank() || h.deviceId.lowercase() !in activeDeviceIdsLower) &&
                h.alias.lowercase() !in activeAliasesLower &&
                h.hostName.lowercase() !in activeIpsLower
        }
        val staleIds = staleSynced.map { it.id }.toSet()
        val staleAliases = staleSynced.map { it.alias.lowercase() }.toSet()
        val staleIps = staleSynced.map { it.hostName.lowercase() }.toSet()
        nextHosts.removeAll { it.id in staleIds }
        nextSunshine.removeAll {
            it.hostAlias.lowercase() in staleAliases || it.address.lowercase() in staleIps
        }
        if (staleSynced.isNotEmpty()) {
            val staleKeys = staleAliases + staleIps
            val staleForwards = _portForwards.value.filter { it.hostAlias.lowercase() in staleKeys }
            if (staleForwards.isNotEmpty()) {
                staleForwards.forEach { sshManager.stopPortForward(it.id) }
                syncForwardService()
            }
        }

        // Preserve synced-id tracking for hosts currently mid-revocation so a failed revoke doesn't orphan them
        nextHosts.filter { isHostBeingRevoked(it) && (it.id in prevSyncedIds || it.source == "account") }
            .forEach { activeSyncedIds.add(it.id) }

        for (dev in hostDevices) {
            val idx = nextHosts.indexOfFirst {
                (dev.deviceId.isNotBlank() && it.deviceId.equals(dev.deviceId, ignoreCase = true)) ||
                    it.alias.equals(dev.deviceName, ignoreCase = true) ||
                    it.hostName.equals(dev.virtualIp, ignoreCase = true)
            }
            if (idx >= 0) {
                val old = nextHosts[idx]
                val wasCloudSynced = old.id in prevSyncedIds || old.source == "account" || old.deviceId.isNotBlank()
                val updated = old.copy(
                    alias = if (wasCloudSynced) dev.deviceName else old.alias,
                    hostName = dev.virtualIp,
                    user = dev.sshUser.ifBlank { old.user },
                    port = if (dev.sshPort > 0) dev.sshPort else old.port,
                    deviceId = dev.deviceId.ifBlank { old.deviceId },
                    source = "account"
                )
                nextHosts[idx] = updated
                activeSyncedIds.add(updated.id)
            } else {
                val created = SSHHost(
                    alias = dev.deviceName,
                    hostName = dev.virtualIp,
                    user = dev.sshUser.ifBlank { "root" },
                    port = if (dev.sshPort > 0) dev.sshPort else 22,
                    authType = if (defaultKey.isNotBlank()) SSHAuthType.PRIVATE_KEY else SSHAuthType.PASSWORD,
                    privateKeyName = defaultKey,
                    deviceId = dev.deviceId,
                    source = "account"
                )
                nextHosts.add(created)
                activeSyncedIds.add(created.id)
            }

            if (dev.sunshineEnabled) {
                val sIdx = nextSunshine.indexOfFirst {
                    it.hostAlias.equals(dev.deviceName, ignoreCase = true) ||
                        it.address.equals(dev.virtualIp, ignoreCase = true)
                }
                val cfg = SunshineHostConfig(
                    hostAlias = dev.deviceName,
                    address = dev.virtualIp,
                    httpPort = dev.sunshineHttpPort,
                    httpsPort = dev.sunshineHttpsPort,
                    serverName = dev.deviceName,
                    isPaired = true
                )
                if (sIdx >= 0) nextSunshine[sIdx] = cfg.copy(id = nextSunshine[sIdx].id) else nextSunshine.add(cfg)
            }
        }

        store.saveSyncedAccountHostIds(activeSyncedIds)
        _hosts.value = nextHosts
        store.saveHosts(nextHosts)
        _snapshots.update { map ->
            nextHosts.associate { h -> h.id to (map[h.id]?.copy(host = h) ?: HostSnapshot(host = h)) }
        }
        _sunshineConfigs.value = nextSunshine
        store.saveSunshineHosts(nextSunshine)
    }

    private fun startAccountHeartbeatLoop() {
        accountHeartbeatJob?.cancel()
        accountHeartbeatJob = viewModelScope.launch {
            while (isActive && _accountSession.value.isLoggedIn) {
                delay(45_000L)
                val sess = _accountSession.value
                if (!sess.isLoggedIn) break
                val expectedToken = sess.token
                val epochAtStart = cloudMutationEpoch
                try {
                    val lanIps = MeshConfigCodec.discoverLanIps(sess.virtualCidr)
                    val resp = controlPlaneClient.heartbeat(
                        serverUrl = sess.serverUrl,
                        token = expectedToken,
                        deviceName = sess.deviceName.ifBlank { ControlPlaneClient.defaultDeviceName() },
                        lanIps = lanIps
                    )
                    if (_accountSession.value.token != expectedToken) continue
                    if (epochAtStart != cloudMutationEpoch) continue
                    val visibleDevices = filterRevokingDevices(resp.devices)
                    _accountDevices.value = visibleDevices
                    mergeAccountHostDevices(visibleDevices, selfDeviceId = sess.deviceId)
                } catch (e: CancellationException) {
                    throw e
                } catch (err: ControlPlaneHttpException) {
                    if (err.statusCode == 401) {
                        handleUnauthorizedAccountSession(expectedToken)
                        break
                    }
                } catch (_: Exception) {
                    // Transient network failures will retry on next heartbeat tick
                }
            }
        }
    }

    fun clearFeedback() {
        _feedbackMessage.value = null
    }

    fun postFeedback(msg: String) {
        _feedbackMessage.value = msg
    }

    fun setFilter(f: HostFilter) {
        _filter.value = f
    }

    fun setSearchQuery(q: String) {
        _searchQuery.value = q
    }

    fun setLanguage(lang: AppLanguage) {
        store.setLanguage(lang)
        AppLocalization.setLanguage(lang)
    }

    fun cycleLanguage() {
        val next = when (AppLocalization.language.value) {
            AppLanguage.SYSTEM -> AppLanguage.ZH_HANS
            AppLanguage.ZH_HANS -> AppLanguage.EN
            AppLanguage.EN -> AppLanguage.SYSTEM
        }
        setLanguage(next)
    }

    fun setStreamResolution(preset: StreamResolutionPreset) {
        _streamResolution.value = preset
        store.setStreamResolution(preset)
    }

    fun setStreamRefreshRate(rate: StreamRefreshRate) {
        _streamRefreshRate.value = rate
        store.setStreamRefreshRate(rate)
    }

    fun togglePinned(alias: String) {
        val next = _pinnedAliases.value.toMutableSet()
        if (!next.add(alias)) next.remove(alias)
        _pinnedAliases.value = next
        store.setPinnedAliases(next)
    }

    fun upsertHost(host: SSHHost) {
        val list = _hosts.value.toMutableList()
        val idx = list.indexOfFirst { it.id == host.id }
        if (idx >= 0) list[idx] = host else list.add(host)
        _hosts.value = list
        store.saveHosts(list)
        _snapshots.update { current ->
            val existing = current[host.id]
            current + (host.id to (existing?.copy(host = host) ?: HostSnapshot(host = host)))
        }
        refreshHost(host.id)
    }

    fun isCloudHost(host: SSHHost): Boolean {
        if (host.source == "account" || host.deviceId.isNotBlank()) return true
        val devs = _accountDevices.value
        if (devs.any { d ->
                (d.virtualIp.isNotBlank() && d.virtualIp.equals(host.hostName, ignoreCase = true)) ||
                    (d.deviceName.isNotBlank() && d.deviceName.equals(host.alias, ignoreCase = true))
            }
        ) return true
        val sess = _accountSession.value
        return sess.isLoggedIn && sess.virtualIp.isNotBlank() && sess.virtualIp.equals(host.hostName, ignoreCase = true)
    }

    private fun removeLocalHostArtifacts(target: SSHHost, revokedDeviceId: String = "", revokedVirtualIp: String = "") {
        val nextHosts = _hosts.value.filterNot { it.id == target.id }
        _hosts.value = nextHosts
        store.saveHosts(nextHosts)
        _snapshots.update { it - target.id }

        val nextSunshine = _sunshineConfigs.value.filterNot {
            it.hostAlias.equals(target.alias, ignoreCase = true) ||
                it.address.equals(target.hostName, ignoreCase = true) ||
                (revokedVirtualIp.isNotBlank() && it.address.equals(revokedVirtualIp, ignoreCase = true))
        }
        if (nextSunshine.size != _sunshineConfigs.value.size) {
            _sunshineConfigs.value = nextSunshine
            store.saveSunshineHosts(nextSunshine)
        }

        val syncedIds = store.loadSyncedAccountHostIds()
        if (target.id in syncedIds) {
            store.saveSyncedAccountHostIds(syncedIds - target.id)
        }

        if (revokedDeviceId.isNotBlank() || revokedVirtualIp.isNotBlank()) {
            _accountDevices.value = _accountDevices.value.filterNot { d ->
                (revokedDeviceId.isNotBlank() && d.deviceId.equals(revokedDeviceId, ignoreCase = true)) ||
                    (revokedVirtualIp.isNotBlank() && d.virtualIp.equals(revokedVirtualIp, ignoreCase = true))
            }
        }

        // Stop and remove associated forwards
        val forwardsToStop = _portForwards.value.filter { it.hostAlias.equals(target.alias, ignoreCase = true) }
        forwardsToStop.forEach { sshManager.stopPortForward(it.id) }
        if (forwardsToStop.isNotEmpty()) {
            val remainingForwards = _portForwards.value.filterNot { it.hostAlias.equals(target.alias, ignoreCase = true) }
            _portForwards.value = remainingForwards
            store.savePortForwards(remainingForwards)
            syncForwardService()
        }
    }

    fun deleteHost(hostId: String) {
        val target = _hosts.value.firstOrNull { it.id == hostId } ?: return
        val matchedCloud = _accountDevices.value.firstOrNull { d ->
            (target.deviceId.isNotBlank() && d.deviceId.equals(target.deviceId, ignoreCase = true)) ||
                (d.virtualIp.isNotBlank() && d.virtualIp.equals(target.hostName, ignoreCase = true)) ||
                (d.deviceName.isNotBlank() && d.deviceName.equals(target.alias, ignoreCase = true))
        }
        val isCloud = target.source == "account" || target.deviceId.isNotBlank() || matchedCloud != null

        if (!isCloud) {
            removeLocalHostArtifacts(target)
            return
        }

        val sess = _accountSession.value
        if (!sess.isLoggedIn) {
            postFeedback(
                AppLocalization.t(
                    "未登录账号，无法删除云端设备「${target.alias}」",
                    "Sign in to delete cloud device \"${target.alias}\""
                )
            )
            return
        }

        val devId = target.deviceId.ifBlank { matchedCloud?.deviceId.orEmpty() }
        val virtualIp = matchedCloud?.virtualIp?.ifBlank { target.hostName } ?: target.hostName
        val devName = matchedCloud?.deviceName?.ifBlank { target.alias } ?: target.alias
        val devIdKey = devId.lowercase()
        val ipKey = virtualIp.lowercase()
        if ((devIdKey.isNotBlank() && devIdKey in revokingDeviceIds) ||
            (ipKey.isNotBlank() && ipKey in revokingVirtualIps)
        ) {
            return
        }
        if (devIdKey.isNotBlank()) revokingDeviceIds.add(devIdKey)
        if (ipKey.isNotBlank()) revokingVirtualIps.add(ipKey)

        val expectedToken = sess.token
        viewModelScope.launch {
            try {
                controlPlaneClient.revokeDevice(
                    serverUrl = sess.serverUrl,
                    token = expectedToken,
                    deviceId = devId,
                    virtualIp = virtualIp,
                    deviceName = devName
                )
                cloudMutationEpoch++
                removeLocalHostArtifacts(target, revokedDeviceId = devId, revokedVirtualIp = virtualIp)
                postFeedback(
                    AppLocalization.t(
                        "已删除「${target.alias}」并同步从云端移除",
                        "Deleted \"${target.alias}\" & synced to Cloud"
                    )
                )
            } catch (e: CancellationException) {
                throw e
            } catch (err: ControlPlaneHttpException) {
                if (err.statusCode == 401) {
                    handleUnauthorizedAccountSession(expectedToken)
                } else {
                    postFeedback(
                        AppLocalization.t(
                            "云端删除「${target.alias}」失败：${err.message}",
                            "Cloud delete failed for \"${target.alias}\": ${err.message}"
                        )
                    )
                }
            } catch (err: Exception) {
                postFeedback(
                    AppLocalization.t(
                        "云端删除「${target.alias}」失败：${err.message}",
                        "Cloud delete failed for \"${target.alias}\": ${err.message}"
                    )
                )
            } finally {
                if (devIdKey.isNotBlank()) revokingDeviceIds.remove(devIdKey)
                if (ipKey.isNotBlank()) revokingVirtualIps.remove(ipKey)
            }
        }
    }

    fun importSshConfigText(rawConfig: String): Int {
        val parsed = SshConfigParser.parseHosts(rawConfig)
        if (parsed.isEmpty()) return 0
        val current = _hosts.value.toMutableList()
        var addedOrUpdated = 0
        for (item in parsed) {
            val idx = current.indexOfFirst { it.alias.equals(item.alias, ignoreCase = true) }
            if (idx >= 0) {
                val old = current[idx]
                current[idx] = item.copy(
                    id = old.id,
                    authType = old.authType,
                    password = old.password,
                    privateKeyName = old.privateKeyName,
                    privateKeyPassphrase = old.privateKeyPassphrase
                )
            } else {
                current.add(item)
            }
            addedOrUpdated++
        }
        _hosts.value = current
        store.saveHosts(current)
        _snapshots.update { map ->
            current.associate { h -> h.id to (map[h.id]?.copy(host = h) ?: HostSnapshot(host = h)) }
        }
        refreshAllHosts()
        return addedOrUpdated
    }

    fun savePrivateKey(name: String, pem: String): String = store.savePrivateKey(name, pem)
    fun listPrivateKeys(): List<String> = store.listPrivateKeys()

    private fun resolveBestLatencyMs(host: SSHHost, measuredRtt: Double): Double {
        val meshPeerLat = MeshRuntimeController.snapshot.value.peers
            .firstOrNull { it.virtualIpv4.equals(host.hostName, ignoreCase = true) }
            ?.latencyMs
            ?.takeIf { it > 0.5 && it < 5_000.0 }
        return if (meshPeerLat != null && (measuredRtt > meshPeerLat * 2.5 || measuredRtt > 500.0)) {
            meshPeerLat
        } else {
            measuredRtt
        }
    }

    fun isSelfHost(host: SSHHost): Boolean {
        val sess = _accountSession.value
        val lower = host.hostName.trim().lowercase()
        if (sess.virtualIp.isNotBlank() && lower == sess.virtualIp.trim().lowercase()) return true
        if (host.proxyJumpAlias.isBlank() && host.port == 22 && (lower == "127.0.0.1" || lower == "localhost" || lower == "::1")) {
            return true
        }
        return false
    }

    fun resolvedPlatform(host: SSHHost): String {
        if (isSelfHost(host)) return "android"
        val dev = _accountDevices.value.firstOrNull {
            (it.virtualIp.isNotBlank() && it.virtualIp.equals(host.hostName, ignoreCase = true)) ||
                it.deviceName.equals(host.alias, ignoreCase = true)
        }
        if (dev != null && dev.platform.isNotBlank()) return dev.platform.lowercase()
        val osName = _snapshots.value[host.id]?.metrics?.os.orEmpty().lowercase()
        return when {
            osName.contains("win") -> "windows"
            osName.contains("mac") || osName.contains("darwin") -> "macos"
            osName.isNotBlank() -> "linux"
            else -> "unknown"
        }
    }

    private suspend fun probeHostSnapshot(host: SSHHost, cur: HostSnapshot): HostSnapshot {
        if (isSelfHost(host)) {
            return cur.copy(
                host = host,
                state = HostConnectionState.ONLINE,
                latencyMs = 0.1,
                errorMessage = null,
                lastUpdatedMs = System.currentTimeMillis()
            )
        }

        val platform = resolvedPlatform(host)
        val meshPeer = MeshRuntimeController.snapshot.value.peers.firstOrNull {
            it.virtualIpv4.equals(host.hostName, ignoreCase = true) ||
                it.hostname.equals(host.alias, ignoreCase = true)
        }
        val knownCfg = sunshineForHost(host)
        val probeAddr = knownCfg?.address?.ifBlank { host.hostName } ?: host.hostName
        val probePort = knownCfg?.httpPort ?: 47989

        // Mobile peers are client-only: never probe SSH or Sunshine
        if (platform == "ios" || platform == "android") {
            val reachable = meshPeer != null || runCatching {
                withContext(Dispatchers.IO) { java.net.InetAddress.getByName(probeAddr).isReachable(1200) }
            }.getOrDefault(false)
            return cur.copy(
                host = host,
                state = if (reachable) HostConnectionState.ONLINE else HostConnectionState.OFFLINE,
                latencyMs = meshPeer?.latencyMs?.takeIf { it > 0.0 } ?: cur.latencyMs,
                errorMessage = if (reachable) null else "Mobile device unreachable",
                lastUpdatedMs = System.currentTimeMillis()
            )
        }

        // Fast TCP preflight on direct connections so Windows hosts without OpenSSH don't stall JSch
        val peerAuthTok = currentPeerAuthToken()
        val savedClientTok = getHostClientToken(host, probeAddr)
        val peerPing = if (peerAuthTok.isNotBlank() && probeAddr.isNotBlank()) {
            peerFileClient.ping(probeAddr, peerAuthTok, clientToken = savedClientTok, timeoutMs = 1100)
        } else null
        val fileAgentReachable = peerPing != null
        val peerHome = peerPing?.home?.takeIf { it.isNotBlank() } ?: cur.peerHomeDirectory

        val sshPortOpen = host.proxyJumpAlias.isNotBlank() || runCatching {
            withContext(Dispatchers.IO) {
                java.net.Socket().use { s ->
                    s.connect(java.net.InetSocketAddress(host.hostName, host.port), if (platform.contains("win")) 900 else 1800)
                }
                true
            }
        }.getOrDefault(false)

        val (sshMetrics, rtt, err) = if (sshPortOpen) {
            refreshSemaphore.withPermit {
                sshManager.collectMetrics(host, _hosts.value)
            }
        } else {
            Triple(null, 0.0, if (platform.contains("win")) "Windows SSH not enabled" else "SSH port ${host.port} unreachable")
        }

        // Issue 6: Fetch live CPU / RAM / Disk / GPU metrics via PeerFS `GET /peer/v1/metrics`
        // when SSH metrics are unavailable (Windows without OpenSSH, or Mac/Linux without SSH credentials).
        val peerMetrics = if (
            sshMetrics == null &&
            peerPing != null &&
            peerAuthTok.isNotBlank() &&
            probeAddr.isNotBlank() &&
            (!peerPing.authRequired || peerPing.authorized)
        ) {
            peerFileClient.getHostMetrics(
                host = probeAddr,
                authToken = peerAuthTok,
                clientToken = savedClientTok,
                timeoutMs = 3000
            )?.toHostMetrics(
                fallbackHostname = peerPing.hostname.ifBlank { host.alias },
                fallbackHome = peerHome.orEmpty()
            )
        } else null

        val resolvedMetrics = sshMetrics ?: peerMetrics
        val sshReachable = sshMetrics != null

        val startNs = System.nanoTime()
        val serverInfo = if (probeAddr.isNotBlank()) {
            runCatching { sunshineClient.fetchServerInfo(probeAddr, probePort) }.getOrNull()
        } else null
        val sunshineBusy = (serverInfo?.currentGame ?: 0) != 0

        val displayRtt = resolveBestLatencyMs(host, rtt)
        if (sshMetrics != null) {
            if (serverInfo != null && serverInfo.pairStatus && knownCfg == null) {
                upsertSunshineConfig(
                    SunshineHostConfig(
                        hostAlias = host.alias,
                        address = probeAddr,
                        httpPort = probePort,
                        httpsPort = serverInfo.httpsPort,
                        serverName = serverInfo.hostname.ifBlank { host.alias },
                        isPaired = true
                    )
                )
            }
            return cur.copy(
                host = host,
                state = HostConnectionState.ONLINE,
                metrics = sshMetrics,
                latencyMs = displayRtt,
                sshReachable = true,
                fileAgentReachable = fileAgentReachable,
                sunshineBusy = sunshineBusy,
                peerHomeDirectory = peerHome,
                errorMessage = null,
                lastUpdatedMs = System.currentTimeMillis()
            )
        }

        // Mode A fallback: Sunshine HTTP/HTTPS reachability (works without SSH)
        if (serverInfo != null) {
            val probeMs = (System.nanoTime() - startNs) / 1_000_000.0
            val bestMs = resolveBestLatencyMs(host, probeMs)
            if (serverInfo.pairStatus && knownCfg == null) {
                upsertSunshineConfig(
                    SunshineHostConfig(
                        hostAlias = host.alias,
                        address = probeAddr,
                        httpPort = probePort,
                        httpsPort = serverInfo.httpsPort,
                        serverName = serverInfo.hostname.ifBlank { host.alias },
                        isPaired = true
                    )
                )
            }
            return cur.copy(
                host = host,
                state = HostConnectionState.ONLINE,
                metrics = resolvedMetrics,
                latencyMs = bestMs,
                sshReachable = sshReachable,
                fileAgentReachable = fileAgentReachable,
                sunshineBusy = sunshineBusy,
                peerHomeDirectory = peerHome,
                errorMessage = null,
                lastUpdatedMs = System.currentTimeMillis()
            )
        }

        // Multi-signal network reachability fallback: Zero-SSH File Agent, EasyTier Mesh peer, or ICMP ping
        val pingOk = fileAgentReachable || meshPeer != null || runCatching {
            withContext(Dispatchers.IO) { java.net.InetAddress.getByName(probeAddr).isReachable(1200) }
        }.getOrDefault(false)
        if (pingOk) {
            val meshLat = meshPeer?.latencyMs?.takeIf { it > 0.0 } ?: cur.latencyMs ?: 1.0
            return cur.copy(
                host = host,
                state = HostConnectionState.ONLINE,
                metrics = resolvedMetrics,
                latencyMs = meshLat,
                sshReachable = sshReachable,
                fileAgentReachable = fileAgentReachable,
                peerHomeDirectory = peerHome,
                errorMessage = null,
                lastUpdatedMs = System.currentTimeMillis()
            )
        }

        return cur.copy(
            host = host,
            state = HostConnectionState.OFFLINE,
            latencyMs = displayRtt.takeIf { it > 0.0 } ?: cur.latencyMs,
            sshReachable = false,
            fileAgentReachable = false,
            peerHomeDirectory = peerHome,
            errorMessage = err ?: "Offline",
            lastUpdatedMs = System.currentTimeMillis()
        )
    }

    private fun commitSnapshot(hostId: String, candidate: HostSnapshot) {
        var needsConfirmReprobe = false
        _snapshots.update { map ->
            val prev = map[hostId]
            val wasOnline = prev?.state == HostConnectionState.ONLINE
            val resolved = if (candidate.state == HostConnectionState.OFFLINE && wasOnline) {
                val misses = (consecutiveOfflineMisses[hostId] ?: 0) + 1
                consecutiveOfflineMisses[hostId] = misses
                if (misses < 2) {
                    needsConfirmReprobe = true
                    prev!!.copy(
                        host = candidate.host,
                        lastUpdatedMs = candidate.lastUpdatedMs
                    )
                } else {
                    consecutiveFileAgentMisses[hostId] = 0
                    candidate.copy(metrics = candidate.metrics ?: prev?.metrics)
                }
            } else if (candidate.state == HostConnectionState.ONLINE) {
                consecutiveOfflineMisses[hostId] = 0
                val keptFileAgent = if (candidate.fileAgentReachable) {
                    consecutiveFileAgentMisses[hostId] = 0
                    true
                } else if (prev?.fileAgentReachable == true) {
                    val fMiss = (consecutiveFileAgentMisses[hostId] ?: 0) + 1
                    consecutiveFileAgentMisses[hostId] = fMiss
                    fMiss < 2
                } else {
                    false
                }
                candidate.copy(
                    sshReachable = candidate.sshReachable || (candidate.metrics == null && prev?.sshReachable == true),
                    fileAgentReachable = keptFileAgent,
                    metrics = candidate.metrics ?: prev?.metrics
                )
            } else {
                consecutiveOfflineMisses[hostId] = 0
                consecutiveFileAgentMisses[hostId] = 0
                candidate
            }
            map + (hostId to resolved)
        }
        if (needsConfirmReprobe && pendingConfirmReprobes.add(hostId)) {
            viewModelScope.launch {
                delay(2_000L)
                pendingConfirmReprobes.remove(hostId)
                refreshHost(hostId)
            }
        }
    }

    fun refreshHost(hostId: String) {
        val host = _hosts.value.firstOrNull { it.id == hostId } ?: return
        viewModelScope.launch {
            // Never interrupt an already-known online or offline host into CHECKING ("pending").
            _snapshots.update { map ->
                val cur = map[hostId] ?: HostSnapshot(host = host)
                val nextState = if (cur.state == HostConnectionState.IDLE) HostConnectionState.CHECKING else cur.state
                map + (hostId to cur.copy(host = host, state = nextState))
            }
            val current = _snapshots.value[hostId] ?: HostSnapshot(host = host)
            val updated = probeHostSnapshot(host, current)
            commitSnapshot(hostId, updated)
        }
    }

    fun refreshAllHosts() {
        val list = _hosts.value
        if (list.isEmpty()) return
        if (isRefreshingAllHosts) return
        viewModelScope.launch {
            isRefreshingAllHosts = true
            try {
                val jobs = list.map { host ->
                    launch {
                        _snapshots.update { map ->
                            val cur = map[host.id] ?: HostSnapshot(host = host)
                            val nextState = if (cur.state == HostConnectionState.IDLE) HostConnectionState.CHECKING else cur.state
                            map + (host.id to cur.copy(host = host, state = nextState))
                        }
                        val current = _snapshots.value[host.id] ?: HostSnapshot(host = host)
                        val updated = probeHostSnapshot(host, current)
                        commitSnapshot(host.id, updated)
                    }
                }
                jobs.forEach { it.join() }
            } finally {
                isRefreshingAllHosts = false
            }
        }
    }

    private fun restartAutoRefreshLoop() {
        autoRefreshJob?.cancel()
        val intervalSec = store.getRefreshIntervalSec()
        if (intervalSec <= 0) return
        autoRefreshJob = viewModelScope.launch {
            while (isActive) {
                delay(intervalSec * 1000L)
                if (_hosts.value.isNotEmpty() && !isRefreshingAllHosts) {
                    refreshAllHosts()
                }
            }
        }
    }

    // MARK: - Port Forwards

    fun savePortForward(config: SSHPortForwardConfig) {
        val list = _portForwards.value.toMutableList()
        val idx = list.indexOfFirst { it.id == config.id }
        if (idx >= 0) list[idx] = config else list.add(config)
        _portForwards.value = list
        store.savePortForwards(list)
    }

    fun deletePortForward(id: String) {
        sshManager.stopPortForward(id)
        val next = _portForwards.value.filterNot { it.id == id }
        _portForwards.value = next
        store.savePortForwards(next)
        syncForwardService()
    }

    fun togglePortForward(config: SSHPortForwardConfig, host: SSHHost) {
        if (sshManager.isForwardActive(config.id)) {
            sshManager.stopPortForward(config.id)
            syncForwardService()
            postFeedback(AppLocalization.t("已停止转发: ${config.label}", "Stopped forward: ${config.label}"))
        } else {
            viewModelScope.launch {
                runCatching { sshManager.startPortForward(config, host, _hosts.value) }
                    .onSuccess {
                        syncForwardService()
                        postFeedback(AppLocalization.t("端口转发已开启: ${config.specSummary}", "Forward active: ${config.specSummary}"))
                    }
                    .onFailure {
                        syncForwardService()
                        postFeedback(it.message ?: "Failed to start forward")
                    }
            }
        }
    }

    private fun syncForwardService() {
        val active = sshManager.activeForwardIds()
        _activeForwardIds.value = active
        PortForwardService.update(getApplication(), active.size)
    }

    // MARK: - Sunshine / Moonlight Remote Desktop Pairing & Profiles

    fun sunshineForHost(host: SSHHost): SunshineHostConfig? =
        _sunshineConfigs.value.firstOrNull {
            it.hostAlias.equals(host.alias, ignoreCase = true) ||
                it.address.equals(host.hostName, ignoreCase = true)
        }

    fun upsertSunshineConfig(config: SunshineHostConfig) {
        val list = _sunshineConfigs.value.toMutableList()
        val idx = list.indexOfFirst {
            it.hostAlias.equals(config.hostAlias, ignoreCase = true) ||
                it.address.equals(config.address, ignoreCase = true)
        }
        if (idx >= 0) list[idx] = config else list.add(config)
        _sunshineConfigs.value = list
        store.saveSunshineHosts(list)
    }

    fun removeSunshineConfig(hostAlias: String) {
        val next = _sunshineConfigs.value.filterNot { it.hostAlias.equals(hostAlias, ignoreCase = true) }
        _sunshineConfigs.value = next
        store.saveSunshineHosts(next)
    }

    fun pairWithPin(
        hostAlias: String,
        address: String,
        httpPort: Int,
        pin: String,
        onResult: (Result<SunshineHostConfig>) -> Unit
    ) {
        viewModelScope.launch {
            val res = runCatching { sunshineClient.pairWithPin(hostAlias, address, httpPort, pin) }
            res.onSuccess { cfg ->
                upsertSunshineConfig(cfg)
                postFeedback(AppLocalization.t("PIN 配对成功 (${cfg.address}:${cfg.httpPort})", "PIN paired (${cfg.address}:${cfg.httpPort})"))
            }
            onResult(res)
        }
    }

    fun profileForHost(alias: String): LinuxHostProfile =
        _hostProfiles.value.firstOrNull { it.hostAlias.equals(alias, ignoreCase = true) }
            ?: LinuxHostProfile(hostAlias = alias)

    fun saveAndReconcileHostProfile(
        profile: LinuxHostProfile,
        host: SSHHost,
        onResult: (Result<Boolean>) -> Unit
    ) {
        val list = _hostProfiles.value.toMutableList()
        val idx = list.indexOfFirst { it.hostAlias.equals(profile.hostAlias, ignoreCase = true) }
        if (idx >= 0) list[idx] = profile else list.add(profile)
        _hostProfiles.value = list
        store.saveHostProfiles(list)

        viewModelScope.launch {
            val res = runCatching { hostProfileManager.reconcile(profile, host, _hosts.value) }
            res.onSuccess { restarted ->
                val msg = if (restarted) {
                    AppLocalization.t("配置已同步并重启远端服务", "Profile synced & remote host reloaded")
                } else {
                    AppLocalization.t("配置已写入 ~/.config/nodedeck/host/host.conf", "Profile written to host.conf")
                }
                postFeedback(msg)
            }
            onResult(res)
        }
    }

    override fun onCleared() {
        super.onCleared()
        autoRefreshJob?.cancel()
        accountHeartbeatJob?.cancel()
        sshManager.stopAllPortForwards()
        _activeForwardIds.value = emptySet()
        runCatching { PortForwardService.update(getApplication(), 0) }
    }
}
