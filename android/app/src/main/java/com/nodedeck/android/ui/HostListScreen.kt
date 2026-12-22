package com.nodedeck.android.ui

import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.animation.core.tween
import androidx.compose.ui.draw.alpha
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.ScreenShare
import androidx.compose.material.icons.filled.Add
import androidx.compose.material.icons.filled.BrightnessAuto
import androidx.compose.material.icons.filled.ChevronRight
import androidx.compose.material.icons.filled.Close
import androidx.compose.material.icons.filled.Computer
import androidx.compose.material.icons.filled.DarkMode
import androidx.compose.material.icons.filled.Description
import androidx.compose.material.icons.filled.DesktopWindows
import androidx.compose.material.icons.filled.Dns
import androidx.compose.material.icons.filled.FileDownload
import androidx.compose.material.icons.filled.FolderOpen
import androidx.compose.material.icons.filled.Groups
import androidx.compose.material.icons.filled.Language
import androidx.compose.material.icons.filled.LaptopMac
import androidx.compose.material.icons.filled.LightMode
import androidx.compose.material.icons.filled.Memory
import androidx.compose.material.icons.filled.PhoneAndroid
import androidx.compose.material.icons.filled.PhoneIphone
import androidx.compose.material.icons.filled.PushPin
import androidx.compose.material.icons.filled.Search
import androidx.compose.material.icons.filled.Settings
import androidx.compose.material.icons.filled.Shield
import androidx.compose.material.icons.filled.SwapHoriz
import androidx.compose.material.icons.filled.SystemUpdateAlt
import androidx.compose.material.icons.filled.Terminal
import androidx.compose.material.icons.outlined.PushPin
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Badge
import androidx.compose.material3.BadgedBox
import androidx.compose.material3.Button
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.NavigationBar
import androidx.compose.material3.NavigationBarItem
import androidx.compose.material3.NavigationBarItemDefaults
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Scaffold
import androidx.compose.material3.SnackbarHost
import androidx.compose.material3.SnackbarHostState
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TopAppBar
import androidx.compose.material3.TopAppBarDefaults
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.ui.platform.LocalUriHandler
import com.nodedeck.android.core.AppUpdateState
import com.nodedeck.android.core.AppUpdater
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.nodedeck.android.core.AppLanguage
import com.nodedeck.android.core.AppLocalization
import com.nodedeck.android.core.DisplayFormat
import com.nodedeck.android.core.HostConnectionState
import com.nodedeck.android.core.HostFilter
import com.nodedeck.android.core.HostSnapshot
import com.nodedeck.android.core.SSHHost
import com.nodedeck.android.core.SunshineHostConfig
import com.nodedeck.android.mesh.MeshConnectionState
import com.nodedeck.android.mesh.MeshPeerStatus
import com.nodedeck.android.ui.theme.AppThemeMode
import com.nodedeck.android.ui.theme.NodeDeckColors
import kotlin.math.roundToInt

