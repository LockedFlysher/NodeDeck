package com.nodedeck.android.ui

import android.content.Intent
import android.net.Uri
import androidx.compose.foundation.BorderStroke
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
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material.icons.filled.Add
import androidx.compose.material.icons.filled.Computer
import androidx.compose.material.icons.filled.Delete
import androidx.compose.material.icons.filled.DesktopWindows
import androidx.compose.material.icons.filled.Edit
import androidx.compose.material.icons.filled.Folder
import androidx.compose.material.icons.filled.Link
import androidx.compose.material.icons.filled.OpenInBrowser
import androidx.compose.material.icons.filled.PlayArrow
import androidx.compose.material.icons.filled.PushPin
import androidx.compose.material.icons.filled.Settings
import androidx.compose.material.icons.filled.Stop
import androidx.compose.material.icons.filled.SwapHoriz
import androidx.compose.material.icons.filled.Terminal
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TopAppBar
import androidx.compose.material3.TopAppBarDefaults
import androidx.compose.runtime.Composable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import com.nodedeck.android.core.AppLanguage
import com.nodedeck.android.core.AppLocalization
import com.nodedeck.android.core.DisplayFormat
import com.nodedeck.android.core.GPUInfo
import com.nodedeck.android.core.HostConnectionState
import com.nodedeck.android.core.HostSnapshot
import com.nodedeck.android.core.SSHHost
import com.nodedeck.android.core.SSHPortForwardConfig
import com.nodedeck.android.core.StreamQualityMath
import com.nodedeck.android.core.StreamRefreshRate
import com.nodedeck.android.core.StreamResolutionPreset
import com.nodedeck.android.core.SunshineHostConfig
import com.nodedeck.android.ui.theme.NodeDeckColors
import kotlin.math.roundToInt

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun HostDetailScreen(
    hostId: String,
    viewModel: MainViewModel,
    onBack: () -> Unit,
    onOpenTerminal: (SSHHost) -> Unit,
    onOpenSftp: (SSHHost, String) -> Unit,
    onLaunchStream: (SSHHost, SunshineHostConfig, StreamResolutionPreset, StreamRefreshRate) -> Unit,
    onLaunchSecondaryDisplay: (SSHHost, SunshineHostConfig, String) -> Unit = { _, _, _ -> },
    onEditHost: (SSHHost) -> Unit
) {
    val lang by AppLocalization.language.collectAsState()
    val hosts by viewModel.hosts.collectAsState()
    val snapshots by viewModel.snapshots.collectAsState()
    val sunshineConfigs by viewModel.sunshineConfigs.collectAsState()
    val portForwards by viewModel.portForwards.collectAsState()
    val activeForwardIds by viewModel.activeForwardIds.collectAsState()
    val resolution by viewModel.streamResolution.collectAsState()
    val refreshRate by viewModel.streamRefreshRate.collectAsState()
    val accountSession by viewModel.accountSession.collectAsState()
    val meshSnapshot by viewModel.meshSnapshot.collectAsState()

    val host = hosts.firstOrNull { it.id == hostId }
    if (host == null) {
        onBack()
        return
    }
    val peerLink = meshSnapshot.peers.firstOrNull {
        it.virtualIpv4.equals(host.hostName, ignoreCase = true) ||
            it.hostname.equals(host.alias, ignoreCase = true)
    }
    val snapshot = snapshots[host.id] ?: HostSnapshot(host = host)
    val sunshine = sunshineConfigs.firstOrNull {
        it.hostAlias.equals(host.alias, ignoreCase = true) ||
            it.address.equals(host.hostName, ignoreCase = true)
    }
    val hostForwards = portForwards.filter { it.hostAlias.equals(host.alias, ignoreCase = true) }

    val isSelf = viewModel.isSelfHost(host)
    val platform = viewModel.resolvedPlatform(host)
    val isMobile = platform == "ios" || platform == "android"
    val isWindows = platform.contains("win")
    val supportsSsh = !isSelf && !isMobile && (!isWindows || snapshot.sshReachable)
    val supportsFiles = !isSelf && !isMobile && (supportsSsh || snapshot.fileAgentReachable)

    val pinnedAliases by viewModel.pinnedAliases.collectAsState()
    val isPinned = pinnedAliases.contains(host.alias.lowercase())
    var selectedTab by remember(host.id) { mutableIntStateOf(if (isWindows && !supportsSsh && snapshot.metrics == null) 1 else 0) }
    var showPairDialog by remember { mutableStateOf(false) }
    var showProfileDialog by remember { mutableStateOf(false) }
    var showAddForwardDialog by remember { mutableStateOf(false) }
    var showDeleteConfirm by remember { mutableStateOf(false) }

    Scaffold(
        containerColor = MaterialTheme.colorScheme.background,
        topBar = {
            TopAppBar(
                colors = TopAppBarDefaults.topAppBarColors(
                    containerColor = MaterialTheme.colorScheme.background,
                    scrolledContainerColor = MaterialTheme.colorScheme.background
                ),
                navigationIcon = {
                    IconButton(onClick = onBack) {
                        Icon(Icons.AutoMirrored.Filled.ArrowBack, contentDescription = "Back")
                    }
                },
                title = {
                    Row(
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(10.dp)
                    ) {
                        HostPlatformAvatar(
                            platform = platform,
                            state = if (isSelf) HostConnectionState.ONLINE else snapshot.state,
                            hasGpu = snapshot.metrics?.gpus?.isNotEmpty() == true,
                            size = 34.dp
                        )
                        Column {
                            Row(
                                verticalAlignment = Alignment.CenterVertically,
                                horizontalArrangement = Arrangement.spacedBy(6.dp)
                            ) {
                                Text(
                                    host.alias,
                                    style = MaterialTheme.typography.titleMedium,
                                    fontWeight = FontWeight.Bold,
                                    maxLines = 1,
                                    overflow = TextOverflow.Ellipsis
                                )
                                if (peerLink != null) {
                                    val badgeColor = when {
                                        peerLink.isDirect -> NodeDeckColors.Online
                                        peerLink.isTcpRelay -> NodeDeckColors.Offline
                                        else -> NodeDeckColors.Warning
                                    }
                                    BadgeChip(
                                        text = peerLink.transportBadge(),
                                        containerColor = badgeColor.copy(alpha = 0.14f),
                                        contentColor = badgeColor
                                    )
                                }
                                if (snapshot.sunshineBusy) {
                                    BadgeChip(
                                        text = AppLocalization.t("远控中", "In Use", lang),
                                        containerColor = NodeDeckColors.Warning.copy(alpha = 0.18f),
                                        contentColor = NodeDeckColors.Warning
                                    )
                                }
                            }
                            Text(
                                text = if (supportsSsh) host.loginTarget else host.hostName,
                                style = MaterialTheme.typography.labelSmall,
                                color = MaterialTheme.colorScheme.onSurfaceVariant,
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis
                            )
                        }
                    }
                },
                actions = {
                    IconButton(onClick = { viewModel.togglePinned(host.alias) }) {
                        Icon(
                            Icons.Default.PushPin,
                            contentDescription = "Pin",
                            tint = if (isPinned) MaterialTheme.colorScheme.primary else MaterialTheme.colorScheme.onSurfaceVariant
                        )
                    }
                    IconButton(onClick = { onEditHost(host) }) {
                        Icon(
                            Icons.Default.Edit,
                            contentDescription = "Edit",
                            tint = MaterialTheme.colorScheme.onSurfaceVariant
                        )
                    }
                    if (!isSelf) {
                        IconButton(onClick = { showDeleteConfirm = true }) {
                            Icon(
                                Icons.Default.Delete,
                                contentDescription = "Delete",
                                tint = MaterialTheme.colorScheme.error
                            )
                        }
                    }
                }
            )
        }
    ) { padding ->
        Column(
            modifier = Modifier
                .fillMaxSize()
                .padding(padding)
        ) {
            if (!supportsFiles && selectedTab == 2) {
                selectedTab = 1
            }
            if (!isSelf && !isMobile) {
                Surface(
                    modifier = Modifier
                        .fillMaxWidth()
                        .padding(horizontal = 16.dp, vertical = 6.dp)
                        .height(38.dp),
                    shape = RoundedCornerShape(11.dp),
                    color = MaterialTheme.colorScheme.surfaceVariant.copy(alpha = 0.72f)
                ) {
                    Row(
                        modifier = Modifier
                            .fillMaxSize()
                            .padding(3.dp),
                        horizontalArrangement = Arrangement.spacedBy(3.dp)
                    ) {
                        DetailSegmentTab(
                            modifier = Modifier.weight(1f),
                            label = AppLocalization.t("总览", "Overview", lang),
                            selected = selectedTab == 0,
                            onClick = { selectedTab = 0 }
                        )
                        DetailSegmentTab(
                            modifier = Modifier.weight(1f),
                            label = if (supportsSsh) AppLocalization.t("远控与网络", "Remote", lang) else AppLocalization.t("远程桌面", "Desktop", lang),
                            selected = selectedTab == 1,
                            onClick = { selectedTab = 1 }
                        )
                        if (supportsFiles) {
                            DetailSegmentTab(
                                modifier = Modifier.weight(1f),
                                label = if (supportsSsh) AppLocalization.t("终端与文件", "Files", lang) else AppLocalization.t("文件传输", "Files", lang),
                                selected = selectedTab == 2,
                                onClick = { selectedTab = 2 }
                            )
                        }
                    }
                }
            }

            when (selectedTab) {
                0 -> OverviewTab(
                    snapshot = snapshot,
                    lang = lang,
                    onEditHost = { onEditHost(host) },
                    onOpenRemoteTab = { selectedTab = 1 },
                    onOpenFiles = if (supportsFiles) {
                        { onOpenSftp(host, snapshot.peerHomeDirectory ?: snapshot.metrics?.homeDirectory ?: "~") }
                    } else null
                )
                1 -> RemoteAndNetworkTab(
                    host = host,
                    sunshine = sunshine,
                    resolution = resolution,
                    refreshRate = refreshRate,
                    forwards = hostForwards,
                    activeForwardIds = activeForwardIds,
                    lang = lang,
                    onSelectResolution = { viewModel.setStreamResolution(it) },
                    onSelectRefreshRate = { viewModel.setStreamRefreshRate(it) },
                    onLaunchStream = { cfg -> onLaunchStream(host, cfg, resolution, refreshRate) },
                    onLaunchSecondaryDisplay = { cfg, placement -> onLaunchSecondaryDisplay(host, cfg, placement) },
                    onOpenPair = {
                        viewModel.tryAutoPairOrOpenDialog(host, sunshine) {
                            showPairDialog = true
                        }
                    },
                    onUnpair = { viewModel.removeSunshineConfig(host.alias) },
                    onOpenProfile = { showProfileDialog = true },
                    onAddForward = { showAddForwardDialog = true },
                    onToggleForward = { cfg -> viewModel.togglePortForward(cfg, host) },
                    onDeleteForward = { id -> viewModel.deletePortForward(id) }
                )
                2 -> FilesAndToolsTab(
                    host = host,
                    snapshot = snapshot,
                    supportsSsh = supportsSsh,
                    lang = lang,
                    onOpenTerminal = { onOpenTerminal(host) },
                    onOpenSftp = { path -> onOpenSftp(host, path) },
                    onEditHost = { onEditHost(host) },
                    onDeleteHost = { showDeleteConfirm = true }
                )
            }
        }
    }

    if (showDeleteConfirm) {
        AlertDialog(
            onDismissRequest = { showDeleteConfirm = false },
            title = { Text(AppLocalization.t("确认删除设备", "Confirm Delete Host", lang)) },
            text = {
                Text(
                    AppLocalization.t(
                        "确定删除「${host.alias}」吗？若为云端设备将同步从账号设备列表中移除。",
                        "Remove \"${host.alias}\"? Cloud-synced devices will also be removed from your account.",
                        lang
                    )
                )
            },
            confirmButton = {
                TextButton(
                    onClick = {
                        showDeleteConfirm = false
                        viewModel.deleteHost(host.id)
                        onBack()
                    }
                ) {
                    Text(AppLocalization.t("确认删除", "Delete", lang), color = MaterialTheme.colorScheme.error)
                }
            },
            dismissButton = {
                TextButton(onClick = { showDeleteConfirm = false }) {
                    Text(AppLocalization.t("取消", "Cancel", lang))
                }
            }
        )
    }

    if (showPairDialog) {
        SunshinePairDialog(
            host = host,
            existingConfig = sunshine,
            viewModel = viewModel,
            onDismiss = { showPairDialog = false }
        )
    }

    if (showProfileDialog) {
        LinuxHostProfileDialog(
            host = host,
            initialProfile = viewModel.profileForHost(host.alias),
            viewModel = viewModel,
            onDismiss = { showProfileDialog = false }
        )
    }

    if (showAddForwardDialog) {
        PortForwardDialog(
            hostAlias = host.alias,
            onSave = { cfg ->
                viewModel.savePortForward(cfg)
                showAddForwardDialog = false
            },
            onDismiss = { showAddForwardDialog = false }
        )
    }
}

