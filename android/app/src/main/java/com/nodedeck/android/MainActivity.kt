package com.nodedeck.android

import android.app.Activity
import android.graphics.Color as AndroidColor
import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.SystemBarStyle
import androidx.activity.compose.BackHandler
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.activity.result.contract.ActivityResultContracts
import androidx.activity.viewModels
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Checkbox
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.ui.Alignment
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.window.DialogProperties
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.unit.dp
import com.nodedeck.android.core.AppLocalization
import com.nodedeck.android.core.SSHHost
import kotlinx.coroutines.launch
import com.nodedeck.android.mesh.MeshConnectionState
import com.nodedeck.android.mesh.MeshRuntimeController
import com.nodedeck.android.stream.StreamActivity
import com.nodedeck.android.ui.AccountScreen
import com.nodedeck.android.ui.ArchitectureGuideDialog
import com.nodedeck.android.ui.CoopRoomsDialog
import com.nodedeck.android.ui.HostDetailScreen
import com.nodedeck.android.ui.HostEditorDialog
import com.nodedeck.android.ui.HostListScreen
import com.nodedeck.android.ui.ImportSshConfigDialog
import com.nodedeck.android.ui.MainViewModel
import com.nodedeck.android.ui.SftpBrowserScreen
import com.nodedeck.android.ui.TerminalScreen
import com.nodedeck.android.ui.theme.AppThemeMode
import com.nodedeck.android.ui.theme.NodeDeckTheme

private sealed class AppScreen {
    data object HostList : AppScreen()
    data object Account : AppScreen()
    data class HostDetail(val hostId: String) : AppScreen()
    data class Terminal(val hostId: String, val returnToDetail: Boolean) : AppScreen()
    data class Sftp(val hostId: String, val initialPath: String, val returnToDetail: Boolean) : AppScreen()
}

class MainActivity : ComponentActivity() {
    private val viewModel: MainViewModel by viewModels()
    private var promptedVpnConsent = false

    private val vpnConsentLauncher = registerForActivityResult(
        ActivityResultContracts.StartActivityForResult()
    ) { result ->
        if (result.resultCode == Activity.RESULT_OK) {
            MeshRuntimeController.start(this)
        }
    }

    private fun ensureAlwaysOnMeshRunning() {
        val store = NodeDeckApp.from(this).store
        if (!viewModel.accountSession.value.isLoggedIn || !store.isMeshAlwaysOn()) return
        val st = MeshRuntimeController.snapshot.value.state
        if (st == MeshConnectionState.CONNECTED || st == MeshConnectionState.CONNECTING) return
        val prepareIntent = MeshRuntimeController.prepareVpnIntent(this)
        if (prepareIntent == null) {
            MeshRuntimeController.start(this)
        } else if (!promptedVpnConsent) {
            promptedVpnConsent = true
            vpnConsentLauncher.launch(prepareIntent)
        }
    }