private enum class HomeBottomTab {
    HOSTS,
    COLLAB,
    SETTINGS
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun HostListScreen(
    viewModel: MainViewModel,
    onSelectHost: (SSHHost) -> Unit,
    onQuickTerminal: (SSHHost) -> Unit,
    onQuickFiles: (SSHHost) -> Unit,
    onQuickStream: (SSHHost, SunshineHostConfig) -> Unit,
    onAddHost: () -> Unit,
    onImportSshConfig: () -> Unit,
    onOpenAccount: () -> Unit,
    onOpenGuide: () -> Unit,
    themeMode: AppThemeMode = AppThemeMode.SYSTEM,
    onCycleTheme: () -> Unit = {}
) {
    val lang by AppLocalization.language.collectAsState()
    val hosts by viewModel.hosts.collectAsState()
    val snapshots by viewModel.snapshots.collectAsState()
    val sunshineConfigs by viewModel.sunshineConfigs.collectAsState()
    val pinnedAliases by viewModel.pinnedAliases.collectAsState()
    val filter by viewModel.filter.collectAsState()
    val searchQuery by viewModel.searchQuery.collectAsState()
    val feedback by viewModel.feedbackMessage.collectAsState()
    val accountSession by viewModel.accountSession.collectAsState()
    val meshSnapshot by viewModel.meshSnapshot.collectAsState()
    val updateState by viewModel.updateState.collectAsState()
    var showUpdateDialog by remember { mutableStateOf(false) }
    var activeTab by rememberSaveable { mutableStateOf(HomeBottomTab.HOSTS) }

    val snackbarHostState = remember { SnackbarHostState() }
    LaunchedEffect(feedback) {
        feedback?.let {
            snackbarHostState.showSnackbar(it)
            viewModel.clearFeedback()
        }
    }

    val isHostPaired: (SSHHost) -> Boolean = remember(sunshineConfigs) {
        { host ->
            sunshineConfigs.any {
                it.isPaired && (
                    it.hostAlias.equals(host.alias, ignoreCase = true) ||
                        it.address.equals(host.hostName, ignoreCase = true)
                    )
            }
        }
    }
    val onlineCount = hosts.count { viewModel.isSelfHost(it) || snapshots[it.id]?.state == HostConnectionState.ONLINE }
    val pairedCount = hosts.count { isHostPaired(it) }
    val gpuCount = snapshots.values.count { it.metrics?.gpus?.isNotEmpty() == true }
    val filteredHosts = remember(hosts, snapshots, sunshineConfigs, pinnedAliases, filter, searchQuery) {
        hosts.filter { host ->
            val snap = snapshots[host.id]
            val matchesFilter = when (filter) {
                HostFilter.ALL -> true
                HostFilter.ONLINE -> viewModel.isSelfHost(host) || snap?.state == HostConnectionState.ONLINE
                HostFilter.PAIRED -> isHostPaired(host)
                HostFilter.GPU -> (snap?.metrics?.gpus?.isNotEmpty() == true)
            }
            val q = searchQuery.trim().lowercase()
            val matchesQuery = q.isEmpty() ||
                host.alias.lowercase().contains(q) ||
                host.hostName.lowercase().contains(q) ||
                host.user.lowercase().contains(q)
            matchesFilter && matchesQuery
        }.sortedWith(
            compareByDescending<SSHHost> { host ->
                viewModel.isSelfHost(host) || snapshots[host.id]?.state == HostConnectionState.ONLINE
            }
                .thenByDescending { pinnedAliases.contains(it.alias) }
                .thenBy { it.alias.lowercase() }
        )
    }

    Scaffold(
        containerColor = MaterialTheme.colorScheme.background,
        snackbarHost = { SnackbarHost(snackbarHostState) },
        topBar = {
            TopAppBar(
                colors = TopAppBarDefaults.topAppBarColors(
                    containerColor = MaterialTheme.colorScheme.background,
                    scrolledContainerColor = MaterialTheme.colorScheme.background
                ),
                title = {
                    when (activeTab) {
                        HomeBottomTab.HOSTS -> Row(
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.spacedBy(10.dp)
                        ) {
                            Surface(
                                shape = RoundedCornerShape(9.dp),
                                color = MaterialTheme.colorScheme.primary,
                                modifier = Modifier.size(32.dp)
                            ) {
                                Box(contentAlignment = Alignment.Center) {
                                    Icon(
                                        imageVector = Icons.Default.Terminal,
                                        contentDescription = null,
                                        tint = MaterialTheme.colorScheme.onPrimary,
                                        modifier = Modifier.size(18.dp)
                                    )
                                }
                            }
                            Column {
                                Text(
                                    text = "NodeDeck",
                                    style = MaterialTheme.typography.titleMedium.copy(fontWeight = FontWeight.Bold),
                                    maxLines = 1,
                                    softWrap = false,
                                    overflow = TextOverflow.Ellipsis
                                )
                                Row(
                                    verticalAlignment = Alignment.CenterVertically,
                                    horizontalArrangement = Arrangement.spacedBy(5.dp)
                                ) {
                                    Box(
                                        modifier = Modifier
                                            .size(6.dp)
                                            .clip(CircleShape)
                                            .background(if (onlineCount > 0) NodeDeckColors.Online else MaterialTheme.colorScheme.outline)
                                    )
                                    Text(
                                        text = "${onlineCount}/${hosts.size} ${AppLocalization.t("在线", "online", lang)}",
                                        style = MaterialTheme.typography.labelSmall,
                                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                                        maxLines = 1,
                                        softWrap = false,
                                        overflow = TextOverflow.Ellipsis
                                    )
                                }
                            }
                        }

                        HomeBottomTab.COLLAB -> Text(
                            text = AppLocalization.t("联机与协助", "Co-op & Assist", lang),
                            style = MaterialTheme.typography.titleLarge.copy(fontWeight = FontWeight.Bold),
                            maxLines = 1
                        )

                        HomeBottomTab.SETTINGS -> Text(
                            text = AppLocalization.t("我的与设置", "Settings & Account", lang),
                            style = MaterialTheme.typography.titleLarge.copy(fontWeight = FontWeight.Bold),
                            maxLines = 1
                        )
                    }
                },
                actions = {
                    if (activeTab == HomeBottomTab.HOSTS) {
                        Surface(
                            shape = RoundedCornerShape(10.dp),
                            color = MaterialTheme.colorScheme.primary,
                            modifier = Modifier
                                .padding(end = 12.dp)
                                .size(34.dp)
                                .clip(RoundedCornerShape(10.dp))
                                .clickable(onClick = onAddHost)
                        ) {
                            Box(contentAlignment = Alignment.Center) {
                                Icon(
                                    imageVector = Icons.Default.Add,
                                    contentDescription = "Add Host",
                                    tint = MaterialTheme.colorScheme.onPrimary,
                                    modifier = Modifier.size(20.dp)
                                )
                            }
                        }
                    }
                }
            )
        },
        bottomBar = {
            NavigationBar(
                containerColor = MaterialTheme.colorScheme.surface,
                tonalElevation = 0.dp
            ) {
                NavigationBarItem(
                    selected = activeTab == HomeBottomTab.HOSTS,
                    onClick = { activeTab = HomeBottomTab.HOSTS },
                    icon = {
                        Icon(
                            imageVector = Icons.Default.Computer,
                            contentDescription = null
                        )
                    },
                    label = {
                        Text(
                            text = AppLocalization.t("设备", "Devices", lang),
                            maxLines = 1,
                            softWrap = false
                        )
                    },
                    colors = NavigationBarItemDefaults.colors(
                        selectedIconColor = MaterialTheme.colorScheme.primary,
                        selectedTextColor = MaterialTheme.colorScheme.primary,
                        indicatorColor = MaterialTheme.colorScheme.primary.copy(alpha = 0.14f)
                    )
                )
                NavigationBarItem(
                    selected = activeTab == HomeBottomTab.COLLAB,
                    onClick = { activeTab = HomeBottomTab.COLLAB },
                    icon = {
                        Icon(
                            imageVector = Icons.Default.Groups,
                            contentDescription = null
                        )
                    },
                    label = {
                        Text(
                            text = AppLocalization.t("联机协助", "Co-op", lang),
                            maxLines = 1,
                            softWrap = false
                        )
                    },
                    colors = NavigationBarItemDefaults.colors(
                        selectedIconColor = MaterialTheme.colorScheme.primary,
                        selectedTextColor = MaterialTheme.colorScheme.primary,
                        indicatorColor = MaterialTheme.colorScheme.primary.copy(alpha = 0.14f)
                    )
                )
                NavigationBarItem(
                    selected = activeTab == HomeBottomTab.SETTINGS,
                    onClick = { activeTab = HomeBottomTab.SETTINGS },
                    icon = {
                        BadgedBox(
                            badge = {
                                if (updateState.availableInfo != null) {
                                    Badge(containerColor = NodeDeckColors.Online)
                                }
                            }
                        ) {
                            Icon(
                                imageVector = Icons.Default.Settings,
                                contentDescription = null
                            )
                        }
                    },
                    label = {
                        Text(
                            text = AppLocalization.t("我的", "Me", lang),
                            maxLines = 1,
                            softWrap = false
                        )
                    },
                    colors = NavigationBarItemDefaults.colors(
                        selectedIconColor = MaterialTheme.colorScheme.primary,
                        selectedTextColor = MaterialTheme.colorScheme.primary,
                        indicatorColor = MaterialTheme.colorScheme.primary.copy(alpha = 0.14f)
                    )
                )
            }
        }
    ) { padding ->
        when (activeTab) {
            HomeBottomTab.COLLAB -> {
                CollabHubTabContent(
                    modifier = Modifier
                        .fillMaxSize()
                        .padding(padding),
                    lang = lang,
                    onOpenCoopRooms = { viewModel.openCoopRooms() },
                    onOpenRemoteAssist = { viewModel.openRemoteAssist() }
                )
            }

            HomeBottomTab.SETTINGS -> {
                SettingsHubTabContent(
                    modifier = Modifier
                        .fillMaxSize()
                        .padding(padding),
                    loggedIn = accountSession.isLoggedIn,
                    username = accountSession.username,
                    virtualIp = accountSession.virtualIp,
                    meshState = meshSnapshot.state,
                    peerCount = meshSnapshot.peers.size,
                    currentVersion = viewModel.currentVersionName(),
                    updateState = updateState,
                    lang = lang,
                    themeMode = themeMode,
                    onOpenAccount = onOpenAccount,
                    onCheckUpdates = {
                        showUpdateDialog = true
                        if (updateState.availableInfo == null && !updateState.isBusy) {
                            viewModel.checkForUpdates(userInitiated = true)
                        }
                    },
                    onImportSshConfig = onImportSshConfig,
                    onCycleLanguage = { viewModel.cycleLanguage() },
                    onCycleTheme = onCycleTheme,
                    onOpenGuide = onOpenGuide,
                    onOpenAgreement = { viewModel.openUserAgreement() }
                )
            }

            HomeBottomTab.HOSTS -> Column(
                modifier = Modifier
                    .fillMaxSize()
                    .padding(padding)
                    .padding(horizontal = 14.dp),
                verticalArrangement = Arrangement.spacedBy(10.dp)
            ) {
            // 1. Account & Built-in Mesh Status Strip (1:1 macOS/Windows/Linux sidebar strip)
            MeshAccountStrip(
                loggedIn = accountSession.isLoggedIn,
                username = accountSession.username,
                virtualIp = accountSession.virtualIp,
                meshState = meshSnapshot.state,
                peerCount = meshSnapshot.peers.size,
                lang = lang,
                onClick = onOpenAccount
            )

            // 1b. One-click GitHub Release Update Banner (shown automatically when a newer release exists)
            updateState.availableInfo?.let { info ->
                UpdateBannerStrip(
                    updateState = updateState,
                    latestVersion = info.latestVersion,
                    lang = lang,
                    onClick = { showUpdateDialog = true }
                )
            }

            // 2. Sleek Filled Search Bar
            SleekSearchBar(
                value = searchQuery,
                onValueChange = { viewModel.setSearchQuery(it) },
                placeholder = AppLocalization.t("搜索节点别名、IP 或用户名…", "Search alias, IP, or user…", lang)
            )

            // 3. Precision 4-Pill Segmented Filter Row (1:1 macOS / Windows / iPadOS)
            Surface(
                modifier = Modifier
                    .fillMaxWidth()
                    .height(34.dp),
                shape = RoundedCornerShape(10.dp),
                color = MaterialTheme.colorScheme.surfaceVariant.copy(alpha = 0.7f)
            ) {
                Row(
                    modifier = Modifier
                        .fillMaxSize()
                        .padding(3.dp),
                    horizontalArrangement = Arrangement.spacedBy(2.dp)
                ) {
                    SegmentFilterItem(
                        modifier = Modifier.weight(1f),
                        label = "${AppLocalization.t("全部", "All", lang)} ${hosts.size}",
                        selected = filter == HostFilter.ALL,
                        onClick = { viewModel.setFilter(HostFilter.ALL) }
                    )
                    SegmentFilterItem(
                        modifier = Modifier.weight(1f),
                        label = "${AppLocalization.t("在线", "Online", lang)} $onlineCount",
                        selected = filter == HostFilter.ONLINE,
                        onClick = { viewModel.setFilter(HostFilter.ONLINE) }
                    )
                    SegmentFilterItem(
                        modifier = Modifier.weight(1f),
                        label = "${AppLocalization.t("已配对", "Paired", lang)} $pairedCount",
                        selected = filter == HostFilter.PAIRED,
                        onClick = { viewModel.setFilter(HostFilter.PAIRED) }
                    )
                    SegmentFilterItem(
                        modifier = Modifier.weight(1f),
                        label = if (gpuCount > 0) "GPU $gpuCount" else "GPU",
                        selected = filter == HostFilter.GPU,
                        onClick = { viewModel.setFilter(HostFilter.GPU) }
                    )
                }
            }

            // 4. Host List
            if (hosts.isEmpty()) {
                EmptyHostsView(
                    lang = lang,
                    onAddHost = onAddHost,
                    onImportSshConfig = onImportSshConfig
                )
            } else {
                LazyColumn(
                    modifier = Modifier.fillMaxSize(),
                    verticalArrangement = Arrangement.spacedBy(10.dp),
                    contentPadding = PaddingValues(bottom = 24.dp)
                ) {
                    items(filteredHosts, key = { it.id }) { host ->
                        val snap = snapshots[host.id] ?: HostSnapshot(host = host)
                        val sunshine = sunshineConfigs.firstOrNull {
                            it.hostAlias.equals(host.alias, ignoreCase = true) ||
                                it.address.equals(host.hostName, ignoreCase = true)
                        }
                        val peerLink = meshSnapshot.peers.firstOrNull {
                            it.virtualIpv4.equals(host.hostName, ignoreCase = true) ||
                                it.hostname.equals(host.alias, ignoreCase = true)
                        }
                        val isSelf = viewModel.isSelfHost(host)
                        val isCloud = viewModel.isCloudHost(host)
                        val platform = viewModel.resolvedPlatform(host)
                        val isMobile = platform == "ios" || platform == "android"
                        val isWindows = platform.contains("win")
                        val supportsSsh = !isSelf && !isMobile && (!isWindows || snap.sshReachable)
                        val supportsFiles = !isSelf && !isMobile && (supportsSsh || snap.fileAgentReachable)

                        HostCard(
                            host = host,
                            snapshot = snap,
                            sunshine = sunshine,
                            peerLink = peerLink,
                            platform = platform,
                            isSelf = isSelf,
                            isCloud = isCloud,
                            supportsSsh = supportsSsh,
                            supportsFiles = supportsFiles,
                            isPinned = pinnedAliases.contains(host.alias),
                            lang = lang,
                            onClick = { onSelectHost(host) },
                            onTogglePin = { viewModel.togglePinned(host.alias) },
                            onTerminal = { onQuickTerminal(host) },
                            onFiles = { onQuickFiles(host) },
                            onStream = sunshine?.let { cfg -> { onQuickStream(host, cfg) } }
                        )
                    }
                }
            }
        }
        }
    }

    if (showUpdateDialog) {
        UpdateDialog(
            currentVersion = viewModel.currentVersionName(),
            updateState = updateState,
            lang = lang,
            onDismiss = { showUpdateDialog = false },
            onCheckAgain = { viewModel.checkForUpdates(userInitiated = true) },
            onStartUpdate = { viewModel.startUpdateDownloadAndInstall() },
            onCancelDownload = { viewModel.cancelUpdateDownload() }
        )
    }
}

@Composable
private fun CollabHubTabContent(
    modifier: Modifier = Modifier,
    lang: AppLanguage,
    onOpenCoopRooms: () -> Unit,
    onOpenRemoteAssist: () -> Unit
) {
    Column(
        modifier = modifier
            .verticalScroll(rememberScrollState())
            .padding(horizontal = 14.dp, vertical = 12.dp),
        verticalArrangement = Arrangement.spacedBy(14.dp)
    ) {
        // Section 1: Game Co-op Rooms
        Surface(
            modifier = Modifier.fillMaxWidth(),
            shape = RoundedCornerShape(16.dp),
            color = MaterialTheme.colorScheme.surface,
            border = BorderStroke(0.8.dp, MaterialTheme.colorScheme.outline)
        ) {
            Column(
                modifier = Modifier.padding(16.dp),
                verticalArrangement = Arrangement.spacedBy(12.dp)
            ) {
                Row(
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(12.dp)
                ) {
                    Surface(
                        shape = RoundedCornerShape(12.dp),
                        color = MaterialTheme.colorScheme.primary.copy(alpha = 0.14f),
                        modifier = Modifier.size(44.dp)
                    ) {
                        Box(contentAlignment = Alignment.Center) {
                            Icon(
                                imageVector = Icons.Default.Groups,
                                contentDescription = null,
                                tint = MaterialTheme.colorScheme.primary,
                                modifier = Modifier.size(24.dp)
                            )
                        }
                    }
                    Column(modifier = Modifier.weight(1f)) {
                        Text(
                            text = AppLocalization.t("跨用户游戏联机", "Co-op Game Rooms", lang),
                            style = MaterialTheme.typography.titleMedium.copy(fontWeight = FontWeight.Bold)
                        )
                        Text(
                            text = AppLocalization.t(
                                "与好友组建独立加密虚拟局域网，支持语音开麦与端口映射，免登录即可加入",
                                "Encrypted virtual LAN for Minecraft, Project Zomboid & LAN games with room voice chat",
                                lang
                            ),
                            style = MaterialTheme.typography.bodySmall,
                            color = MaterialTheme.colorScheme.onSurfaceVariant
                        )
                    }
                }
                Button(
                    onClick = onOpenCoopRooms,
                    modifier = Modifier.fillMaxWidth(),
                    shape = RoundedCornerShape(11.dp)
                ) {
                    Icon(Icons.Default.Groups, contentDescription = null, modifier = Modifier.size(18.dp))
                    Spacer(Modifier.width(8.dp))
                    Text(AppLocalization.t("进入游戏联机房间", "Open Co-op Rooms", lang), fontWeight = FontWeight.SemiBold)
                }
            }
        }

        // Section 2: Temporary Remote Assistance (strictly separated from Co-op)
        Surface(
            modifier = Modifier.fillMaxWidth(),
            shape = RoundedCornerShape(16.dp),
            color = MaterialTheme.colorScheme.surface,
            border = BorderStroke(0.8.dp, MaterialTheme.colorScheme.outline)
        ) {
            Column(
                modifier = Modifier.padding(16.dp),
                verticalArrangement = Arrangement.spacedBy(12.dp)
            ) {
                Row(
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(12.dp)
                ) {
                    Surface(
                        shape = RoundedCornerShape(12.dp),
                        color = NodeDeckColors.Online.copy(alpha = 0.14f),
                        modifier = Modifier.size(44.dp)
                    ) {
                        Box(contentAlignment = Alignment.Center) {
                            Icon(
                                imageVector = Icons.AutoMirrored.Filled.ScreenShare,
                                contentDescription = null,
                                tint = NodeDeckColors.Online,
                                modifier = Modifier.size(24.dp)
                            )
                        }
                    }
                    Column(modifier = Modifier.weight(1f)) {
                        Text(
                            text = AppLocalization.t("临时远程协助", "Remote Assistance", lang),
                            style = MaterialTheme.typography.titleMedium.copy(fontWeight = FontWeight.Bold)
                        )
                        Text(
                            text = AppLocalization.t(
                                "通过口令或邀请链接临时协助好友设备，断开即自动吊销访问凭证",
                                "Join a friend's screen with a one-time invite link or code; permissions revoke on disconnect",
                                lang
                            ),
                            style = MaterialTheme.typography.bodySmall,
                            color = MaterialTheme.colorScheme.onSurfaceVariant
                        )
                    }
                }
                OutlinedButton(
                    onClick = onOpenRemoteAssist,
                    modifier = Modifier.fillMaxWidth(),
                    shape = RoundedCornerShape(11.dp)
                ) {
                    Icon(Icons.AutoMirrored.Filled.ScreenShare, contentDescription = null, modifier = Modifier.size(18.dp))
                    Spacer(Modifier.width(8.dp))
                    Text(AppLocalization.t("输入协助口令 / 链接", "Enter Assist Code / Link", lang), fontWeight = FontWeight.SemiBold)
                }
            }
        }
    }
}

@Composable
private fun SettingsHubTabContent(
    modifier: Modifier = Modifier,
    loggedIn: Boolean,
    username: String,
    virtualIp: String,
    meshState: MeshConnectionState,
    peerCount: Int,
    currentVersion: String,
    updateState: AppUpdateState,
    lang: AppLanguage,
    themeMode: AppThemeMode,
    onOpenAccount: () -> Unit,
    onCheckUpdates: () -> Unit,
    onImportSshConfig: () -> Unit,
    onCycleLanguage: () -> Unit,
    onCycleTheme: () -> Unit,
    onOpenGuide: () -> Unit,
    onOpenAgreement: () -> Unit
) {
    val langLabel = when (lang) {
        AppLanguage.SYSTEM -> AppLocalization.t("跟随系统", "Auto", lang)
        AppLanguage.ZH_HANS -> "中文"
        AppLanguage.EN -> "English"
    }
    val themeLabel = when (themeMode) {
        AppThemeMode.SYSTEM -> AppLocalization.t("跟随系统", "System", lang)
        AppThemeMode.LIGHT -> AppLocalization.t("浅色", "Light", lang)
        AppThemeMode.DARK -> AppLocalization.t("深色", "Dark", lang)
    }

    Column(
        modifier = modifier
            .verticalScroll(rememberScrollState())
            .padding(horizontal = 14.dp, vertical = 12.dp),
        verticalArrangement = Arrangement.spacedBy(12.dp)
    ) {
        MeshAccountStrip(
            loggedIn = loggedIn,
            username = username,
            virtualIp = virtualIp,
            meshState = meshState,
            peerCount = peerCount,
            lang = lang,
            onClick = onOpenAccount
        )

        // Group 1: Tools & Updates
        Surface(
            modifier = Modifier.fillMaxWidth(),
            shape = RoundedCornerShape(14.dp),
            color = MaterialTheme.colorScheme.surface,
            border = BorderStroke(0.8.dp, MaterialTheme.colorScheme.outline)
        ) {
            Column {
                SettingsRowItem(
                    icon = Icons.Default.SystemUpdateAlt,
                    iconTint = if (updateState.availableInfo != null) NodeDeckColors.Online else MaterialTheme.colorScheme.primary,
                    title = AppLocalization.t("检查更新", "Check for Updates", lang),
                    trailingText = if (updateState.availableInfo != null) {
                        "v${updateState.availableInfo?.latestVersion} ${AppLocalization.t("可用", "new", lang)}"
                    } else {
                        "v$currentVersion"
                    },
                    trailingHighlight = updateState.availableInfo != null,
                    onClick = onCheckUpdates
                )
                HorizontalDivider(modifier = Modifier.padding(horizontal = 14.dp), thickness = 0.5.dp)
                SettingsRowItem(
                    icon = Icons.Default.FileDownload,
                    iconTint = MaterialTheme.colorScheme.primary,
                    title = AppLocalization.t("导入 SSH 配置", "Import SSH Config", lang),
                    trailingText = null,
                    onClick = onImportSshConfig
                )
            }
        }

        // Group 2: Preferences
        Surface(
            modifier = Modifier.fillMaxWidth(),
            shape = RoundedCornerShape(14.dp),
            color = MaterialTheme.colorScheme.surface,
            border = BorderStroke(0.8.dp, MaterialTheme.colorScheme.outline)
        ) {
            Column {
                SettingsRowItem(
                    icon = Icons.Default.Language,
                    iconTint = MaterialTheme.colorScheme.primary,
                    title = AppLocalization.t("显示语言", "Language", lang),
                    trailingText = langLabel,
                    onClick = onCycleLanguage
                )
                HorizontalDivider(modifier = Modifier.padding(horizontal = 14.dp), thickness = 0.5.dp)
                SettingsRowItem(
                    icon = when (themeMode) {
                        AppThemeMode.SYSTEM -> Icons.Default.BrightnessAuto
                        AppThemeMode.LIGHT -> Icons.Default.LightMode
                        AppThemeMode.DARK -> Icons.Default.DarkMode
                    },
                    iconTint = MaterialTheme.colorScheme.primary,
                    title = AppLocalization.t("外观主题", "Appearance", lang),
                    trailingText = themeLabel,
                    onClick = onCycleTheme
                )
            }
        }

        // Group 3: About & Security
        Surface(
            modifier = Modifier.fillMaxWidth(),
            shape = RoundedCornerShape(14.dp),
            color = MaterialTheme.colorScheme.surface,
            border = BorderStroke(0.8.dp, MaterialTheme.colorScheme.outline)
        ) {
            Column {
                SettingsRowItem(
                    icon = Icons.Default.Shield,
                    iconTint = MaterialTheme.colorScheme.onSurfaceVariant,
                    title = AppLocalization.t("架构与安全说明", "Architecture & Security", lang),
                    trailingText = null,
                    onClick = onOpenGuide
                )
                HorizontalDivider(modifier = Modifier.padding(horizontal = 14.dp), thickness = 0.5.dp)
                SettingsRowItem(
                    icon = Icons.Default.Description,
                    iconTint = MaterialTheme.colorScheme.onSurfaceVariant,
                    title = AppLocalization.t("用户须知与开源致谢", "Terms & Open-Source Credits", lang),
                    trailingText = null,
                    onClick = onOpenAgreement
                )
            }
        }
    }
}

@Composable
private fun SettingsRowItem(
    icon: ImageVector,
    iconTint: Color,
    title: String,
    trailingText: String?,
    trailingHighlight: Boolean = false,
    onClick: () -> Unit
) {
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .clickable(onClick = onClick)
            .padding(horizontal = 14.dp, vertical = 13.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(12.dp)
    ) {
        Icon(
            imageVector = icon,
            contentDescription = null,
            tint = iconTint,
            modifier = Modifier.size(20.dp)
        )
        Text(
            text = title,
            style = MaterialTheme.typography.bodyMedium.copy(fontWeight = FontWeight.Medium),
            modifier = Modifier.weight(1f),
            maxLines = 1,
            overflow = TextOverflow.Ellipsis
        )
        if (!trailingText.isNullOrBlank()) {
            Text(
                text = trailingText,
                style = MaterialTheme.typography.labelMedium,
                color = if (trailingHighlight) NodeDeckColors.Online else MaterialTheme.colorScheme.onSurfaceVariant,
                fontWeight = if (trailingHighlight) FontWeight.SemiBold else FontWeight.Normal
            )
        }
        Icon(
            imageVector = Icons.Default.ChevronRight,
            contentDescription = null,
            tint = MaterialTheme.colorScheme.onSurfaceVariant.copy(alpha = 0.6f),
            modifier = Modifier.size(18.dp)
        )
    }
}

@Composable
private fun MeshAccountStrip(
    loggedIn: Boolean,
    username: String,
    virtualIp: String,
    meshState: MeshConnectionState,
    peerCount: Int,
    lang: AppLanguage,
    onClick: () -> Unit
) {
    val meshOnline = meshState == MeshConnectionState.CONNECTED
    val meshConnecting = meshState == MeshConnectionState.CONNECTING
    val dotColor = when {
        meshOnline -> NodeDeckColors.Online
        meshConnecting -> NodeDeckColors.Warning
        else -> MaterialTheme.colorScheme.outline
    }

    Surface(
        modifier = Modifier
            .fillMaxWidth()
            .clip(RoundedCornerShape(12.dp))
            .clickable(onClick = onClick),
        shape = RoundedCornerShape(12.dp),
        color = MaterialTheme.colorScheme.surface,
        border = BorderStroke(0.8.dp, MaterialTheme.colorScheme.outline)
    ) {
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .padding(horizontal = 12.dp, vertical = 9.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(8.dp)
        ) {
            Box(
                modifier = Modifier
                    .size(8.dp)
                    .clip(CircleShape)
                    .background(dotColor)
            )
            Column(modifier = Modifier.weight(1f)) {
                Text(
                    text = if (loggedIn) username else AppLocalization.t("登录账号 · 开启内置组网", "Sign In · Built-in Mesh", lang),
                    style = MaterialTheme.typography.titleSmall,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis
                )
                if (loggedIn && virtualIp.isNotBlank()) {
                    Text(
                        text = virtualIp,
                        style = MaterialTheme.typography.labelSmall,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                        maxLines = 1
                    )
                }
            }
            Surface(
                shape = RoundedCornerShape(999.dp),
                color = if (meshOnline) NodeDeckColors.Online.copy(alpha = 0.14f) else MaterialTheme.colorScheme.surfaceVariant
            ) {
                Text(
                    text = when {
                        meshOnline -> AppLocalization.t("组网已连 · ${peerCount} 节点", "Mesh · $peerCount peers", lang)
                        meshConnecting -> AppLocalization.t("连接中", "Connecting", lang)
                        loggedIn -> AppLocalization.t("组网未启", "Mesh Off", lang)
                        else -> "Local"
                    },
                    modifier = Modifier.padding(horizontal = 8.dp, vertical = 3.dp),
                    style = MaterialTheme.typography.labelSmall,
                    color = if (meshOnline) NodeDeckColors.Online else MaterialTheme.colorScheme.onSurfaceVariant,
                    fontWeight = FontWeight.SemiBold,
                    maxLines = 1
                )
            }
            Icon(
                imageVector = Icons.Default.ChevronRight,
                contentDescription = null,
                tint = MaterialTheme.colorScheme.onSurfaceVariant,
                modifier = Modifier.size(16.dp)
            )
        }
    }
}

@Composable
private fun SleekSearchBar(
    value: String,
    onValueChange: (String) -> Unit,
    placeholder: String
) {
    Surface(
        modifier = Modifier
            .fillMaxWidth()
            .height(42.dp),
        shape = RoundedCornerShape(11.dp),
        color = MaterialTheme.colorScheme.surface,
        border = BorderStroke(0.8.dp, MaterialTheme.colorScheme.outline)
    ) {
        Row(
            modifier = Modifier
                .fillMaxSize()
                .padding(horizontal = 12.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(8.dp)
        ) {
            Icon(
                imageVector = Icons.Default.Search,
                contentDescription = null,
                tint = MaterialTheme.colorScheme.onSurfaceVariant,
                modifier = Modifier.size(17.dp)
            )
            Box(modifier = Modifier.weight(1f), contentAlignment = Alignment.CenterStart) {
                if (value.isEmpty()) {
                    Text(
                        text = placeholder,
                        style = MaterialTheme.typography.bodyMedium,
                        color = MaterialTheme.colorScheme.onSurfaceVariant.copy(alpha = 0.72f),
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis
                    )
                }
                BasicTextField(
                    value = value,
                    onValueChange = onValueChange,
                    singleLine = true,
                    textStyle = MaterialTheme.typography.bodyMedium.copy(color = MaterialTheme.colorScheme.onSurface),
                    cursorBrush = SolidColor(MaterialTheme.colorScheme.primary),
                    modifier = Modifier.fillMaxWidth()
                )
            }
            if (value.isNotEmpty()) {
                Icon(
                    imageVector = Icons.Default.Close,
                    contentDescription = "Clear",
                    tint = MaterialTheme.colorScheme.onSurfaceVariant,
                    modifier = Modifier
                        .size(16.dp)
                        .clickable { onValueChange("") }
                )
            }
        }
    }

}

@Composable
private fun SegmentFilterItem(
    modifier: Modifier = Modifier,
    label: String,
    selected: Boolean,
    onClick: () -> Unit
) {
    Surface(
        modifier = modifier
            .fillMaxHeight()
            .clip(RoundedCornerShape(8.dp))
            .clickable(onClick = onClick),
        shape = RoundedCornerShape(8.dp),
        color = if (selected) MaterialTheme.colorScheme.surface else Color.Transparent,
        shadowElevation = if (selected) 0.5.dp else 0.dp
    ) {
        Box(contentAlignment = Alignment.Center) {
            Text(
                text = label,
                style = MaterialTheme.typography.labelMedium,
                fontWeight = if (selected) FontWeight.SemiBold else FontWeight.Medium,
                color = if (selected) MaterialTheme.colorScheme.onSurface else MaterialTheme.colorScheme.onSurfaceVariant,
                maxLines = 1,
                softWrap = false,
                overflow = TextOverflow.Ellipsis
            )
        }
    }
}

@Composable
private fun EmptyHostsView(
    lang: AppLanguage,
    onAddHost: () -> Unit,
    onImportSshConfig: () -> Unit
) {
    Box(modifier = Modifier.fillMaxSize(), contentAlignment = Alignment.Center) {
        Column(
            horizontalAlignment = Alignment.CenterHorizontally,
            verticalArrangement = Arrangement.spacedBy(12.dp),
            modifier = Modifier.padding(24.dp)
        ) {
            Surface(
                shape = RoundedCornerShape(16.dp),
                color = MaterialTheme.colorScheme.primaryContainer,
                modifier = Modifier.size(60.dp)
            ) {
                Box(contentAlignment = Alignment.Center) {
                    Icon(
                        imageVector = Icons.Default.Memory,
                        contentDescription = null,
                        tint = MaterialTheme.colorScheme.primary,
                        modifier = Modifier.size(30.dp)
                    )
                }
            }
            Text(
                text = AppLocalization.t("还没有计算节点", "No Compute Nodes Yet", lang),
                style = MaterialTheme.typography.titleMedium
            )
            Text(
                text = AppLocalization.t(
                    "登录账号自动同步所有组网设备，或手动添加 / 导入 SSH 配置即可使用远程桌面、终端与高速文件传输。",
                    "Sign in to sync all mesh nodes automatically, or add/import SSH hosts for remote desktop, PTY terminal, and fast file transfer.",
                    lang
                ),
                style = MaterialTheme.typography.bodySmall,
                color = MaterialTheme.colorScheme.onSurfaceVariant
            )
            Row(horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                OutlinedButton(
                    onClick = onImportSshConfig,
                    contentPadding = PaddingValues(horizontal = 16.dp, vertical = 9.dp)
                ) {
                    Text(AppLocalization.t("粘贴 SSH Config", "Import Config", lang), maxLines = 1)
                }
                Button(
                    onClick = onAddHost,
                    contentPadding = PaddingValues(horizontal = 18.dp, vertical = 9.dp)
                ) {
                    Icon(Icons.Default.Add, contentDescription = null, modifier = Modifier.size(16.dp))
                    Spacer(Modifier.width(4.dp))
                    Text(AppLocalization.t("添加节点", "Add Host", lang), maxLines = 1)
                }
            }
        }
    }

}

@Composable
fun HostPlatformAvatar(
    platform: String,
    state: HostConnectionState,
    hasGpu: Boolean = false,
    size: Dp = 38.dp
) {
    val (icon: ImageVector, tint: Color) = when {
        platform.contains("mac") -> Icons.Default.LaptopMac to NodeDeckColors.PlatformMac
        platform.contains("win") -> Icons.Default.DesktopWindows to NodeDeckColors.PlatformWindows
        platform == "ios" -> Icons.Default.PhoneIphone to NodeDeckColors.PlatformMobile
        platform == "android" -> Icons.Default.PhoneAndroid to NodeDeckColors.PlatformMobile
        hasGpu -> Icons.Default.Memory to NodeDeckColors.PlatformLinux
        else -> Icons.Default.Dns to NodeDeckColors.PlatformLinux
    }
    val dotColor = when (state) {
        HostConnectionState.ONLINE -> NodeDeckColors.Online
        HostConnectionState.OFFLINE -> NodeDeckColors.Offline
        HostConnectionState.CHECKING -> NodeDeckColors.Warning
        HostConnectionState.IDLE -> MaterialTheme.colorScheme.outline
    }

    Box(modifier = Modifier.size(size)) {
        Surface(
            modifier = Modifier.fillMaxSize(),
            shape = RoundedCornerShape(10.dp),
            color = tint.copy(alpha = 0.12f)
        ) {
            Box(contentAlignment = Alignment.Center) {
                Icon(
                    imageVector = icon,
                    contentDescription = null,
                    tint = tint,
                    modifier = Modifier.size(size * 0.52f)
                )
            }
        }
        Box(
            modifier = Modifier
                .align(Alignment.BottomEnd)
                .size(10.dp)
                .clip(CircleShape)
                .background(MaterialTheme.colorScheme.surface)
                .padding(1.5.dp)
                .clip(CircleShape)
                .background(dotColor)
        )
    }
}

@Composable
private fun HostCard(
    host: SSHHost,
    snapshot: HostSnapshot,
    sunshine: SunshineHostConfig?,
    peerLink: MeshPeerStatus?,
    platform: String,
    isSelf: Boolean,
    isCloud: Boolean,
    supportsSsh: Boolean,
    supportsFiles: Boolean,
    isPinned: Boolean,
    lang: AppLanguage,
    onClick: () -> Unit,
    onTogglePin: () -> Unit,
    onTerminal: () -> Unit,
    onFiles: () -> Unit,
    onStream: (() -> Unit)?
) {
    val isOnline = isSelf || snapshot.state == HostConnectionState.ONLINE
    val isOffline = !isOnline && snapshot.state != HostConnectionState.CHECKING
    val sourceAccent = if (isOffline) {
        MaterialTheme.colorScheme.onSurfaceVariant.copy(alpha = 0.55f)
    } else if (isCloud) {
        Color(0xFF0EA5E9)
    } else {
        Color(0xFFF59E0B)
    }
    val routeLabel: String
    val routeBg: Color
    val routeFg: Color
    when {
        isSelf -> {
            routeLabel = "Local"
            routeBg = MaterialTheme.colorScheme.primaryContainer
            routeFg = MaterialTheme.colorScheme.onPrimaryContainer
        }
        peerLink != null -> {
            routeLabel = peerLink.transportBadge()
            val c = when {
                peerLink.isDirect -> NodeDeckColors.Online
                peerLink.isTcpRelay -> NodeDeckColors.Offline
                else -> NodeDeckColors.Warning
            }
            routeBg = c.copy(alpha = 0.13f)
            routeFg = c
        }
        host.hostName.startsWith("10.99.") -> {
            routeLabel = "Mesh"
            routeBg = MaterialTheme.colorScheme.primary.copy(alpha = 0.12f)
            routeFg = MaterialTheme.colorScheme.primary
        }
        else -> {
            routeLabel = host.routeKind.shortBadge
            routeBg = MaterialTheme.colorScheme.surfaceVariant
            routeFg = MaterialTheme.colorScheme.onSurfaceVariant
        }
    }

    val targetLine = if (isSelf || !supportsSsh) {
        host.hostName
    } else {
        host.loginTarget + if (host.proxyJumpAlias.isNotBlank()) " via ${host.proxyJumpAlias}" else ""
    }

    Surface(
        modifier = Modifier
            .fillMaxWidth()
            .alpha(if (isOffline) 0.58f else 1f)
            .clip(RoundedCornerShape(15.dp))
            .clickable(onClick = onClick),
        shape = RoundedCornerShape(15.dp),
        color = if (isOffline) MaterialTheme.colorScheme.surfaceVariant.copy(alpha = 0.35f) else sourceAccent.copy(alpha = 0.055f),
        border = BorderStroke(1.1.dp, sourceAccent.copy(alpha = if (isOffline) 0.28f else 0.42f))
    ) {
        Column(
            modifier = Modifier.padding(horizontal = 13.dp, vertical = 12.dp),
            verticalArrangement = Arrangement.spacedBy(10.dp)
        ) {
            // Header Row: Platform Avatar + 2-Line Alias/Metadata + Right RTT/Pin
            Row(
                modifier = Modifier.fillMaxWidth(),
                verticalAlignment = Alignment.CenterVertically
            ) {
                HostPlatformAvatar(
                    platform = platform,
                    state = if (isSelf) HostConnectionState.ONLINE else snapshot.state,
                    hasGpu = snapshot.metrics?.gpus?.isNotEmpty() == true
                )
                Spacer(Modifier.width(10.dp))
                Column(modifier = Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(4.dp)) {
                    // Line 1: Full-width alias + latency + pin
                    Row(
                        modifier = Modifier.fillMaxWidth(),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(6.dp)
                    ) {
                        Text(
                            text = host.alias,
                            modifier = Modifier.weight(1f),
                            style = MaterialTheme.typography.titleMedium,
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis
                        )
                        if (isSelf) {
                            BadgeChip(
                                AppLocalization.t("本设备", "This Device", lang),
                                MaterialTheme.colorScheme.primaryContainer,
                                MaterialTheme.colorScheme.onPrimaryContainer
                            )
                        } else if (isOnline && snapshot.latencyMs != null) {
                            Text(
                                text = DisplayFormat.latency(snapshot.latencyMs),
                                style = MaterialTheme.typography.labelSmall,
                                color = NodeDeckColors.Online,
                                fontWeight = FontWeight.SemiBold,
                                maxLines = 1,
                                softWrap = false
                            )
                        } else if (snapshot.state == HostConnectionState.OFFLINE) {
                            Text(
                                text = AppLocalization.t("离线", "Offline", lang),
                                style = MaterialTheme.typography.labelSmall,
                                color = NodeDeckColors.Offline,
                                maxLines = 1,
                                softWrap = false
                            )
                        }
                        IconButton(onClick = onTogglePin, modifier = Modifier.size(26.dp)) {
                            Icon(
                                imageVector = if (isPinned) Icons.Filled.PushPin else Icons.Outlined.PushPin,
                                contentDescription = "Pin",
                                tint = if (isPinned) MaterialTheme.colorScheme.primary else MaterialTheme.colorScheme.onSurfaceVariant.copy(alpha = 0.55f),
                                modifier = Modifier.size(15.dp)
                            )
                        }
                    }
                    // Line 2: Source chip + Route chip + Login target / IP (matches macOS & iPadOS row rhythm)
                    Row(
                        modifier = Modifier.fillMaxWidth(),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(5.dp)
                    ) {
                        BadgeChip(
                            if (isCloud) AppLocalization.t("云端", "Cloud", lang) else "SSH",
                            sourceAccent.copy(alpha = 0.16f),
                            sourceAccent
                        )
                        BadgeChip(routeLabel, routeBg, routeFg)
                        if (snapshot.sunshineBusy) {
                            BadgeChip(
                                AppLocalization.t("控制中", "In Use", lang),
                                NodeDeckColors.Warning.copy(alpha = 0.18f),
                                NodeDeckColors.Warning
                            )
                        }
                        Text(
                            text = targetLine,
                            modifier = Modifier.weight(1f),
                            style = MaterialTheme.typography.labelSmall.copy(fontSize = 11.sp),
                            color = MaterialTheme.colorScheme.onSurfaceVariant,
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis
                        )
                    }
                }
            }

            // Dot-free Sleek Capsule Metrics Row
            val m = snapshot.metrics
            if (m != null) {
                Row(
                    modifier = Modifier.fillMaxWidth(),
                    horizontalArrangement = Arrangement.spacedBy(10.dp)
                ) {
                    CompactMetricTile(
                        modifier = Modifier.weight(1f),
                        label = "CPU",
                        value = "${m.cpuUsage.roundToInt()}%",
                        fraction = (m.cpuUsage / 100.0).toFloat().coerceIn(0f, 1f),
                        color = MaterialTheme.colorScheme.primary
                    )
                    CompactMetricTile(
                        modifier = Modifier.weight(1f),
                        label = "RAM",
                        value = "${(m.memoryFraction * 100).roundToInt()}%",
                        fraction = m.memoryFraction.toFloat().coerceIn(0f, 1f),
                        color = MaterialTheme.colorScheme.secondary
                    )
                    m.gpus.firstOrNull()?.let { gpu ->
                        val gpuFrac = ((gpu.utilization ?: 0.0) / 100.0).toFloat().coerceIn(0f, 1f)
                        CompactMetricTile(
                            modifier = Modifier.weight(1f),
                            label = "GPU",
                            value = if (gpu.isSleeping) "Zzz" else "${(gpu.utilization ?: 0.0).roundToInt()}%",
                            fraction = gpuFrac,
                            color = if (gpu.isAMD) NodeDeckColors.GpuAmd else NodeDeckColors.GpuNvidia
                        )
                    }
                }
            }

            // Sleek Compact Tonal Action Strip (No Refresh button!)
            val hasAnyAction = onStream != null || supportsSsh || supportsFiles
            if (!isSelf && hasAnyAction) {
                Row(
                    modifier = Modifier.fillMaxWidth(),
                    horizontalArrangement = Arrangement.spacedBy(7.dp),
                    verticalAlignment = Alignment.CenterVertically
                ) {
                    if (onStream != null) {
                        CompactActionPill(
                            label = AppLocalization.t("远程桌面", "Desktop", lang),
                            icon = Icons.Default.Computer,
                            prominent = true,
                            onClick = onStream
                        )
                    }
                    if (supportsSsh) {
                        CompactActionPill(
                            label = AppLocalization.t("终端", "Terminal", lang),
                            icon = Icons.Default.Terminal,
                            prominent = false,
                            onClick = onTerminal
                        )
                    }
                    if (supportsFiles) {
                        CompactActionPill(
                            label = AppLocalization.t("文件", "Files", lang),
                            icon = if (snapshot.fileAgentReachable) Icons.Default.SwapHoriz else Icons.Default.FolderOpen,
                            prominent = false,
                            accentHighlight = snapshot.fileAgentReachable,
                            onClick = onFiles
                        )
                    }
                }
            }
        }
    }

}

@Composable
private fun CompactActionPill(
    label: String,
    icon: ImageVector,
    prominent: Boolean,
    accentHighlight: Boolean = false,
    onClick: () -> Unit
) {
    val bg = when {
        prominent -> MaterialTheme.colorScheme.primary
        accentHighlight -> MaterialTheme.colorScheme.primary.copy(alpha = 0.11f)
        else -> MaterialTheme.colorScheme.surfaceVariant.copy(alpha = 0.72f)
    }
    val fg = when {
        prominent -> MaterialTheme.colorScheme.onPrimary
        accentHighlight -> MaterialTheme.colorScheme.primary
        else -> MaterialTheme.colorScheme.onSurface
    }
    Surface(
        modifier = Modifier
            .height(32.dp)
            .clip(RoundedCornerShape(9.dp))
            .clickable(onClick = onClick),
        shape = RoundedCornerShape(9.dp),
        color = bg
    ) {
        Row(
            modifier = Modifier.padding(horizontal = 11.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(5.dp)
        ) {
            Icon(imageVector = icon, contentDescription = null, tint = fg, modifier = Modifier.size(14.dp))
            Text(
                text = label,
                style = MaterialTheme.typography.labelMedium,
                fontWeight = if (prominent) FontWeight.SemiBold else FontWeight.Medium,
                color = fg,
                maxLines = 1,
                softWrap = false
            )
        }
    }
}

@Composable
fun BadgeChip(
    text: String,
    containerColor: Color,
    contentColor: Color = MaterialTheme.colorScheme.onSurfaceVariant
) {
    Surface(
        shape = RoundedCornerShape(6.dp),
        color = containerColor
    ) {
        Text(
            text = text,
            modifier = Modifier.padding(horizontal = 6.dp, vertical = 2.dp),
            style = MaterialTheme.typography.labelSmall,
            fontWeight = FontWeight.SemiBold,
            color = contentColor,
            maxLines = 1,
            softWrap = false
        )
    }
}

@Composable
fun SmoothMetricBar(
    fraction: Float,
    color: Color,
    modifier: Modifier = Modifier,
    height: Dp = 5.dp
) {
    val animFrac by animateFloatAsState(
        targetValue = fraction.coerceIn(0f, 1f),
        animationSpec = tween(durationMillis = 320),
        label = "metricBar"
    )
    Box(
        modifier = modifier
            .fillMaxWidth()
            .height(height)
            .clip(CircleShape)
            .background(MaterialTheme.colorScheme.surfaceVariant)
    ) {
        if (animFrac > 0.005f) {
            Box(
                modifier = Modifier
                    .fillMaxWidth(animFrac.coerceAtLeast(0.03f))
                    .fillMaxHeight()
                    .clip(CircleShape)
                    .background(color)
            )
        }
    }
}

@Composable
private fun CompactMetricTile(
    modifier: Modifier = Modifier,
    label: String,
    value: String,
    fraction: Float,
    color: Color
) {
    Column(modifier = modifier, verticalArrangement = Arrangement.spacedBy(4.dp)) {
        Row(
            modifier = Modifier.fillMaxWidth(),
            horizontalArrangement = Arrangement.SpaceBetween,
            verticalAlignment = Alignment.CenterVertically
        ) {
            Text(
                text = label,
                style = MaterialTheme.typography.labelSmall.copy(fontFamily = FontFamily.Default),
                color = MaterialTheme.colorScheme.onSurfaceVariant,
                maxLines = 1
            )
            Text(
                text = value,
                style = MaterialTheme.typography.labelSmall,
                fontWeight = FontWeight.SemiBold,
                color = MaterialTheme.colorScheme.onSurface,
                maxLines = 1
            )
        }
        SmoothMetricBar(fraction = fraction, color = color, height = 4.5.dp)
    }
}

@Composable
private fun UpdateBannerStrip(
    updateState: AppUpdateState,
    latestVersion: String,
    lang: AppLanguage,
    onClick: () -> Unit
) {
    Surface(
        modifier = Modifier
            .fillMaxWidth()
            .clip(RoundedCornerShape(12.dp))
            .clickable(onClick = onClick),
        shape = RoundedCornerShape(12.dp),
        color = MaterialTheme.colorScheme.primary.copy(alpha = 0.12f),
        border = BorderStroke(0.8.dp, MaterialTheme.colorScheme.primary.copy(alpha = 0.35f))
    ) {
        Row(
            modifier = Modifier.padding(horizontal = 12.dp, vertical = 9.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(10.dp)
        ) {
            Icon(
                imageVector = Icons.Default.SystemUpdateAlt,
                contentDescription = null,
                tint = MaterialTheme.colorScheme.primary,
                modifier = Modifier.size(18.dp)
            )
            Column(modifier = Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
                val title = when (updateState) {
                    is AppUpdateState.Downloading -> {
                        val pct = if (updateState.totalBytes > 0) {
                            ((updateState.bytesReceived * 100) / updateState.totalBytes).coerceIn(0, 100)
                        } else 0
                        AppLocalization.t("正在下载新版本 v$latestVersion ($pct%)", "Downloading v$latestVersion ($pct%)", lang)
                    }
                    is AppUpdateState.Verifying -> AppLocalization.t("正在校验 SHA-256…", "Verifying SHA-256…", lang)
                    is AppUpdateState.ReadyToInstall -> AppLocalization.t("v$latestVersion 已下载就绪 · 点击立即安装", "v$latestVersion cached · Tap to install", lang)
                    is AppUpdateState.Available -> {
                        if (updateState.cachedPartialBytes > 0L) {
                            val pct = if (updateState.info.assetSizeBytes > 0L) {
                                ((updateState.cachedPartialBytes * 100) / updateState.info.assetSizeBytes).coerceIn(1, 99)
                            } else 0
                            AppLocalization.t("v$latestVersion 已缓存 $pct% · 点击继续下载", "v$latestVersion cached $pct% · Resume", lang)
                        } else {
                            AppLocalization.t("发现新版本 v$latestVersion · 一键更新", "Update available · v$latestVersion", lang)
                        }
                    }
                    else -> AppLocalization.t("发现新版本 v$latestVersion · 一键更新", "Update available · v$latestVersion", lang)
                }
                Text(
                    text = title,
                    style = MaterialTheme.typography.labelLarge,
                    fontWeight = FontWeight.SemiBold,
                    color = MaterialTheme.colorScheme.primary,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis
                )
            }
            Icon(
                imageVector = Icons.Default.ChevronRight,
                contentDescription = null,
                tint = MaterialTheme.colorScheme.primary,
                modifier = Modifier.size(16.dp)
            )
        }
    }
}

@Composable
private fun UpdateDialog(
    currentVersion: String,
    updateState: AppUpdateState,
    lang: AppLanguage,
    onDismiss: () -> Unit,
    onCheckAgain: () -> Unit,
    onStartUpdate: () -> Unit,
    onCancelDownload: () -> Unit
) {
    val uriHandler = LocalUriHandler.current
    val info = updateState.availableInfo
    AlertDialog(
        onDismissRequest = { if (!updateState.isBusy) onDismiss() },
        title = {
            Column(verticalArrangement = Arrangement.spacedBy(2.dp)) {
                Text(AppLocalization.t("软件更新", "Software Update", lang))
                Text(
                    text = AppLocalization.t("当前版本：v$currentVersion", "Current: v$currentVersion", lang),
                    style = MaterialTheme.typography.labelSmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant
                )
            }
        },
        text = {
            Column(
                modifier = Modifier
                    .fillMaxWidth()
                    .verticalScroll(rememberScrollState()),
                verticalArrangement = Arrangement.spacedBy(10.dp)
            ) {
                when (updateState) {
                    is AppUpdateState.Idle, is AppUpdateState.Checking -> {
                        LinearProgressIndicator(modifier = Modifier.fillMaxWidth())
                        Text(
                            text = AppLocalization.t("正在检查 GitHub 最新 Release…", "Checking GitHub Releases…", lang),
                            style = MaterialTheme.typography.bodySmall,
                            color = MaterialTheme.colorScheme.onSurfaceVariant
                        )
                    }
                    is AppUpdateState.UpToDate -> {
                        Text(
                            text = AppLocalization.t("✓ 已是最新版本 (v${updateState.currentVersion})", "✓ Up to date (v${updateState.currentVersion})", lang),
                            style = MaterialTheme.typography.bodyMedium,
                            fontWeight = FontWeight.SemiBold,
                            color = NodeDeckColors.Online
                        )
                        Text(
                            text = AppLocalization.t(
                                "NodeDeck 会在启动时自动检测 GitHub 最新 Release，发布新版本后提供一键下载安装。",
                                "NodeDeck automatically checks GitHub Releases on launch for one-tap updates.",
                                lang
                            ),
                            style = MaterialTheme.typography.bodySmall,
                            color = MaterialTheme.colorScheme.onSurfaceVariant
                        )
                    }
                    is AppUpdateState.Error -> {
                        Text(
                            text = updateState.message,
                            style = MaterialTheme.typography.bodySmall,
                            color = MaterialTheme.colorScheme.error
                        )
                        if (updateState.info != null && updateState.cachedPartialBytes > 0L) {
                            val total = updateState.info.assetSizeBytes.coerceAtLeast(updateState.cachedPartialBytes)
                            val frac = if (total > 0L) (updateState.cachedPartialBytes.toFloat() / total.toFloat()).coerceIn(0f, 1f) else 0f
                            LinearProgressIndicator(
                                progress = { frac },
                                modifier = Modifier.fillMaxWidth()
                            )
                            Text(
                                text = AppLocalization.t(
                                    "已保留断点进度：${DisplayFormat.bytes(updateState.cachedPartialBytes)} / ${DisplayFormat.bytes(total)} (${(frac * 100).roundToInt()}%)，点击「继续下载」不会重复消耗流量。",
                                    "Resume progress saved: ${DisplayFormat.bytes(updateState.cachedPartialBytes)} / ${DisplayFormat.bytes(total)} (${(frac * 100).roundToInt()}%).",
                                    lang
                                ),
                                style = MaterialTheme.typography.labelSmall,
                                color = MaterialTheme.colorScheme.onSurfaceVariant
                            )
                        }
                    }
                    is AppUpdateState.Available,
                    is AppUpdateState.Downloading,
                    is AppUpdateState.Verifying,
                    is AppUpdateState.ReadyToInstall -> {
                        if (info != null) {
                            Row(
                                verticalAlignment = Alignment.CenterVertically,
                                horizontalArrangement = Arrangement.spacedBy(8.dp)
                            ) {
                                Text(
                                    text = info.releaseTitle,
                                    style = MaterialTheme.typography.titleSmall,
                                    fontWeight = FontWeight.SemiBold,
                                    modifier = Modifier.weight(1f)
                                )
                                Text(
                                    text = "v${info.currentVersion} → v${info.latestVersion}",
                                    style = MaterialTheme.typography.labelSmall,
                                    color = MaterialTheme.colorScheme.primary,
                                    fontWeight = FontWeight.SemiBold
                                )
                            }
                            if (info.releaseNotes.isNotBlank()) {
                                Surface(
                                    shape = RoundedCornerShape(8.dp),
                                    color = MaterialTheme.colorScheme.surfaceVariant.copy(alpha = 0.5f)
                                ) {
                                    Text(
                                        text = info.releaseNotes.take(1200),
                                        style = MaterialTheme.typography.bodySmall,
                                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                                        modifier = Modifier.padding(10.dp)
                                    )
                                }
                            }
                            when (updateState) {
                                is AppUpdateState.Downloading -> {
                                    val frac = if (updateState.totalBytes > 0) {
                                        (updateState.bytesReceived.toFloat() / updateState.totalBytes.toFloat()).coerceIn(0f, 1f)
                                    } else 0f
                                    LinearProgressIndicator(
                                        progress = { frac },
                                        modifier = Modifier.fillMaxWidth()
                                    )
                                    Text(
                                        text = "${DisplayFormat.bytes(updateState.bytesReceived.coerceAtLeast(0))} / ${DisplayFormat.bytes(updateState.totalBytes.coerceAtLeast(0))} (${(frac * 100).roundToInt()}%)",
                                        style = MaterialTheme.typography.labelSmall,
                                        color = MaterialTheme.colorScheme.onSurfaceVariant
                                    )
                                }
                                is AppUpdateState.Verifying -> {
                                    LinearProgressIndicator(modifier = Modifier.fillMaxWidth())
                                    Text(
                                        text = AppLocalization.t("正在校验 APK 的 SHA-256 完整性…", "Verifying APK SHA-256…", lang),
                                        style = MaterialTheme.typography.bodySmall,
                                        color = MaterialTheme.colorScheme.primary
                                    )
                                }
                                is AppUpdateState.ReadyToInstall -> {
                                    Text(
                                        text = AppLocalization.t(
                                            "✓ 安装包已缓存至本地并通过 SHA-256 校验，点击「立即安装」直接升级（无需重新下载）。",
                                            "✓ Cached locally & SHA-256 verified. Tap Install Now (no re-download needed).",
                                            lang
                                        ),
                                        style = MaterialTheme.typography.bodySmall,
                                        color = NodeDeckColors.Online
                                    )
                                }
                                is AppUpdateState.Available -> {
                                    if (updateState.cachedPartialBytes > 0L) {
                                        val total = info.assetSizeBytes.coerceAtLeast(updateState.cachedPartialBytes)
                                        val frac = if (total > 0L) (updateState.cachedPartialBytes.toFloat() / total.toFloat()).coerceIn(0f, 1f) else 0f
                                        LinearProgressIndicator(
                                            progress = { frac },
                                            modifier = Modifier.fillMaxWidth()
                                        )
                                        Text(
                                            text = AppLocalization.t(
                                                "已缓存：${DisplayFormat.bytes(updateState.cachedPartialBytes)} / ${DisplayFormat.bytes(total)} (${(frac * 100).roundToInt()}%) · 支持断点续传",
                                                "Cached: ${DisplayFormat.bytes(updateState.cachedPartialBytes)} / ${DisplayFormat.bytes(total)} (${(frac * 100).roundToInt()}%) · Resumable",
                                                lang
                                            ),
                                            style = MaterialTheme.typography.labelSmall,
                                            color = MaterialTheme.colorScheme.primary
                                        )
                                    } else {
                                        Text(
                                            text = AppLocalization.t(
                                                "安装包：${info.assetName} (${DisplayFormat.bytes(info.assetSizeBytes.coerceAtLeast(0))})" +
                                                    if (!info.expectedSha256.isNullOrBlank()) " · 自动 SHA-256 校验" else "",
                                                "Package: ${info.assetName} (${DisplayFormat.bytes(info.assetSizeBytes.coerceAtLeast(0))})",
                                                lang
                                            ),
                                            style = MaterialTheme.typography.labelSmall,
                                            color = MaterialTheme.colorScheme.onSurfaceVariant
                                        )
                                    }
                                }
                                else -> Unit
                            }
                        }
                    }
                }
            }
        },
        dismissButton = {
            Row(horizontalArrangement = Arrangement.spacedBy(4.dp)) {
                TextButton(
                    onClick = {
                        runCatching { uriHandler.openUri(info?.releaseUrl ?: AppUpdater.RELEASES_PAGE_URL) }
                    }
                ) {
                    Text("GitHub")
                }
                if (updateState is AppUpdateState.Downloading) {
                    TextButton(onClick = onCancelDownload) {
                        Text(AppLocalization.t("暂停", "Pause", lang))
                    }
                } else if (!updateState.isBusy) {
                    TextButton(onClick = onDismiss) {
                        Text(AppLocalization.t("关闭", "Close", lang))
                    }
                }
            }
        },
        confirmButton = {
            when (updateState) {
                is AppUpdateState.Available -> {
                    Button(onClick = onStartUpdate) {
                        Text(
                            if (updateState.cachedPartialBytes > 0L) {
                                AppLocalization.t("继续下载", "Resume Download", lang)
                            } else {
                                AppLocalization.t("一键下载更新", "Download & Install", lang)
                            }
                        )
                    }
                }
                is AppUpdateState.ReadyToInstall -> {
                    Button(onClick = onStartUpdate) {
                        Text(AppLocalization.t("立即安装", "Install Now", lang))
                    }
                }
                is AppUpdateState.Error -> {
                    if (updateState.info != null) {
                        Button(onClick = onStartUpdate) {
                            Text(
                                if (updateState.cachedPartialBytes > 0L) {
                                    AppLocalization.t("继续下载", "Resume Download", lang)
                                } else {
                                    AppLocalization.t("重试下载", "Retry Download", lang)
                                }
                            )
                        }
                    } else {
                        OutlinedButton(onClick = onCheckAgain, enabled = !updateState.isBusy) {
                            Text(AppLocalization.t("重新检查", "Check Again", lang))
                        }
                    }
                }
                is AppUpdateState.Downloading, is AppUpdateState.Verifying -> Unit
                else -> {
                    OutlinedButton(onClick = onCheckAgain, enabled = !updateState.isBusy) {
                        Text(AppLocalization.t("重新检查", "Check Again", lang))
                    }
                }
            }
        }
    )
}