@Composable
private fun DetailSegmentTab(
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
private fun OverviewTab(
    snapshot: HostSnapshot,
    lang: AppLanguage,
    onEditHost: () -> Unit,
    onOpenRemoteTab: () -> Unit,
    onOpenFiles: (() -> Unit)? = null
) {
    val metrics = snapshot.metrics
    LazyColumn(
        modifier = Modifier.fillMaxSize(),
        contentPadding = PaddingValues(16.dp),
        verticalArrangement = Arrangement.spacedBy(12.dp)
    ) {
        if (metrics == null) {
            val rawErr = snapshot.errorMessage.orEmpty()
            val isPortRefused = rawErr.contains("ECONNREFUSED", ignoreCase = true) ||
                rawErr.contains("Connection refused", ignoreCase = true)
            val isAuthFail = rawErr.contains("Auth fail", ignoreCase = true) ||
                rawErr.contains("Auth cancel", ignoreCase = true) ||
                rawErr.contains("USERAUTH", ignoreCase = true)
            item {
                Surface(
                    modifier = Modifier.fillMaxWidth(),
                    shape = RoundedCornerShape(15.dp),
                    color = MaterialTheme.colorScheme.surface,
                    border = BorderStroke(0.8.dp, MaterialTheme.colorScheme.outline)
                ) {
                    Column(
                        modifier = Modifier.padding(18.dp),
                        verticalArrangement = Arrangement.spacedBy(10.dp)
                    ) {
                        Text(
                            text = when {
                                snapshot.state == HostConnectionState.CHECKING -> AppLocalization.t("正在后台静默探测节点状态…", "Probing node in background…", lang)
                                isPortRefused -> AppLocalization.t("目标电脑未开启 SSH（22 端口未监听）", "Host SSH Not Active (Port 22 Closed)", lang)
                                isAuthFail -> AppLocalization.t("SSH 需填写密码或密钥以展示性能面板", "Enter SSH Password/Key for Live Metrics", lang)
                                snapshot.state == HostConnectionState.ONLINE -> AppLocalization.t("节点在线 · 远程能力就绪", "Node Online · Remote Ready", lang)
                                snapshot.state == HostConnectionState.OFFLINE -> AppLocalization.t("节点当前离线（后台将自动重连监测）", "Node Offline (Auto-reconnecting)", lang)
                                else -> AppLocalization.t("后台实时监测中", "Monitoring in Background", lang)
                            },
                            style = MaterialTheme.typography.titleSmall,
                            fontWeight = FontWeight.SemiBold
                        )
                        Text(
                            text = when {
                                isPortRefused -> AppLocalization.t(
                                    "组网链路已通，但目标电脑未开启 OpenSSH 服务。若已运行 NodeDeck 桌面端，可直接免 SSH 使用远程桌面与高速文件传输。",
                                    "Mesh is reachable, but OpenSSH is not listening on port 22. Remote Desktop and Zero-SSH File Transfer remain available when NodeDeck desktop is running.",
                                    lang
                                )
                                isAuthFail -> AppLocalization.t(
                                    "目标主机已开启 SSH，补充登录密码或私钥后即可解锁 CPU/GPU 性能监控与终端。",
                                    "SSH is reachable on this host. Add your login password or SSH key to unlock live CPU/GPU metrics and terminal.",
                                    lang
                                )
                                snapshot.state == HostConnectionState.ONLINE -> AppLocalization.t(
                                    "该设备已在线；可直接连接远程桌面或高速传输文件，配置 SSH 凭据后还可查看实时 CPU/GPU 指标。",
                                    "This host is online. Stream Remote Desktop or transfer files now, or configure SSH credentials for live CPU/GPU metrics.",
                                    lang
                                )
                                else -> AppLocalization.t(
                                    "后台每 12 秒自动静默检测节点状态，上线后将无感恢复在线并自动同步能力。",
                                    "NodeDeck silently checks status in the background and restores online state automatically once reachable.",
                                    lang
                                )
                            },
                            style = MaterialTheme.typography.bodySmall,
                            color = MaterialTheme.colorScheme.onSurfaceVariant
                        )
                        if (rawErr.isNotBlank() && snapshot.state != HostConnectionState.CHECKING && snapshot.state != HostConnectionState.ONLINE) {
                            Text(
                                text = rawErr,
                                style = MaterialTheme.typography.labelSmall,
                                color = MaterialTheme.colorScheme.error
                            )
                        }
                        if (snapshot.state == HostConnectionState.ONLINE || onOpenFiles != null) {
                            Row(
                                modifier = Modifier.fillMaxWidth(),
                                horizontalArrangement = Arrangement.spacedBy(8.dp)
                            ) {
                                if (snapshot.state == HostConnectionState.ONLINE) {
                                    Button(
                                        modifier = Modifier.weight(1f),
                                        onClick = onOpenRemoteTab
                                    ) {
                                        Icon(Icons.Default.Computer, contentDescription = null, modifier = Modifier.size(16.dp))
                                        Spacer(Modifier.width(6.dp))
                                        Text(AppLocalization.t("远程桌面", "Desktop", lang), maxLines = 1)
                                    }
                                }
                                if (onOpenFiles != null) {
                                    OutlinedButton(
                                        modifier = Modifier.weight(1f),
                                        onClick = onOpenFiles
                                    ) {
                                        Icon(Icons.Default.SwapHoriz, contentDescription = null, modifier = Modifier.size(16.dp))
                                        Spacer(Modifier.width(6.dp))
                                        Text(AppLocalization.t("文件传输", "Files", lang), maxLines = 1)
                                    }
                                }
                            }
                        }
                        OutlinedButton(
                            modifier = Modifier.fillMaxWidth(),
                            onClick = onEditHost
                        ) {
                            Text(
                                AppLocalization.t(
                                    "配置 SSH 凭据（解锁性能监控 / 终端）",
                                    "Configure SSH Credentials (Metrics / Terminal)",
                                    lang
                                ),
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis
                            )
                        }
                    }
                }
            }
            return@LazyColumn
        }

        // System summary card
        item {
            SectionCard(title = AppLocalization.t("系统信息", "System Info", lang)) {
                KeyValueRow(AppLocalization.t("主机名", "Hostname", lang), metrics.hostname.ifBlank { snapshot.host.alias })
                val osLabel = if (metrics.arch.isNotBlank()) "${metrics.os} (${metrics.arch})" else metrics.os
                KeyValueRow(AppLocalization.t("系统", "OS", lang), osLabel)
                if (metrics.kernel.isNotBlank()) {
                    KeyValueRow(AppLocalization.t("内核", "Kernel", lang), metrics.kernel)
                }
                val uptimeLabel = metrics.uptimeText.ifBlank { DisplayFormat.uptime(metrics.uptimeSeconds) }
                KeyValueRow(AppLocalization.t("运行时长", "Uptime", lang), uptimeLabel)
                snapshot.latencyMs?.let {
                    KeyValueRow(if (snapshot.sshReachable) "SSH RTT" else "Mesh RTT", DisplayFormat.latency(it))
                }
            }
        }

        // CPU / RAM / Disk
        item {
            SectionCard(title = AppLocalization.t("算力与存储", "Compute & Storage", lang)) {
                val cpuTitle = if (metrics.cpuCores > 0) "CPU (${metrics.cpuCores} cores)" else "CPU"
                val hasLoad = metrics.load1 > 0.0 || metrics.load5 > 0.0 || metrics.load15 > 0.0
                val cpuDetail = if (hasLoad) {
                    "${metrics.cpuUsage.roundToInt()}% · Load ${String.format("%.2f / %.2f / %.2f", metrics.load1, metrics.load5, metrics.load15)}"
                } else {
                    "${metrics.cpuUsage.roundToInt()}%"
                }
                MetricProgressRow(
                    title = cpuTitle,
                    detail = cpuDetail,
                    fraction = (metrics.cpuUsage / 100.0).toFloat().coerceIn(0f, 1f),
                    color = MaterialTheme.colorScheme.primary
                )
                if (metrics.cpuModel.isNotBlank()) {
                    Text(metrics.cpuModel, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
                }
                Spacer(Modifier.height(6.dp))
                MetricProgressRow(
                    title = AppLocalization.t("内存", "Memory", lang),
                    detail = "${DisplayFormat.bytes(metrics.memUsedBytes)} / ${DisplayFormat.bytes(metrics.memTotalBytes)}",
                    fraction = metrics.memoryFraction.toFloat(),
                    color = MaterialTheme.colorScheme.secondary
                )
                if (metrics.swapTotalBytes > 0) {
                    val swapUsed = (metrics.swapTotalBytes - metrics.swapFreeBytes).coerceAtLeast(0L)
                    Text(
                        text = "Swap: ${DisplayFormat.bytes(swapUsed)} / ${DisplayFormat.bytes(metrics.swapTotalBytes)}",
                        style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.onSurfaceVariant
                    )
                }
                if (metrics.diskTotalBytes > 0L) {
                    Spacer(Modifier.height(6.dp))
                    val diskTitle = if (metrics.os.contains("win", ignoreCase = true)) {
                        AppLocalization.t("系统盘", "System Disk", lang)
                    } else {
                        AppLocalization.t("根磁盘 /", "Disk /", lang)
                    }
                    MetricProgressRow(
                        title = diskTitle,
                        detail = "${DisplayFormat.bytes(metrics.diskUsedBytes)} / ${DisplayFormat.bytes(metrics.diskTotalBytes)}",
                        fraction = metrics.diskFraction.toFloat(),
                        color = NodeDeckColors.Warning
                    )
                }
            }
        }

        // GPUs
        if (metrics.gpus.isNotEmpty()) {
            item {
                SectionCard(title = "GPU (${metrics.gpus.size})") {
                    metrics.gpus.forEachIndexed { idx, gpu ->
                        if (idx > 0) HorizontalDivider(modifier = Modifier.padding(vertical = 8.dp))
                        GpuRow(gpu)
                    }
                }
            }
        }

        // Slurm cluster nodes
        if (metrics.slurmNodes.isNotEmpty()) {
            item {
                SectionCard(title = "Slurm (${metrics.slurmNodes.size})") {
                    metrics.slurmNodes.take(12).forEach { node ->
                        Row(
                            modifier = Modifier.fillMaxWidth().padding(vertical = 3.dp),
                            horizontalArrangement = Arrangement.SpaceBetween
                        ) {
                            Text("${node.name} (${node.partition})", style = MaterialTheme.typography.bodySmall, fontWeight = FontWeight.Medium)
                            Text(
                                text = "${node.state} · CPU ${node.cpusAllocated}/${node.cpusTotal}",
                                style = MaterialTheme.typography.labelSmall,
                                color = MaterialTheme.colorScheme.onSurfaceVariant
                            )
                        }
                    }
                }
            }
        }

        // Top Processes
        if (metrics.processes.isNotEmpty()) {
            item {
                SectionCard(title = AppLocalization.t("高负载进程", "Top Processes", lang)) {
                    metrics.processes.forEach { proc ->
                        val shortName = proc.command
                            .trim()
                            .substringBefore(' ')
                            .substringAfterLast('/')
                            .ifBlank { proc.command.trim() }
                        Row(
                            modifier = Modifier.fillMaxWidth().padding(vertical = 3.dp),
                            horizontalArrangement = Arrangement.spacedBy(10.dp),
                            verticalAlignment = Alignment.CenterVertically
                        ) {
                            Text(
                                text = shortName,
                                style = MaterialTheme.typography.bodySmall,
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis,
                                modifier = Modifier.weight(1f)
                            )
                            Text(
                                text = "CPU ${String.format("%.1f", proc.cpuPercent)}% · MEM ${String.format("%.1f", proc.memPercent)}%",
                                style = MaterialTheme.typography.labelSmall,
                                color = MaterialTheme.colorScheme.onSurfaceVariant,
                                maxLines = 1,
                                softWrap = false
                            )
                        }
                    }
                }
            }
        }
    }
}

@Composable
private fun GpuRow(gpu: GPUInfo) {
    val accent = if (gpu.isAMD) NodeDeckColors.GpuAmd else NodeDeckColors.GpuNvidia
    Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
        Row(
            modifier = Modifier.fillMaxWidth(),
            horizontalArrangement = Arrangement.SpaceBetween,
            verticalAlignment = Alignment.CenterVertically
        ) {
            Text(gpu.name, style = MaterialTheme.typography.titleSmall, modifier = Modifier.weight(1f))
            if (gpu.isSleeping) {
                BadgeChip("Sleep", MaterialTheme.colorScheme.surfaceVariant)
            } else {
                val stats = buildList {
                    gpu.temperatureC?.let { add("${it.roundToInt()}°C") }
                    gpu.powerW?.let { add("${it.roundToInt()}W") }
                }.joinToString(" · ")
                if (stats.isNotEmpty()) {
                    Text(stats, style = MaterialTheme.typography.labelSmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
                }
            }
        }
        gpu.utilization?.let { util ->
            MetricProgressRow(
                title = "Core",
                detail = "${util.roundToInt()}%",
                fraction = (util / 100.0).toFloat().coerceIn(0f, 1f),
                color = accent
            )
        }
        gpu.memoryFraction?.let { frac ->
            val usedGb = (gpu.memoryUsedMB ?: 0.0) / 1024.0
            val totalGb = (gpu.memoryTotalMB ?: 0.0) / 1024.0
            MetricProgressRow(
                title = "VRAM",
                detail = String.format("%.1f / %.1f GB", usedGb, totalGb),
                fraction = frac.toFloat(),
                color = accent.copy(alpha = 0.78f)
            )
        }
    }
}

@Composable
private fun RemoteAndNetworkTab(
    host: SSHHost,
    sunshine: SunshineHostConfig?,
    resolution: StreamResolutionPreset,
    refreshRate: StreamRefreshRate,
    forwards: List<SSHPortForwardConfig>,
    activeForwardIds: Set<String>,
    lang: AppLanguage,
    onSelectResolution: (StreamResolutionPreset) -> Unit,
    onSelectRefreshRate: (StreamRefreshRate) -> Unit,
    onLaunchStream: (SunshineHostConfig) -> Unit,
    onLaunchSecondaryDisplay: (SunshineHostConfig, String) -> Unit,
    onOpenPair: () -> Unit,
    onUnpair: () -> Unit,
    onOpenProfile: () -> Unit,
    onAddForward: () -> Unit,
    onToggleForward: (SSHPortForwardConfig) -> Unit,
    onDeleteForward: (String) -> Unit
) {
    val context = LocalContext.current
    val autoMbps = StreamQualityMath.recommendedBitrateKbps(resolution.width, resolution.height, refreshRate.fps) / 1000

    LazyColumn(
        modifier = Modifier.fillMaxSize(),
        contentPadding = PaddingValues(16.dp),
        verticalArrangement = Arrangement.spacedBy(12.dp)
    ) {
        // Remote Desktop Client Card
        item {
            SectionCard(title = AppLocalization.t("远程桌面客户端 (Moonlight)", "Remote Desktop Client (Moonlight)", lang)) {
                Text(
                    text = AppLocalization.t(
                        "Android 端作为纯主控客户端，通过硬件 MediaCodec 解码直连远端 Sunshine / NodeDeck Host（不含本机被控服务）。",
                        "Android acts as a pure hardware-accelerated Moonlight controller connecting directly to remote Sunshine / NodeDeck Host.",
                        lang
                    ),
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant
                )
                Spacer(Modifier.height(8.dp))

                // Resolution & Refresh Rate selectors
                Text(AppLocalization.t("目标分辨率", "Resolution", lang), style = MaterialTheme.typography.labelMedium)
                Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    StreamResolutionPreset.entries.forEach { preset ->
                        ChoiceChip(
                            label = preset.label,
                            selected = preset == resolution,
                            onClick = { onSelectResolution(preset) }
                        )
                    }
                }

                Spacer(Modifier.height(6.dp))
                Row(
                    modifier = Modifier.fillMaxWidth(),
                    horizontalArrangement = Arrangement.SpaceBetween,
                    verticalAlignment = Alignment.CenterVertically
                ) {
                    Text(AppLocalization.t("目标刷新率", "Refresh Rate", lang), style = MaterialTheme.typography.labelMedium)
                    Text(
                        text = "${AppLocalization.t("自动码率", "Auto", lang)} ${autoMbps} Mbps",
                        style = MaterialTheme.typography.labelSmall,
                        color = MaterialTheme.colorScheme.primary
                    )
                }
                Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    StreamRefreshRate.entries.forEach { rate ->
                        ChoiceChip(
                            label = rate.label,
                            selected = rate == refreshRate,
                            onClick = { onSelectRefreshRate(rate) }
                        )
                    }
                }

                Spacer(Modifier.height(10.dp))

                if (sunshine != null) {
                    KeyValueRow(
                        AppLocalization.t("已配对目标", "Paired Endpoint", lang),
                        "${sunshine.address}:${sunshine.httpPort} (${sunshine.serverName.ifBlank { host.alias }})"
                    )
                    Spacer(Modifier.height(6.dp))
                    var extendPlacement by remember { mutableStateOf("right") }
                    Button(
                        modifier = Modifier.fillMaxWidth(),
                        onClick = { onLaunchStream(sunshine) }
                    ) {
                        Icon(Icons.Default.Computer, contentDescription = null, modifier = Modifier.size(18.dp))
                        Spacer(Modifier.width(8.dp))
                        Text(AppLocalization.t("连接远程桌面", "Stream Remote Desktop", lang))
                    }
                    OutlinedButton(
                        modifier = Modifier.fillMaxWidth(),
                        onClick = { onLaunchSecondaryDisplay(sunshine, extendPlacement) }
                    ) {
                        Icon(Icons.Default.DesktopWindows, contentDescription = null, modifier = Modifier.size(17.dp))
                        Spacer(Modifier.width(8.dp))
                        Text(AppLocalization.t("用作无线副屏（扩展显示器）", "Use as Wireless Secondary Display", lang))
                    }
                    Row(
                        modifier = Modifier.fillMaxWidth(),
                        horizontalArrangement = Arrangement.spacedBy(6.dp),
                        verticalAlignment = Alignment.CenterVertically
                    ) {
                        Text(
                            AppLocalization.t("副屏方位", "Side", lang),
                            style = MaterialTheme.typography.labelSmall,
                            color = MaterialTheme.colorScheme.onSurfaceVariant
                        )
                        listOf(
                            "left" to AppLocalization.t("左", "L", lang),
                            "right" to AppLocalization.t("右", "R", lang),
                            "top" to AppLocalization.t("上", "T", lang),
                            "bottom" to AppLocalization.t("下", "B", lang)
                        ).forEach { (key, lbl) ->
                            ChoiceChip(
                                label = lbl,
                                selected = extendPlacement == key,
                                onClick = { extendPlacement = key }
                            )
                        }
                    }
                    Row(
                        modifier = Modifier.fillMaxWidth(),
                        horizontalArrangement = Arrangement.spacedBy(8.dp),
                        verticalAlignment = Alignment.CenterVertically
                    ) {
                        OutlinedButton(
                            modifier = Modifier.weight(1f),
                            contentPadding = PaddingValues(horizontal = 10.dp, vertical = 8.dp),
                            onClick = onOpenPair
                        ) {
                            Text(
                                text = AppLocalization.t("重新配对", "Re-pair", lang),
                                maxLines = 1,
                                softWrap = false,
                                overflow = TextOverflow.Ellipsis
                            )
                        }
                        OutlinedButton(
                            modifier = Modifier.weight(1f),
                            contentPadding = PaddingValues(horizontal = 10.dp, vertical = 8.dp),
                            onClick = onOpenProfile
                        ) {
                            Icon(Icons.Default.Settings, contentDescription = null, modifier = Modifier.size(15.dp))
                            Spacer(Modifier.width(4.dp))
                            Text(
                                text = AppLocalization.t("多用户配置", "Profile", lang),
                                maxLines = 1,
                                softWrap = false,
                                overflow = TextOverflow.Ellipsis
                            )
                        }
                        IconButton(onClick = onUnpair) {
                            Icon(Icons.Default.Delete, contentDescription = "Unpair", tint = MaterialTheme.colorScheme.error)
                        }
                    }
                } else {
                    Row(
                        modifier = Modifier.fillMaxWidth(),
                        horizontalArrangement = Arrangement.spacedBy(8.dp)
                    ) {
                        Button(modifier = Modifier.weight(1f), onClick = onOpenPair) {
                            Icon(Icons.Default.Link, contentDescription = null, modifier = Modifier.size(16.dp))
                            Spacer(Modifier.width(6.dp))
                            Text(
                                AppLocalization.t("配对码配对", "Pair with Code", lang),
                                maxLines = 1,
                                softWrap = false,
                                overflow = TextOverflow.Ellipsis
                            )
                        }
                        OutlinedButton(onClick = onOpenProfile) {
                            Text(
                                AppLocalization.t("多用户配置", "Host Profile", lang),
                                maxLines = 1,
                                softWrap = false,
                                overflow = TextOverflow.Ellipsis
                            )
                        }
                    }
                }
            }
        }

        // Port Forwards Card
        item {
            SectionCard(
                title = AppLocalization.t("SSH 端口转发 (-L / -R / -D)", "SSH Port Forwards", lang),
                trailing = {
                    OutlinedButton(
                        onClick = onAddForward,
                        contentPadding = PaddingValues(horizontal = 10.dp, vertical = 4.dp)
                    ) {
                        Icon(Icons.Default.Add, contentDescription = null, modifier = Modifier.size(15.dp))
                        Spacer(Modifier.width(4.dp))
                        Text(AppLocalization.t("新建", "Add", lang), style = MaterialTheme.typography.labelMedium)
                    }
                }
            ) {
                if (forwards.isEmpty()) {
                    Text(
                        text = AppLocalization.t(
                            "暂无转发规则。可一键映射 Jupyter / TensorBoard / WebUI 或启动本地 SOCKS5 代理。",
                            "No tunnels yet. Forward Jupyter / TensorBoard / WebUI or start a local SOCKS5 proxy.",
                            lang
                        ),
                        style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.onSurfaceVariant
                    )
                } else {
                    forwards.forEachIndexed { idx, fwd ->
                        if (idx > 0) HorizontalDivider(modifier = Modifier.padding(vertical = 8.dp))
                        val active = activeForwardIds.contains(fwd.id)
                        Row(
                            modifier = Modifier.fillMaxWidth(),
                            verticalAlignment = Alignment.CenterVertically
                        ) {
                            Column(modifier = Modifier.weight(1f)) {
                                Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                                    BadgeChip(fwd.direction.flag, MaterialTheme.colorScheme.surfaceVariant)
                                    Text(fwd.label, style = MaterialTheme.typography.titleSmall)
                                }
                                Text(
                                    text = fwd.specSummary,
                                    style = MaterialTheme.typography.labelSmall,
                                    color = if (active) NodeDeckColors.Online else MaterialTheme.colorScheme.onSurfaceVariant
                                )
                            }
                            if (active && fwd.openableUrl != null) {
                                IconButton(onClick = {
                                    runCatching {
                                        context.startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(fwd.openableUrl)))
                                    }
                                }) {
                                    Icon(Icons.Default.OpenInBrowser, contentDescription = "Open")
                                }
                            }
                            IconButton(onClick = { onToggleForward(fwd) }) {
                                Icon(
                                    imageVector = if (active) Icons.Default.Stop else Icons.Default.PlayArrow,
                                    contentDescription = if (active) "Stop" else "Start",
                                    tint = if (active) NodeDeckColors.Offline else NodeDeckColors.Online
                                )
                            }
                            IconButton(onClick = { onDeleteForward(fwd.id) }) {
                                Icon(Icons.Default.Delete, contentDescription = "Delete", tint = MaterialTheme.colorScheme.onSurfaceVariant)
                            }
                        }
                    }
                }
            }
        }
    }
}

