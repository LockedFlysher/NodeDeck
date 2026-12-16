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
import com.nodedeck.android.core.WakeOnLan
import com.nodedeck.android.mesh.MeshConfig
import com.nodedeck.android.mesh.MeshConfigCodec
import com.nodedeck.android.mesh.MeshConnectionState
import com.nodedeck.android.mesh.MeshRuntimeController
import com.nodedeck.android.mesh.MeshRuntimeSnapshot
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
        if (trimmed.isNotEmpty() && (trimmed.startsWith("nodedeck://", ignoreCase = true) || trimmed.contains("/collab/") || trimmed.contains("/room/") || trimmed.contains("[nodedeck]["))) {
            _pendingDeepLink.value = trimmed
            if (trimmed.lowercase().contains("collab") || trimmed.uppercase().contains("C-")) {
                _showRemoteAssist.value = true
            } else {
                _showCoopRooms.value = true
            }
        }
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
            } else {
                onAuthorized()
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

    private val _refreshIntervalSec = MutableStateFlow(store.getRefreshIntervalSec())

    private val _isRefreshingAll = MutableStateFlow(false)
    val isRefreshingAll: StateFlow<Boolean> = _isRefreshingAll.asStateFlow()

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
            delay(5_000L)
            checkForUpdates(userInitiated = false)
        }
    }

    fun currentVersionName(): String = AppUpdater.currentAppVersion(app)

    fun checkForUpdates(userInitiated: Boolean = true) {
        if (_updateState.value.isBusy) return
        viewModelScope.launch {
            if (userInitiated || _updateState.value is AppUpdateState.Idle) {
                _updateState.value = AppUpdateState.Checking
            }
            try {
                val cur = AppUpdater.currentAppVersion(app)
                val info = AppUpdater.checkLatestRelease(cur)
                _updateState.value = if (info != null) {
                    AppUpdateState.Available(info)
                } else {
                    AppUpdateState.UpToDate(cur)
                }
            } catch (e: Exception) {
                if (userInitiated) {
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
        _updateState.value = AppUpdateState.Downloading(info, 0L, info.assetSizeBytes)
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
                        "请在系统设置中允许 NodeDeck 安装应用，返回后点击「立即安装」即可升级",
                        "Enable 'Install unknown apps' for NodeDeck, then return and tap Install"
                    )
                }
            } catch (_: kotlinx.coroutines.CancellationException) {
                _updateState.value = AppUpdateState.Available(info)
            } catch (e: Exception) {
                _updateState.value = AppUpdateState.Error(e.message ?: "Download failed")
            }
        }
    }

    fun installDownloadedApk() {
        val st = _updateState.value as? AppUpdateState.ReadyToInstall ?: return
        val launched = AppUpdater.triggerApkInstall(app, st.apkFile)
        if (!launched) {
            _feedbackMessage.value = AppLocalization.t(
                "请在系统设置中允许 NodeDeck 安装应用，返回后再次点击安装",
                "Enable 'Install unknown apps' for NodeDeck, then tap Install again"
            )
        }
    }

    fun cancelUpdateDownload() {
        updateDownloadJob?.cancel()
        updateDownloadJob = null
        val info = _updateState.value.availableInfo
        if (info != null) {
            _updateState.value = AppUpdateState.Available(info)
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
        val loadedHosts = store.loadHosts()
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
        viewModelScope.launch {
            runCatching {
                val lanIps = MeshConfigCodec.discoverLanIps(sess.virtualCidr)
                val resp = controlPlaneClient.heartbeat(
                    serverUrl = sess.serverUrl,
                    token = expectedToken,
                    deviceName = sess.deviceName.ifBlank { ControlPlaneClient.defaultDeviceName() },
                    lanIps = lanIps
                )
                // Guard against concurrent logout or account switch while heartbeat was in flight
                if (_accountSession.value.token != expectedToken) return@runCatching
                applyControlPlaneAuth(sess.serverUrl, resp, keepToken = expectedToken)
            }.onFailure { err ->
                postFeedback(err.message ?: "Account sync failed")
            }
        }
    }

    fun logoutAccount() {
        val sess = _accountSession.value
        val prevDevices = _accountDevices.value
        accountHeartbeatJob?.cancel()
        accountHeartbeatJob = null
        MeshRuntimeController.stop(getApplication())
        val cleared = AccountSession(serverUrl = sess.serverUrl.ifBlank { ControlPlaneClient.DEFAULT_SERVER_URL })
        _accountSession.value = cleared
        _accountDevices.value = emptyList()
        store.saveAccountSession(cleared)
        store.saveMeshConfig(MeshConfig())
        store.clearAllRememberedHostTokens()
        purgeSyncedAccountHosts(prevDevices)
        viewModelScope.launch {
            if (sess.isLoggedIn) {
                controlPlaneClient.logout(sess.serverUrl, sess.token)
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
    }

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
        _accountSession.value = session
        _accountDevices.value = resp.devices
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

        // Upload this phone's public Moonlight client cert AND local SSH public key so all user's hosts auto-trust it
        if (token.isNotBlank()) {
            val devName = session.deviceName.ifBlank { ControlPlaneClient.defaultDeviceName() }
            runCatching {
                val (uid, certPem) = withContext(Dispatchers.IO) { sunshineClient.getPublicIdentity() }
                controlPlaneClient.registerClientCert(
                    serverUrl = session.serverUrl,
                    token = token,
                    deviceName = devName,
                    uniqueId = uid,
                    certPem = certPem
                )
            }
            runCatching {
                val sshPub = withContext(Dispatchers.IO) { sshManager.ensureLocalSshPublicKey("nodedeck-$devName") }
                if (!sshPub.isNullOrBlank()) {
                    controlPlaneClient.registerSshPublicKey(
                        serverUrl = session.serverUrl,
                        token = token,
                        deviceName = devName,
                        publicKey = sshPub
                    )
                }
            }
        }

        // Auto-sync host devices from this account into SSH host list + Sunshine remote desktop configs
        mergeAccountHostDevices(resp.devices, selfDeviceId = session.deviceId)
        startAccountHeartbeatLoop()
    }

    private fun mergeAccountHostDevices(devices: List<ControlPlaneDevice>, selfDeviceId: String) {
        val desktopPlatforms = setOf("linux", "macos", "windows")
        // Sort so online devices are applied last and always overwrite stale offline duplicates with the same name
        val hostDevices = devices
            .filter {
                it.deviceId != selfDeviceId &&
                    (it.role == "host" || it.role == "both" || it.platform.lowercase() in desktopPlatforms) &&
                    it.virtualIp.isNotBlank()
            }
            .sortedWith(compareBy<ControlPlaneDevice> { it.online }.thenBy { it.lastSeen })

        val prevSyncedIds = store.loadSyncedAccountHostIds()
        val nextHosts = _hosts.value.toMutableList()
        val nextSunshine = _sunshineConfigs.value.toMutableList()
        val defaultKey = store.listPrivateKeys().firstOrNull { it == "id_ed25519" || it == "id_rsa" }.orEmpty()
        val activeSyncedIds = mutableSetOf<String>()
        val activeAliasesLower = hostDevices.map { it.deviceName.lowercase() }.toSet()
        val activeIpsLower = hostDevices.map { it.virtualIp.lowercase() }.toSet()

        // First prune any previously cloud-synced hosts that are no longer in the current account's device list
        val staleSynced = nextHosts.filter { h ->
            h.id in prevSyncedIds &&
                h.alias.lowercase() !in activeAliasesLower &&
                h.hostName.lowercase() !in activeIpsLower
        }
        val staleIds = staleSynced.map { it.id }.toSet()
        val staleAliases = staleSynced.map { it.alias.lowercase() }.toSet()
        nextHosts.removeAll { it.id in staleIds }
        nextSunshine.removeAll { it.hostAlias.lowercase() in staleAliases }

        for (dev in hostDevices) {
            val idx = nextHosts.indexOfFirst {
                it.alias.equals(dev.deviceName, ignoreCase = true) ||
                    it.hostName.equals(dev.virtualIp, ignoreCase = true)
            }
            if (idx >= 0) {
                val old = nextHosts[idx]
                val updated = old.copy(
                    alias = if (old.id in prevSyncedIds) dev.deviceName else old.alias,
                    hostName = dev.virtualIp,
                    user = dev.sshUser.ifBlank { old.user },
                    port = if (dev.sshPort > 0) dev.sshPort else old.port
                )
                nextHosts[idx] = updated
                if (old.id in prevSyncedIds) activeSyncedIds.add(updated.id)
            } else {
                val created = SSHHost(
                    alias = dev.deviceName,
                    hostName = dev.virtualIp,
                    user = dev.sshUser.ifBlank { "root" },
                    port = if (dev.sshPort > 0) dev.sshPort else 22,
                    authType = if (defaultKey.isNotBlank()) SSHAuthType.PRIVATE_KEY else SSHAuthType.PASSWORD,
                    privateKeyName = defaultKey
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
                runCatching {
                    val lanIps = MeshConfigCodec.discoverLanIps(sess.virtualCidr)
                    val resp = controlPlaneClient.heartbeat(
                        serverUrl = sess.serverUrl,
                        token = expectedToken,
                        deviceName = sess.deviceName.ifBlank { ControlPlaneClient.defaultDeviceName() },
                        lanIps = lanIps
                    )
                    if (_accountSession.value.token != expectedToken) return@runCatching
                    _accountDevices.value = resp.devices
                    mergeAccountHostDevices(resp.devices, selfDeviceId = sess.deviceId)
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
        val devs = _accountDevices.value
        if (devs.any { d ->
                (d.virtualIp.isNotBlank() && d.virtualIp.equals(host.hostName, ignoreCase = true)) ||
                    (d.deviceName.isNotBlank() && d.deviceName.equals(host.alias, ignoreCase = true))
            }
        ) return true
        val sess = _accountSession.value
        return sess.isLoggedIn && sess.virtualIp.isNotBlank() && sess.virtualIp.equals(host.hostName, ignoreCase = true)
    }

    fun deleteHost(hostId: String) {
        val target = _hosts.value.firstOrNull { it.id == hostId } ?: return
        val matchedCloud = _accountDevices.value.firstOrNull { d ->
            (d.virtualIp.isNotBlank() && d.virtualIp.equals(target.hostName, ignoreCase = true)) ||
                (d.deviceName.isNotBlank() && d.deviceName.equals(target.alias, ignoreCase = true))
        }
        val nextHosts = _hosts.value.filterNot { it.id == hostId }
        _hosts.value = nextHosts
        store.saveHosts(nextHosts)
        _snapshots.update { it - hostId }

        // Stop and remove associated forwards
        val forwardsToStop = _portForwards.value.filter { it.hostAlias == target.alias }
        forwardsToStop.forEach { sshManager.stopPortForward(it.id) }
        if (forwardsToStop.isNotEmpty()) {
            val remainingForwards = _portForwards.value.filterNot { it.hostAlias == target.alias }
            _portForwards.value = remainingForwards
            store.savePortForwards(remainingForwards)
            syncForwardService()
        }

        val sess = _accountSession.value
        if (matchedCloud != null && sess.isLoggedIn) {
            _accountDevices.value = _accountDevices.value.filterNot { it.deviceId == matchedCloud.deviceId }
            viewModelScope.launch {
                runCatching {
                    controlPlaneClient.revokeDevice(
                        serverUrl = sess.serverUrl,
                        token = sess.token,
                        deviceId = matchedCloud.deviceId,
                        virtualIp = matchedCloud.virtualIp,
                        deviceName = matchedCloud.deviceName
                    )
                }.onSuccess {
                    _feedbackMessage.value = AppLocalization.t(
                        "已删除「${target.alias}」并同步从云端移除",
                        "Deleted \"${target.alias}\" & synced to Cloud",
                        AppLocalization.language.value
                    )
                }.onFailure { err ->
                    _feedbackMessage.value = AppLocalization.t(
                        "本地已移除，云端删除失败：${err.message}",
                        "Local removed; cloud revoke failed: ${err.message}",
                        AppLocalization.language.value
                    )
                }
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
        val peerPing = if (peerAuthTok.isNotBlank() && probeAddr.isNotBlank()) {
            peerFileClient.ping(probeAddr, peerAuthTok, timeoutMs = 1100)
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

        val (metrics, rtt, err) = if (sshPortOpen) {
            refreshSemaphore.withPermit {
                sshManager.collectMetrics(host, _hosts.value)
            }
        } else {
            Triple(null, 0.0, if (platform.contains("win")) "Windows SSH not enabled" else "SSH port ${host.port} unreachable")
        }
        val startNs = System.nanoTime()
        val serverInfo = if (probeAddr.isNotBlank()) {
            runCatching { sunshineClient.fetchServerInfo(probeAddr, probePort) }.getOrNull()
        } else null
        val sunshineBusy = (serverInfo?.currentGame ?: 0) != 0

        val displayRtt = resolveBestLatencyMs(host, rtt)
        if (metrics != null) {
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
                metrics = metrics,
                latencyMs = displayRtt,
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
                latencyMs = bestMs,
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
                latencyMs = meshLat,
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
        if (_isRefreshingAll.value) return
        viewModelScope.launch {
            _isRefreshingAll.value = true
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
                _isRefreshingAll.value = false
            }
        }
    }

    private fun restartAutoRefreshLoop() {
        autoRefreshJob?.cancel()
        val intervalSec = _refreshIntervalSec.value
        if (intervalSec <= 0) return
        autoRefreshJob = viewModelScope.launch {
            while (isActive) {
                delay(intervalSec * 1000L)
                if (_hosts.value.isNotEmpty() && !_isRefreshingAll.value) {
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

    fun pairViaAccount(
        host: SSHHost,
        onResult: (Result<SunshineHostConfig>) -> Unit
    ) {
        viewModelScope.launch {
            val res = runCatching {
                val sess = _accountSession.value
                if (!sess.isLoggedIn) {
                    throw IllegalStateException(
                        AppLocalization.t(
                            "请先登录 NodeDeck 账号后再使用账号一键激活。",
                            "Please sign in to your NodeDeck account first."
                        )
                    )
                }

                // 1. Always ensure this phone's Moonlight client cert is registered in the control plane
                val devName = sess.deviceName.ifBlank { ControlPlaneClient.defaultDeviceName() }
                val (uid, certPem) = withContext(Dispatchers.IO) { sunshineClient.getPublicIdentity() }
                controlPlaneClient.registerClientCert(
                    serverUrl = sess.serverUrl,
                    token = sess.token,
                    deviceName = devName,
                    uniqueId = uid,
                    certPem = certPem
                )

                // 2. Broadcast LAN Wake-on-LAN magic packets (for S3/Modern-Standby hosts on the same LAN)
                val matchedDev = _accountDevices.value.firstOrNull {
                    it.virtualIp.equals(host.hostName, ignoreCase = true) ||
                        it.deviceName.equals(host.alias, ignoreCase = true)
                }
                val wolMacs = matchedDev?.macAddresses.orEmpty()
                val wolLanIps = matchedDev?.lanIps.orEmpty()
                if (wolMacs.isNotEmpty()) {
                    withContext(Dispatchers.IO) {
                        WakeOnLan.sendMagicPackets(wolMacs, wolLanIps)
                    }
                }

                // 3. Dispatch activate_host command to target PC under the same account (zero SSH, zero sudo, zero PIN)
                val act = controlPlaneClient.activateDevice(
                    serverUrl = sess.serverUrl,
                    token = sess.token,
                    targetDeviceId = matchedDev?.deviceId.orEmpty(),
                    targetIp = host.hostName,
                    targetName = host.alias,
                    action = "activate_host"
                )

                val addr = act.targetDevice.virtualIp.ifBlank { host.hostName }
                var httpPort = if (act.targetDevice.sunshineHttpPort > 0) act.targetDevice.sunshineHttpPort else 47989
                var httpsPort = if (act.targetDevice.sunshineHttpsPort > 0) act.targetDevice.sunshineHttpsPort else (httpPort - 5).coerceAtLeast(1)
                var completed = false

                // 4. Wait up to 24 seconds for the target PC to resume from sleep/display-off, wake display & start host
                for (attempt in 0 until 24) {
                    delay(1_000L)
                    if (attempt == 2 && wolMacs.isNotEmpty()) {
                        withContext(Dispatchers.IO) {
                            WakeOnLan.sendMagicPackets(wolMacs, wolLanIps)
                        }
                    }
                    val st = runCatching {
                        controlPlaneClient.getCommandStatus(sess.serverUrl, sess.token, act.commandId)
                    }.getOrNull()
                    if (st != null) {
                        when (st.status) {
                            "done" -> {
                                st.result.sunshineHttpPort?.takeIf { it > 0 }?.let { httpPort = it }
                                st.result.sunshineHttpsPort?.takeIf { it > 0 }?.let { httpsPort = it }
                                completed = true
                                break
                            }
                            "failed" -> {
                                throw IllegalStateException(
                                    st.result.error?.takeIf { it.isNotBlank() }
                                        ?: AppLocalization.t("目标设备执行远控激活失败", "Target device failed to activate remote host")
                                )
                            }
                        }
                    }
                }

                // 4. Fallback verification: if command timed out, check if Sunshine is already directly reachable & paired
                if (!completed) {
                    val info = runCatching { sunshineClient.fetchServerInfo(addr, httpPort) }.getOrNull()
                    if (info != null && info.pairStatus) {
                        httpsPort = info.httpsPort
                    } else {
                        throw IllegalStateException(
                            AppLocalization.t(
                                "已发送激活指令，但目标设备 16 秒内未响应。请确认电脑端 NodeDeck 已打开并登录同一账号（${sess.username}）。",
                                "Activation command sent, but target device did not respond within 16s. Ensure NodeDeck is running and signed in to ${sess.username} on that PC."
                            )
                        )
                    }
                }

                val cfg = SunshineHostConfig(
                    hostAlias = host.alias,
                    address = addr,
                    httpPort = httpPort,
                    httpsPort = httpsPort,
                    serverName = act.targetDevice.deviceName.ifBlank { host.alias },
                    isPaired = true
                )
                upsertSunshineConfig(cfg)
                refreshHost(host.id)
                syncAccountState()
                postFeedback(
                    AppLocalization.t(
                        "账号一键激活配对成功 (${cfg.address}:${cfg.httpPort})",
                        "Account 1-tap activation succeeded (${cfg.address}:${cfg.httpPort})"
                    )
                )
                cfg
            }
            onResult(res)
        }
    }

    fun pairZeroPinViaSsh(
        host: SSHHost,
        httpPort: Int,
        onResult: (Result<SunshineHostConfig>) -> Unit
    ) {
        viewModelScope.launch {
            val res = runCatching { sunshineClient.pairViaSsh(host, _hosts.value, httpPort) }
            res.onSuccess { cfg ->
                upsertSunshineConfig(cfg)
                postFeedback(AppLocalization.t("SSH 免 PIN 配对成功 (${cfg.address}:${cfg.httpPort})", "Zero-PIN SSH paired (${cfg.address}:${cfg.httpPort})"))
            }
            onResult(res)
        }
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
    }
}