    override fun onNewIntent(intent: android.content.Intent) {
        super.onNewIntent(intent)
        viewModel.handleIncomingDeepLink(intent.dataString)
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        enableEdgeToEdge()
        ensureAlwaysOnMeshRunning()
        viewModel.handleIncomingDeepLink(intent?.dataString)

        val uiPrefs = getSharedPreferences("nodedeck_ui_prefs", MODE_PRIVATE)
        setContent {
            var themeMode by remember {
                mutableStateOf(AppThemeMode.fromKey(uiPrefs.getString("theme_mode", "system")))
            }
            val darkTheme = when (themeMode) {
                AppThemeMode.SYSTEM -> isSystemInDarkTheme()
                AppThemeMode.LIGHT -> false
                AppThemeMode.DARK -> true
            }
            LaunchedEffect(darkTheme) {
                enableEdgeToEdge(
                    statusBarStyle = if (darkTheme) {
                        SystemBarStyle.dark(AndroidColor.TRANSPARENT)
                    } else {
                        SystemBarStyle.light(AndroidColor.TRANSPARENT, AndroidColor.TRANSPARENT)
                    },
                    navigationBarStyle = if (darkTheme) {
                        SystemBarStyle.dark(AndroidColor.TRANSPARENT)
                    } else {
                        SystemBarStyle.light(AndroidColor.TRANSPARENT, AndroidColor.TRANSPARENT)
                    }
                )
            }

            NodeDeckTheme(darkTheme = darkTheme) {
                val hosts by viewModel.hosts.collectAsState()
                val resolution by viewModel.streamResolution.collectAsState()
                val refreshRate by viewModel.streamRefreshRate.collectAsState()
                val pendingHostAccess by viewModel.pendingHostAccess.collectAsState()
                val pendingStreamBusy by viewModel.pendingStreamBusy.collectAsState()
                val hasAcceptedAgreement by viewModel.hasAcceptedUserAgreement.collectAsState()
                val showUserAgreement by viewModel.showUserAgreement.collectAsState()
                val showCoopRooms by viewModel.showCoopRooms.collectAsState()
                val accountSession by viewModel.accountSession.collectAsState()
                val lang by AppLocalization.language.collectAsState()
                val uiScope = rememberCoroutineScope()

                var screen by remember { mutableStateOf<AppScreen>(AppScreen.HostList) }
                var editingHost by remember { mutableStateOf<SSHHost?>(null) }
                var showAddEditor by remember { mutableStateOf(false) }
                var showImportDialog by remember { mutableStateOf(false) }
                var showGuideDialog by remember { mutableStateOf(false) }

                BackHandler(enabled = screen !is AppScreen.HostList) {
                    screen = when (val s = screen) {
                        is AppScreen.HostList -> AppScreen.HostList
                        is AppScreen.Account -> AppScreen.HostList
                        is AppScreen.HostDetail -> AppScreen.HostList
                        is AppScreen.Terminal -> if (s.returnToDetail) AppScreen.HostDetail(s.hostId) else AppScreen.HostList
                        is AppScreen.Sftp -> if (s.returnToDetail) AppScreen.HostDetail(s.hostId) else AppScreen.HostList
                    }
                }

                when (val s = screen) {
                    is AppScreen.HostList -> {
                        HostListScreen(
                            viewModel = viewModel,
                            onSelectHost = { host -> screen = AppScreen.HostDetail(host.id) },
                            onQuickTerminal = { host -> screen = AppScreen.Terminal(host.id, returnToDetail = false) },
                            onQuickFiles = { host ->
                                viewModel.checkHostAccessOrPrompt(host, host.hostName) {
                                    screen = AppScreen.Sftp(host.id, "~", returnToDetail = false)
                                }
                            },
                            onQuickStream = { host, sunshine ->
                                viewModel.checkHostAccessOrPrompt(host, sunshine.address) {
                                    viewModel.checkHostStreamBusyOrLaunch(host, sunshine) {
                                        startActivity(
                                            StreamActivity.createIntent(
                                                context = this,
                                                hostId = host.id,
                                                address = sunshine.address,
                                                httpPort = sunshine.httpPort,
                                                width = resolution.width,
                                                height = resolution.height,
                                                fps = refreshRate.fps
                                            )
                                        )
                                    }
                                }
                            },
                            onAddHost = {
                                editingHost = null
                                showAddEditor = true
                            },
                            onImportSshConfig = { showImportDialog = true },
                            onOpenAccount = { screen = AppScreen.Account },
                            onOpenGuide = { showGuideDialog = true },
                            themeMode = themeMode,
                            onCycleTheme = {
                                val next = themeMode.next()
                                themeMode = next
                                uiPrefs.edit().putString("theme_mode", next.storageKey).apply()
                            }
                        )
                    }

                    is AppScreen.Account -> {
                        AccountScreen(
                            viewModel = viewModel,
                            onBack = { screen = AppScreen.HostList }
                        )
                    }

                    is AppScreen.HostDetail -> {
                        HostDetailScreen(
                            hostId = s.hostId,
                            viewModel = viewModel,
                            onBack = { screen = AppScreen.HostList },
                            onOpenTerminal = { host -> screen = AppScreen.Terminal(host.id, returnToDetail = true) },
                            onOpenSftp = { host, path ->
                                viewModel.checkHostAccessOrPrompt(host, host.hostName) {
                                    screen = AppScreen.Sftp(host.id, path, returnToDetail = true)
                                }
                            },
                            onLaunchStream = { host, sunshine, res, rate ->
                                viewModel.checkHostAccessOrPrompt(host, sunshine.address) {
                                    viewModel.checkHostStreamBusyOrLaunch(host, sunshine) {
                                        startActivity(
                                            StreamActivity.createIntent(
                                                context = this,
                                                hostId = host.id,
                                                address = sunshine.address,
                                                httpPort = sunshine.httpPort,
                                                width = res.width,
                                                height = res.height,
                                                fps = rate.fps
                                            )
                                        )
                                    }
                                }
                            },
                            onLaunchSecondaryDisplay = { host, sunshine, placement ->
                                viewModel.checkHostAccessOrPrompt(host, sunshine.address) {
                                    viewModel.checkHostStreamBusyOrLaunch(host, sunshine) {
                                        val dm = resources.displayMetrics
                                        val longSide = maxOf(dm.widthPixels, dm.heightPixels)
                                        val shortSide = minOf(dm.widthPixels, dm.heightPixels)
                                        val scale = if (longSide > 2560) 2560.0 / longSide else 1.0
                                        val nativeW = ((longSide * scale).toInt() / 16 * 16).coerceIn(1280, 2560)
                                        val nativeH = ((shortSide * scale).toInt() / 16 * 16).coerceIn(720, 1600)
                                        startActivity(
                                            StreamActivity.createIntent(
                                                context = this,
                                                hostId = host.id,
                                                address = sunshine.address,
                                                httpPort = sunshine.httpPort,
                                                width = nativeW,
                                                height = nativeH,
                                                fps = refreshRate.fps,
                                                enableVirtualDisplay = true,
                                                vdMode = "extend",
                                                vdPlacement = placement
                                            )
                                        )
                                    }
                                }
                            },
                            onEditHost = { host ->
                                editingHost = host
                                showAddEditor = true
                            }
                        )
                    }

                    is AppScreen.Terminal -> {
                        val host = hosts.firstOrNull { it.id == s.hostId }
                        if (host == null) {
                            screen = AppScreen.HostList
                        } else {
                            TerminalScreen(
                                host = host,
                                allHosts = hosts,
                                viewModel = viewModel,
                                onBack = {
                                    screen = if (s.returnToDetail) AppScreen.HostDetail(s.hostId) else AppScreen.HostList
                                }
                            )
                        }
                    }

                    is AppScreen.Sftp -> {
                        val host = hosts.firstOrNull { it.id == s.hostId }
                        if (host == null) {
                            screen = AppScreen.HostList
                        } else {
                            SftpBrowserScreen(
                                host = host,
                                allHosts = hosts,
                                initialPath = s.initialPath,
                                viewModel = viewModel,
                                onBack = {
                                    screen = if (s.returnToDetail) AppScreen.HostDetail(s.hostId) else AppScreen.HostList
                                }
                            )
                        }
                    }
                }

                pendingStreamBusy?.let { busyPrompt ->
                    AlertDialog(
                        onDismissRequest = { viewModel.dismissStreamBusyPrompt() },
                        title = {
                            Text(
                                AppLocalization.t(
                                    "「${busyPrompt.host.alias}」正在被远控中",
                                    "\"${busyPrompt.host.alias}\" Is Already in Use",
                                    lang
                                ),
                                fontWeight = FontWeight.Bold
                            )
                        },
                        text = {
                            Text(
                                AppLocalization.t(
                                    "「${busyPrompt.host.alias}」当前已有其他设备正在远程控制。为保证键鼠焦点与桌面安全，同一主机不支持多人同时控制（不同设备间如 1→2、3→4 可并行互不干扰）。\n\n继续连接将接管当前会话并断开原控制端。",
                                    "\"${busyPrompt.host.alias}\" is currently controlled by another device. A single host cannot be controlled by two clients simultaneously (independent pairs like 1→2 and 3→4 run in parallel).\n\nContinuing will take over the session and disconnect the previous controller.",
                                    lang
                                ),
                                style = MaterialTheme.typography.bodyMedium
                            )
                        },
                        confirmButton = {
                            TextButton(onClick = { viewModel.confirmStreamBusyTakeover() }) {
                                Text(
                                    AppLocalization.t("接管并连接", "Take Over & Connect", lang),
                                    color = MaterialTheme.colorScheme.error,
                                    fontWeight = FontWeight.Bold
                                )
                            }
                        },
                        dismissButton = {
                            TextButton(onClick = { viewModel.dismissStreamBusyPrompt() }) {
                                Text(AppLocalization.t("取消", "Cancel", lang))
                            }
                        }
                    )
                }

                if (showUserAgreement) {
                    val required = !hasAcceptedAgreement
                    AlertDialog(
                        onDismissRequest = { if (!required) viewModel.closeUserAgreement() },
                        properties = DialogProperties(
                            dismissOnBackPress = !required,
                            dismissOnClickOutside = !required
                        ),
                        title = {
                            Text(
                                AppLocalization.t(
                                    "用户须知、用户协议与开源致谢",
                                    "User Notice, Terms & Open-Source Credits",
                                    lang
                                ),
                                fontWeight = FontWeight.Bold
                            )
                        },
                        text = {
                            Column(
                                modifier = Modifier
                                    .heightIn(max = 420.dp)
                                    .verticalScroll(rememberScrollState())
                            ) {
                                Text(
                                    AppLocalization.t("一、开源软件借用与合规致谢", "1. Open-Source Acknowledgments", lang),
                                    style = MaterialTheme.typography.titleSmall,
                                    fontWeight = FontWeight.SemiBold
                                )
                                Spacer(Modifier.height(4.dp))
                                Text(
                                    AppLocalization.t(
                                        "NodeDeck 怀着诚挚的敬意借用并集成了以下优秀开源项目（完整源码与许可声明见仓库 LICENSE 与 THIRD_PARTY_LICENSES.md）：\n" +
                                            "• Sunshine（日 · 远程桌面被控端，GPL-3.0）：LizardByte/Sunshine\n" +
                                            "• Moonlight / moonlight-common-c（月 · 串流客户端协议，GPL-3.0）：moonlight-stream\n" +
                                            "• EasyTier（去中心化 P2P 虚拟局域网组网，LGPL-3.0）：EasyTier/EasyTier\n" +
                                            "• FFmpeg / SDL2 / libopus / OpenSSL：硬件解码、音频编解码与 TLS 安全通信。",
                                        "NodeDeck respectfully builds upon and integrates:\n" +
                                            "• Sunshine (GPL-3.0) — headless remote host engine (LizardByte/Sunshine)\n" +
                                            "• Moonlight / moonlight-common-c (GPL-3.0) — low-latency streaming client\n" +
                                            "• EasyTier (LGPL-3.0) — pure-Rust P2P virtual LAN mesh networking\n" +
                                            "• FFmpeg / SDL2 / libopus / OpenSSL — media & TLS libraries.",
                                        lang
                                    ),
                                    style = MaterialTheme.typography.bodySmall
                                )
                                Spacer(Modifier.height(10.dp))
                                HorizontalDivider()
                                Spacer(Modifier.height(10.dp))
                                Text(
                                    AppLocalization.t("二、安全与隐私须知（同账号联机零越权）", "2. Security & Privacy Notice", lang),
                                    style = MaterialTheme.typography.titleSmall,
                                    fontWeight = FontWeight.SemiBold
                                )
                                Spacer(Modifier.height(4.dp))
                                Text(
                                    AppLocalization.t(
                                        "• 仅限合法授权设备：仅可在本人拥有或已获明确许可的设备上使用远程桌面、文件、剪贴板与 SSH，严禁未授权远程访问。\n" +
                                            "• 同账号联机安全隔离：与好友共用账号联机 MC / 僵尸毁灭工程等局域网游戏时仅共享局域网通道；每台被控主机均有仅存本地的独立访问密码（永不上传服务器），首次输密连通后可选记住密码，也可随时重置密码或一键撤销授权。\n" +
                                            "• 本地隐私归属：密码、令牌与 SSH 密钥仅存于本机，不收集画面、文件或剪贴板数据。",
                                        "• Authorized Devices Only: Use remote control, files, clipboard, and SSH strictly on devices you own or are explicitly authorized to access.\n" +
                                            "• LAN Co-op Isolation: Same-account peers for LAN gaming cannot remote-control your PC without your host's strictly local Access Password.\n" +
                                            "• Local-First Privacy: Passwords, tokens, and SSH keys remain strictly on your device.",
                                        lang
                                    ),
                                    style = MaterialTheme.typography.bodySmall
                                )
                                Spacer(Modifier.height(10.dp))
                                HorizontalDivider()
                                Spacer(Modifier.height(10.dp))
                                Text(
                                    AppLocalization.t("三、用户协议与免责条款", "3. Terms & Disclaimer", lang),
                                    style = MaterialTheme.typography.titleSmall,
                                    fontWeight = FontWeight.SemiBold
                                )
                                Spacer(Modifier.height(4.dp))
                                Text(
                                    AppLocalization.t(
                                        "本软件按「现状（AS IS）」免费提供，不对网络波动、驱动/系统差异或误操作造成的损失承担责任。点击同意即表示你已阅读并接受上述用户须知、用户协议及对应开源许可证条款。",
                                        "Provided 'AS IS' without warranty. Clicking Agree confirms acceptance of these terms and upstream open-source licenses.",
                                        lang
                                    ),
                                    style = MaterialTheme.typography.bodySmall
                                )
                            }
                        },
                        confirmButton = {
                            TextButton(onClick = {
                                if (required) viewModel.acceptUserAgreement() else viewModel.closeUserAgreement()
                            }) {
                                Text(
                                    if (required) AppLocalization.t("我已阅读并同意", "I Agree & Continue", lang)
                                    else AppLocalization.t("关闭", "Close", lang),
                                    fontWeight = FontWeight.Bold
                                )
                            }
                        },
                        dismissButton = if (required) {
                            {
                                TextButton(onClick = { finishAffinity() }) {
                                    Text(
                                        AppLocalization.t("不同意并退出", "Decline & Exit", lang),
                                        color = MaterialTheme.colorScheme.error
                                    )
                                }
                            }
                        } else null
                    )
                }

                pendingHostAccess?.let { req ->
                    var pwd by remember(req) { mutableStateOf("") }
                    var rememberDevice by remember(req) { mutableStateOf(true) }
                    var verifying by remember(req) { mutableStateOf(false) }
                    var errText by remember(req) { mutableStateOf<String?>(null) }
                    AlertDialog(
                        onDismissRequest = { if (!verifying) viewModel.dismissHostAccessPrompt() },
                        title = { Text(AppLocalization.t("输入被控端访问密码", "Host Access Password", lang)) },
                        text = {
                            Column {
                                Text(
                                    text = AppLocalization.t(
                                        "需要验证 ${req.host.alias} (${req.peerAddress}) 的本机访问密码后才能远控或访问文件（在对方「本机被控端设置」中查看）。",
                                        "Verify the local access password of ${req.host.alias} (${req.peerAddress}) before connecting.",
                                        lang
                                    ),
                                    style = MaterialTheme.typography.bodySmall
                                )
                                Spacer(Modifier.height(10.dp))
                                OutlinedTextField(
                                    value = pwd,
                                    onValueChange = { pwd = it; errText = null },
                                    singleLine = true,
                                    visualTransformation = PasswordVisualTransformation(),
                                    placeholder = { Text("7K4M-9P2X") },
                                    modifier = Modifier.fillMaxWidth()
                                )
                                if (!errText.isNullOrBlank()) {
                                    Spacer(Modifier.height(6.dp))
                                    Text(
                                        text = errText!!,
                                        color = MaterialTheme.colorScheme.error,
                                        style = MaterialTheme.typography.bodySmall
                                    )
                                }
                                Spacer(Modifier.height(8.dp))
                                Row(
                                    verticalAlignment = Alignment.CenterVertically,
                                    modifier = Modifier.fillMaxWidth()
                                ) {
                                    Checkbox(
                                        checked = rememberDevice,
                                        onCheckedChange = { rememberDevice = it }
                                    )
                                    Text(
                                        text = AppLocalization.t(
                                            "记住此设备（更新或重启后依然无感直连）",
                                            "Remember this device (persists across updates)",
                                            lang
                                        ),
                                        style = MaterialTheme.typography.bodySmall
                                    )
                                }
                            }
                        },
                        confirmButton = {
                            TextButton(
                                enabled = !verifying && pwd.isNotBlank(),
                                onClick = {
                                    verifying = true
                                    errText = null
                                    uiScope.launch {
                                        val err = viewModel.verifyHostAccessPassword(pwd.trim(), req, rememberDevice)
                                        verifying = false
                                        if (err != null) errText = err
                                    }
                                }
                            ) {
                                Text(
                                    if (verifying) AppLocalization.t("验证中…", "Verifying…", lang)
                                    else AppLocalization.t("验证并连接", "Verify & Connect", lang)
                                )
                            }
                        },
                        dismissButton = {
                            TextButton(
                                enabled = !verifying,
                                onClick = { viewModel.dismissHostAccessPrompt() }
                            ) {
                                Text(AppLocalization.t("取消", "Cancel", lang))
                            }
                        }
                    )
                }

                if (showAddEditor) {
                    HostEditorDialog(
                        initialHost = editingHost,
                        existingKeys = viewModel.listPrivateKeys(),
                        onSavePrivateKey = { name, pem -> viewModel.savePrivateKey(name, pem) },
                        onSave = { host ->
                            viewModel.upsertHost(host)
                            showAddEditor = false
                            editingHost = null
                        },
                        onDismiss = {
                            showAddEditor = false
                            editingHost = null
                        }
                    )
                }

                if (showImportDialog) {
                    ImportSshConfigDialog(
                        onImport = { raw -> viewModel.importSshConfigText(raw) },
                        onDismiss = { showImportDialog = false }
                    )
                }

                if (showGuideDialog) {
                    ArchitectureGuideDialog(onDismiss = { showGuideDialog = false })
                }

                val pendingDeepLink by viewModel.pendingDeepLink.collectAsState()
                val showRemoteAssist by viewModel.showRemoteAssist.collectAsState()
                if (showCoopRooms) {
                    CoopRoomsDialog(
                        accountSession = accountSession,
                        lang = lang,
                        isAssistOnly = false,
                        pendingDeepLink = pendingDeepLink,
                        onConsumeDeepLink = { viewModel.consumePendingDeepLink() },
                        getClientIdentity = { viewModel.getPublicIdentityForCollab() },
                        onProfileUpdated = { name, av -> viewModel.updateAccountProfileLocal(name, av) },
                        onDismiss = { viewModel.closeCoopRooms() }
                    )
                }
                if (showRemoteAssist) {
                    CoopRoomsDialog(
                        accountSession = accountSession,
                        lang = lang,
                        isAssistOnly = true,
                        pendingDeepLink = pendingDeepLink,
                        onConsumeDeepLink = { viewModel.consumePendingDeepLink() },
                        getClientIdentity = { viewModel.getPublicIdentityForCollab() },
                        onProfileUpdated = { name, av -> viewModel.updateAccountProfileLocal(name, av) },
                        onDismiss = { viewModel.closeRemoteAssist() }
                    )
                }
            }
        }
    }

    override fun onResume() {
        super.onResume()
        viewModel.reloadStreamPreferences()
        ensureAlwaysOnMeshRunning()
    }
}