@Composable
private fun FilesAndToolsTab(
    host: SSHHost,
    snapshot: HostSnapshot,
    supportsSsh: Boolean,
    lang: AppLanguage,
    onOpenTerminal: () -> Unit,
    onOpenSftp: (String) -> Unit,
    onEditHost: () -> Unit,
    onDeleteHost: () -> Unit
) {
    val home = snapshot.peerHomeDirectory?.ifBlank { null }
        ?: snapshot.metrics?.homeDirectory?.ifBlank { null }
        ?: "~"
    val candidateDirs = snapshot.metrics?.candidateDirectories.orEmpty()

    LazyColumn(
        modifier = Modifier.fillMaxSize(),
        contentPadding = PaddingValues(16.dp),
        verticalArrangement = Arrangement.spacedBy(12.dp)
    ) {
        if (supportsSsh) {
            item {
                SectionCard(title = AppLocalization.t("交互式 SSH 终端", "Interactive SSH Terminal", lang)) {
                    Button(modifier = Modifier.fillMaxWidth(), onClick = onOpenTerminal) {
                        Icon(Icons.Default.Terminal, contentDescription = null, modifier = Modifier.size(18.dp))
                        Spacer(Modifier.width(8.dp))
                        Text(AppLocalization.t("打开 PTY 终端", "Open PTY Terminal", lang))
                    }
                }
            }
        }

        item {
            SectionCard(
                title = AppLocalization.t("文件传输与浏览", "File Transfer & Browser", lang),
                trailing = {
                    if (snapshot.fileAgentReachable) {
                        BadgeChip(
                            text = AppLocalization.t("Mesh 零 SSH 直传", "Mesh Direct", lang),
                            containerColor = NodeDeckColors.Online.copy(alpha = 0.14f),
                            contentColor = NodeDeckColors.Online
                        )
                    } else {
                        BadgeChip("SFTP", MaterialTheme.colorScheme.surfaceVariant)
                    }
                }
            ) {
                Button(modifier = Modifier.fillMaxWidth(), onClick = { onOpenSftp(home) }) {
                    Icon(
                        if (snapshot.fileAgentReachable) Icons.Default.SwapHoriz else Icons.Default.Folder,
                        contentDescription = null,
                        modifier = Modifier.size(18.dp)
                    )
                    Spacer(Modifier.width(8.dp))
                    Text("${AppLocalization.t("打开文件浏览器", "Open File Browser", lang)} ($home)", maxLines = 1, overflow = TextOverflow.Ellipsis)
                }
                if (candidateDirs.isNotEmpty()) {
                    Spacer(Modifier.height(6.dp))
                    Text(
                        text = AppLocalization.t("快速跳转目录", "Detected Directories", lang),
                        style = MaterialTheme.typography.labelMedium,
                        color = MaterialTheme.colorScheme.onSurfaceVariant
                    )
                    candidateDirs.forEach { dir ->
                        Row(
                            modifier = Modifier
                                .fillMaxWidth()
                                .clip(RoundedCornerShape(8.dp))
                                .clickable { onOpenSftp(dir) }
                                .padding(vertical = 8.dp, horizontal = 6.dp),
                            verticalAlignment = Alignment.CenterVertically
                        ) {
                            Icon(Icons.Default.Folder, contentDescription = null, tint = MaterialTheme.colorScheme.primary, modifier = Modifier.size(18.dp))
                            Spacer(Modifier.width(8.dp))
                            Text(dir, style = MaterialTheme.typography.bodySmall)
                        }
                    }
                }
            }
        }

        item {
            SectionCard(title = AppLocalization.t("节点管理", "Node Management", lang)) {
                Row(
                    modifier = Modifier.fillMaxWidth(),
                    horizontalArrangement = Arrangement.spacedBy(8.dp)
                ) {
                    OutlinedButton(modifier = Modifier.weight(1f), onClick = onEditHost) {
                        Icon(Icons.Default.Edit, contentDescription = null, modifier = Modifier.size(16.dp))
                        Spacer(Modifier.width(6.dp))
                        Text(AppLocalization.t("编辑节点", "Edit Node", lang))
                    }
                    OutlinedButton(modifier = Modifier.weight(1f), onClick = onDeleteHost) {
                        Icon(Icons.Default.Delete, contentDescription = null, tint = MaterialTheme.colorScheme.error, modifier = Modifier.size(16.dp))
                        Spacer(Modifier.width(6.dp))
                        Text(AppLocalization.t("删除节点", "Delete", lang), color = MaterialTheme.colorScheme.error)
                    }
                }
            }
        }
    }
}

