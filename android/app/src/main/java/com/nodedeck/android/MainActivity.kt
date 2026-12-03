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
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import com.nodedeck.android.core.SSHHost
import com.nodedeck.android.mesh.MeshConnectionState
import com.nodedeck.android.mesh.MeshRuntimeController
import com.nodedeck.android.stream.StreamActivity
import com.nodedeck.android.ui.AccountScreen
import com.nodedeck.android.ui.ArchitectureGuideDialog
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

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        enableEdgeToEdge()
        ensureAlwaysOnMeshRunning()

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
                            onQuickFiles = { host -> screen = AppScreen.Sftp(host.id, "~", returnToDetail = false) },
                            onQuickStream = { host, sunshine ->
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
                            onOpenSftp = { host, path -> screen = AppScreen.Sftp(host.id, path, returnToDetail = true) },
                            onLaunchStream = { host, sunshine, res, rate ->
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
            }
        }
    }

    override fun onResume() {
        super.onResume()
        ensureAlwaysOnMeshRunning()
    }
}