@Composable
private fun SectionCard(
    title: String,
    trailing: (@Composable () -> Unit)? = null,
    content: @Composable () -> Unit
) {
    Surface(
        modifier = Modifier.fillMaxWidth(),
        shape = RoundedCornerShape(15.dp),
        color = MaterialTheme.colorScheme.surface,
        border = BorderStroke(0.8.dp, MaterialTheme.colorScheme.outline)
    ) {
        Column(
            modifier = Modifier.padding(14.dp),
            verticalArrangement = Arrangement.spacedBy(8.dp)
        ) {
            Row(
                modifier = Modifier.fillMaxWidth(),
                horizontalArrangement = Arrangement.SpaceBetween,
                verticalAlignment = Alignment.CenterVertically
            ) {
                Text(title, style = MaterialTheme.typography.titleSmall, fontWeight = FontWeight.SemiBold)
                trailing?.invoke()
            }
            content()
        }
    }
}

@Composable
private fun KeyValueRow(key: String, value: String) {
    Row(
        modifier = Modifier.fillMaxWidth(),
        horizontalArrangement = Arrangement.SpaceBetween
    ) {
        Text(key, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
        Text(value, style = MaterialTheme.typography.bodySmall, fontWeight = FontWeight.Medium)
    }
}

@Composable
private fun MetricProgressRow(title: String, detail: String, fraction: Float, color: Color) {
    Column(verticalArrangement = Arrangement.spacedBy(5.dp)) {
        Row(
            modifier = Modifier.fillMaxWidth(),
            horizontalArrangement = Arrangement.SpaceBetween
        ) {
            Text(title, style = MaterialTheme.typography.bodySmall, fontWeight = FontWeight.Medium)
            Text(detail, style = MaterialTheme.typography.labelSmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
        }
        SmoothMetricBar(
            fraction = fraction,
            color = color,
            height = 6.dp
        )
    }
}

@Composable
private fun ChoiceChip(label: String, selected: Boolean, onClick: () -> Unit) {
    Surface(
        shape = RoundedCornerShape(8.dp),
        color = if (selected) MaterialTheme.colorScheme.primary else MaterialTheme.colorScheme.surfaceVariant,
        modifier = Modifier.clickable(onClick = onClick)
    ) {
        Text(
            text = label,
            modifier = Modifier.padding(horizontal = 12.dp, vertical = 7.dp),
            style = MaterialTheme.typography.labelMedium,
            color = if (selected) MaterialTheme.colorScheme.onPrimary else MaterialTheme.colorScheme.onSurfaceVariant
        )
    }
}
