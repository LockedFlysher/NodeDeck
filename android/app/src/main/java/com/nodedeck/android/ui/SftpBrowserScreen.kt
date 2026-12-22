package com.nodedeck.android.ui

import android.content.ContentValues
import android.os.Build
import android.os.Environment
import android.provider.MediaStore
import android.provider.OpenableColumns
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material.icons.filled.ArrowUpward
import androidx.compose.material.icons.filled.Close
import androidx.compose.material.icons.filled.CreateNewFolder
import androidx.compose.material.icons.filled.DeleteOutline
import androidx.compose.material.icons.filled.Description
import androidx.compose.material.icons.filled.Download
import androidx.compose.material.icons.filled.Folder
import androidx.compose.material.icons.filled.Home
import androidx.compose.material.icons.filled.Upload
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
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
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.nodedeck.android.core.AppLocalization
import com.nodedeck.android.core.DisplayFormat
import com.nodedeck.android.core.PeerPermissionDeniedException
import com.nodedeck.android.core.PeerTransferProgress
import com.nodedeck.android.core.RemoteFileEntry
import com.nodedeck.android.core.SSHHost
import com.nodedeck.android.core.TransferConflictPolicy
import com.nodedeck.android.ui.theme.NodeDeckColors
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.io.File
import java.io.OutputStream
import java.util.concurrent.atomic.AtomicBoolean
import kotlin.math.roundToInt

private data class ActiveTransferUi(
    val isUpload: Boolean,
    val fileName: String,
    val progress: PeerTransferProgress,
    val cancelFlag: AtomicBoolean
)

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun SftpBrowserScreen(
    host: SSHHost,
    allHosts: List<SSHHost>,
    initialPath: String,
    viewModel: MainViewModel,
    onBack: () -> Unit
) {
    val lang by AppLocalization.language.collectAsState()
    val snapshots by viewModel.snapshots.collectAsState()
    val snapshot = snapshots[host.id]
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    val snackbarHostState = remember { SnackbarHostState() }

    val authToken = remember(host.id) { viewModel.currentPeerAuthToken() }
    var usePeerAgent by remember(host.id) { mutableStateOf(snapshot?.fileAgentReachable == true && authToken.isNotBlank()) }
    var currentPath by remember(host.id) { mutableStateOf(initialPath.ifBlank { "~" }) }
    var entries by remember { mutableStateOf<List<RemoteFileEntry>>(emptyList()) }
    var loading by remember { mutableStateOf(true) }
    var errorMsg by remember { mutableStateOf<String?>(null) }
    var previewTitle by remember { mutableStateOf<String?>(null) }
    var previewText by remember { mutableStateOf<String?>(null) }
    var conflictPolicy by remember { mutableStateOf(TransferConflictPolicy.RENAME) }
    var showMkdirDialog by remember { mutableStateOf(false) }
    var newFolderName by remember { mutableStateOf("") }
    var pendingDeleteItem by remember { mutableStateOf<RemoteFileEntry?>(null) }
    var activeTransfer by remember { mutableStateOf<ActiveTransferUi?>(null) }
    var transferJob by remember { mutableStateOf<Job?>(null) }
    var showRememberBanner by remember(host.id) { mutableStateOf(viewModel.isEphemeralHostAuth(host)) }

    androidx.compose.runtime.DisposableEffect(host.id) {
        onDispose {
            activeTransfer?.cancelFlag?.set(true)
            transferJob?.cancel()
            transferJob = null
            activeTransfer = null
            viewModel.revokeEphemeralHostAuth(host)
        }
    }

    fun loadDirectory(path: String, probePeerFirst: Boolean = false) {
        scope.launch {
            loading = true
            errorMsg = null
            val clientTok = viewModel.getHostClientToken(host)
            if (probePeerFirst && authToken.isNotBlank()) {
                val ping = viewModel.peerFileClient.ping(host.hostName, authToken, clientToken = clientTok, timeoutMs = 1100)
                usePeerAgent = ping != null && (!ping.authRequired || ping.authorized)
            }
            val result = if (usePeerAgent && authToken.isNotBlank()) {
                runCatching { viewModel.peerFileClient.listDirectory(host.hostName, authToken, path, clientToken = clientTok) }
            } else {
                runCatching { viewModel.sshManager.listDirectory(host, allHosts, path) }
            }
            result
                .onSuccess { (resolved, items) ->
                    currentPath = resolved
                    entries = items
                }
                .onFailure { err ->
                    // Never swallow macOS TCC / protected security path errors into SSH fallback
                    if (err is PeerPermissionDeniedException) {
                        errorMsg = err.message ?: "受保护文件夹无权限访问"
                    } else if (usePeerAgent) {
                        val fallback = runCatching { viewModel.sshManager.listDirectory(host, allHosts, path) }
                        if (fallback.isSuccess) {
                            usePeerAgent = false
                            val (resolved, items) = fallback.getOrThrow()
                            currentPath = resolved
                            entries = items
                        } else {
                            errorMsg = err.message ?: "Failed to list directory"
                        }
                    } else {
                        errorMsg = err.message ?: "Failed to list directory"
                    }
                }
            loading = false
        }
    }

    val uploadLauncher = rememberLauncherForActivityResult(ActivityResultContracts.OpenDocument()) { uri ->
        if (uri == null) return@rememberLauncherForActivityResult
        activeTransfer?.cancelFlag?.set(true)
        transferJob?.cancel()
        val cancelFlag = AtomicBoolean(false)
        transferJob = scope.launch {
            var fileName = "upload_${System.currentTimeMillis()}"
            var fileSize = -1L
            runCatching {
                context.contentResolver.query(uri, null, null, null, null)?.use { c ->
                    val nameIdx = c.getColumnIndex(OpenableColumns.DISPLAY_NAME)
                    val sizeIdx = c.getColumnIndex(OpenableColumns.SIZE)
                    if (c.moveToFirst()) {
                        if (nameIdx >= 0) c.getString(nameIdx)?.takeIf { it.isNotBlank() }?.let { fileName = it }
                        if (sizeIdx >= 0 && !c.isNull(sizeIdx)) fileSize = c.getLong(sizeIdx)
                    }
                }
            }
            activeTransfer = ActiveTransferUi(
                isUpload = true,
                fileName = fileName,
                progress = PeerTransferProgress(0L, fileSize.coerceAtLeast(0L), 0.0),
                cancelFlag = cancelFlag
            )
            runCatching {
                if (usePeerAgent && authToken.isNotBlank()) {
                    withContext(Dispatchers.IO) {
                        val stream = context.contentResolver.openInputStream(uri)
                            ?: throw IllegalStateException("Unable to read selected file")
                        try {
                            viewModel.peerFileClient.uploadStream(
                                host = host.hostName,
                                authToken = authToken,
                                remoteDir = currentPath,
                                fileName = fileName,
                                totalBytes = fileSize,
                                conflict = conflictPolicy,
                                inputStream = stream,
                                cancelFlag = cancelFlag,
                                clientToken = viewModel.getHostClientToken(host)
                            ) { prog ->
                                activeTransfer = activeTransfer?.copy(progress = prog)
                            }
                        } finally {
                            runCatching { stream.close() }
                        }
                    }
                } else {
                    val remoteDest = joinRemotePath(currentPath, fileName)
                    withContext(Dispatchers.IO) {
                        val stream = context.contentResolver.openInputStream(uri)
                            ?: throw IllegalStateException("Unable to read selected file")
                        try {
                            viewModel.sshManager.uploadRemoteFile(host, allHosts, remoteDest, stream)
                        } finally {
                            runCatching { stream.close() }
                        }
                    }
                    Pair(remoteDest, false)
                }
            }.onSuccess { (finalPath, skipped) ->
                activeTransfer = null
                val msg = if (skipped) {
                    AppLocalization.t("已跳过同名文件：$fileName", "Skipped existing file: $fileName", lang)
                } else {
                    AppLocalization.t("上传完成：${finalPath.substringAfterLast('/').substringAfterLast('\\')}", "Uploaded $fileName", lang)
                }
                snackbarHostState.showSnackbar(msg)
                loadDirectory(currentPath)
            }.onFailure { err ->
                activeTransfer = null
                val msg = if (err is CancellationException || cancelFlag.get()) {
                    AppLocalization.t("已取消上传", "Upload cancelled", lang)
                } else {
                    err.message ?: "Upload failed"
                }
                snackbarHostState.showSnackbar(msg)
            }
        }
    }

    LaunchedEffect(host.id, initialPath) {
        loadDirectory(initialPath.ifBlank { "~" }, probePeerFirst = true)
    }

    val conflictLabel = when (conflictPolicy) {
        TransferConflictPolicy.OVERWRITE -> AppLocalization.t("冲突:覆盖", "Overwrite", lang)
        TransferConflictPolicy.RENAME -> AppLocalization.t("冲突:重命名", "Rename", lang)
        TransferConflictPolicy.SKIP -> AppLocalization.t("冲突:跳过", "Skip", lang)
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
                navigationIcon = {
                    IconButton(onClick = onBack) {
                        Icon(Icons.AutoMirrored.Filled.ArrowBack, contentDescription = "Back")
                    }
                },
                title = {
                    Column {
                        Row(
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.spacedBy(6.dp)
                        ) {
                            Text(
                                text = host.alias,
                                style = MaterialTheme.typography.titleMedium,
                                fontWeight = FontWeight.Bold,
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis
                            )
                            BadgeChip(
                                text = if (usePeerAgent) AppLocalization.t("Mesh 直传", "Mesh Direct", lang) else "SFTP",
                                containerColor = if (usePeerAgent) NodeDeckColors.Online.copy(alpha = 0.14f) else MaterialTheme.colorScheme.surfaceVariant,
                                contentColor = if (usePeerAgent) NodeDeckColors.Online else MaterialTheme.colorScheme.onSurfaceVariant
                            )
                        }
                        Text(
                            text = currentPath,
                            style = MaterialTheme.typography.labelSmall,
                            color = MaterialTheme.colorScheme.onSurfaceVariant,
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis
                        )
                    }
                },
                actions = {
                    IconButton(onClick = { loadDirectory("~") }, modifier = Modifier.size(34.dp)) {
                        Icon(Icons.Default.Home, contentDescription = "Home", modifier = Modifier.size(19.dp))
                    }
                    IconButton(onClick = { loadDirectory(parentRemotePath(currentPath)) }, modifier = Modifier.size(34.dp)) {
                        Icon(Icons.Default.ArrowUpward, contentDescription = "Parent", modifier = Modifier.size(19.dp))
                    }
                    if (usePeerAgent) {
                        IconButton(onClick = { showMkdirDialog = true }, modifier = Modifier.size(34.dp)) {
                            Icon(Icons.Default.CreateNewFolder, contentDescription = "New Folder", modifier = Modifier.size(19.dp))
                        }
                    }
                    IconButton(onClick = { uploadLauncher.launch(arrayOf("*/*")) }, modifier = Modifier.size(36.dp)) {
                        Icon(
                            Icons.Default.Upload,
                            contentDescription = "Upload",
                            tint = MaterialTheme.colorScheme.primary,
                            modifier = Modifier.size(20.dp)
                        )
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
            if (showRememberBanner) {
                Surface(
                    color = MaterialTheme.colorScheme.primaryContainer.copy(alpha = 0.7f),
                    modifier = Modifier.fillMaxWidth()
                ) {
                    Row(
                        modifier = Modifier.padding(horizontal = 14.dp, vertical = 8.dp),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(8.dp)
                    ) {
                        Text(
                            text = AppLocalization.t("已验证连接，是否记住访问密码？", "Remember this host's access password?", lang),
                            style = MaterialTheme.typography.bodySmall,
                            modifier = Modifier.weight(1f)
                        )
                        TextButton(onClick = { showRememberBanner = false }) {
                            Text(AppLocalization.t("仅本次", "One-Time", lang))
                        }
                        TextButton(onClick = {
                            showRememberBanner = false
                            viewModel.rememberHostAuth(host)
                        }) {
                            Text(AppLocalization.t("记住密码", "Remember", lang), fontWeight = FontWeight.SemiBold)
                        }
                    }
                }
            }
            // Pinned sticky path & "返回上一级" navigation bar above LazyColumn (never scrolls out of view)
            Surface(
                color = MaterialTheme.colorScheme.surface.copy(alpha = 0.96f),
                modifier = Modifier.fillMaxWidth()
            ) {
                Column(modifier = Modifier.fillMaxWidth()) {
                    Row(
                        modifier = Modifier
                            .fillMaxWidth()
                            .padding(horizontal = 14.dp, vertical = 7.dp),
                        horizontalArrangement = Arrangement.spacedBy(8.dp),
                        verticalAlignment = Alignment.CenterVertically
                    ) {
                        Surface(
                            shape = RoundedCornerShape(8.dp),
                            color = MaterialTheme.colorScheme.primary.copy(alpha = 0.11f),
                            modifier = Modifier
                                .clip(RoundedCornerShape(8.dp))
                                .clickable { loadDirectory(parentRemotePath(currentPath)) }
                        ) {
                            Row(
                                modifier = Modifier.padding(horizontal = 8.dp, vertical = 5.dp),
                                verticalAlignment = Alignment.CenterVertically,
                                horizontalArrangement = Arrangement.spacedBy(4.dp)
                            ) {
                                Icon(
                                    imageVector = Icons.Default.ArrowUpward,
                                    contentDescription = AppLocalization.t("返回上一级", "Up", lang),
                                    tint = MaterialTheme.colorScheme.primary,
                                    modifier = Modifier.size(14.dp)
                                )
                                Text(
                                    text = AppLocalization.t("返回上一级", "Up", lang),
                                    style = MaterialTheme.typography.labelSmall,
                                    fontWeight = FontWeight.SemiBold,
                                    color = MaterialTheme.colorScheme.primary,
                                    maxLines = 1,
                                    softWrap = false
                                )
                            }
                        }
                        Text(
                            text = "${entries.size} ${AppLocalization.t("项", "items", lang)}",
                            style = MaterialTheme.typography.labelSmall,
                            color = MaterialTheme.colorScheme.onSurfaceVariant,
                            modifier = Modifier.weight(1f),
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis
                        )
                        if (usePeerAgent) {
                            Surface(
                                shape = RoundedCornerShape(8.dp),
                                color = MaterialTheme.colorScheme.surface,
                                border = BorderStroke(0.8.dp, MaterialTheme.colorScheme.outline),
                                modifier = Modifier
                                    .clip(RoundedCornerShape(8.dp))
                                    .clickable { conflictPolicy = conflictPolicy.next() }
                            ) {
                                Text(
                                    text = conflictLabel,
                                    modifier = Modifier.padding(horizontal = 8.dp, vertical = 4.dp),
                                    style = MaterialTheme.typography.labelSmall,
                                    color = MaterialTheme.colorScheme.onSurface
                                )
                            }
                        }
                    }
                    HorizontalDivider(
                        thickness = 0.6.dp,
                        color = MaterialTheme.colorScheme.outline.copy(alpha = 0.45f)
                    )
                }
            }

            // Live Transfer Progress Banner with Cancel
            activeTransfer?.let { tx ->
                Surface(
                    modifier = Modifier
                        .fillMaxWidth()
                        .padding(horizontal = 14.dp, vertical = 4.dp),
                    shape = RoundedCornerShape(13.dp),
                    color = MaterialTheme.colorScheme.surface,
                    border = BorderStroke(1.dp, MaterialTheme.colorScheme.primary.copy(alpha = 0.35f))
                ) {
                    Column(
                        modifier = Modifier.padding(12.dp),
                        verticalArrangement = Arrangement.spacedBy(6.dp)
                    ) {
                        Row(
                            modifier = Modifier.fillMaxWidth(),
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.SpaceBetween
                        ) {
                            Column(modifier = Modifier.weight(1f)) {
                                Text(
                                    text = "${if (tx.isUpload) AppLocalization.t("上传中", "Uploading", lang) else AppLocalization.t("下载中", "Downloading", lang)} · ${tx.fileName}",
                                    style = MaterialTheme.typography.labelMedium,
                                    fontWeight = FontWeight.SemiBold,
                                    maxLines = 1,
                                    overflow = TextOverflow.Ellipsis
                                )
                                val speedStr = formatSpeed(tx.progress.bytesPerSec)
                                val pct = (tx.progress.fraction * 100f).roundToInt()
                                Text(
                                    text = "${DisplayFormat.bytes(tx.progress.transferredBytes)} / ${DisplayFormat.bytes(tx.progress.totalBytes)} · $pct% · $speedStr",
                                    style = MaterialTheme.typography.labelSmall,
                                    color = MaterialTheme.colorScheme.primary
                                )
                            }
                            IconButton(
                                onClick = {
                                    tx.cancelFlag.set(true)
                                    transferJob?.cancel()
                                },
                                modifier = Modifier.size(30.dp)
                            ) {
                                Icon(
                                    Icons.Default.Close,
                                    contentDescription = "Cancel Transfer",
                                    tint = MaterialTheme.colorScheme.error,
                                    modifier = Modifier.size(18.dp)
                                )
                            }
                        }
                        SmoothMetricBar(
                            fraction = tx.progress.fraction,
                            color = MaterialTheme.colorScheme.primary,
                            height = 5.dp
                        )
                    }
                }
            }

            Box(modifier = Modifier.weight(1f).fillMaxWidth()) {
                when {
                    loading -> CircularProgressIndicator(modifier = Modifier.align(Alignment.Center))
                    errorMsg != null -> {
                        Column(
                            modifier = Modifier.align(Alignment.Center).padding(20.dp),
                            horizontalAlignment = Alignment.CenterHorizontally,
                            verticalArrangement = Arrangement.spacedBy(8.dp)
                        ) {
                            Text(errorMsg!!, color = MaterialTheme.colorScheme.error, style = MaterialTheme.typography.bodySmall)
                            TextButton(onClick = { loadDirectory(currentPath, probePeerFirst = true) }) {
                                Text(AppLocalization.t("重试", "Retry", lang))
                            }
                        }
                    }
                    entries.isEmpty() -> {
                        Text(
                            text = AppLocalization.t("空目录", "Empty directory", lang),
                            modifier = Modifier.align(Alignment.Center),
                            color = MaterialTheme.colorScheme.onSurfaceVariant
                        )
                    }
                    else -> {
                        LazyColumn(
                            modifier = Modifier.fillMaxSize(),
                            contentPadding = PaddingValues(horizontal = 12.dp, vertical = 6.dp),
                            verticalArrangement = Arrangement.spacedBy(6.dp)
                        ) {
                            items(entries, key = { it.fullPath }) { item ->
                                Surface(
                                    modifier = Modifier
                                        .fillMaxWidth()
                                        .clip(RoundedCornerShape(12.dp))
                                        .clickable {
                                            if (item.isDirectory) {
                                                loadDirectory(item.fullPath)
                                            } else {
                                                scope.launch {
                                                    runCatching {
                                                        if (usePeerAgent && authToken.isNotBlank()) {
                                                            viewModel.peerFileClient.readPreviewBytes(host.hostName, authToken, item.fullPath, clientToken = viewModel.getHostClientToken(host))
                                                        } else {
                                                            viewModel.sshManager.readRemoteFileBytes(host, allHosts, item.fullPath, maxBytes = 128 * 1024)
                                                        }
                                                    }.onSuccess { bytes ->
                                                        previewTitle = item.name
                                                        previewText = String(bytes, Charsets.UTF_8)
                                                    }.onFailure {
                                                        snackbarHostState.showSnackbar(it.message ?: "Preview failed")
                                                    }
                                                }
                                            }
                                        },
                                    shape = RoundedCornerShape(12.dp),
                                    color = MaterialTheme.colorScheme.surface,
                                    border = BorderStroke(0.6.dp, MaterialTheme.colorScheme.outline)
                                ) {
                                    Row(
                                        modifier = Modifier
                                            .fillMaxWidth()
                                            .padding(horizontal = 12.dp, vertical = 10.dp),
                                        verticalAlignment = Alignment.CenterVertically
                                    ) {
                                        Surface(
                                            shape = RoundedCornerShape(8.dp),
                                            color = if (item.isDirectory) {
                                                MaterialTheme.colorScheme.primary.copy(alpha = 0.12f)
                                            } else {
                                                MaterialTheme.colorScheme.surfaceVariant
                                            },
                                            modifier = Modifier.size(34.dp)
                                        ) {
                                            Box(contentAlignment = Alignment.Center) {
                                                Icon(
                                                    imageVector = if (item.isDirectory) Icons.Default.Folder else Icons.Default.Description,
                                                    contentDescription = null,
                                                    tint = if (item.isDirectory) MaterialTheme.colorScheme.primary else MaterialTheme.colorScheme.onSurfaceVariant,
                                                    modifier = Modifier.size(18.dp)
                                                )
                                            }
                                        }
                                        Spacer(Modifier.width(10.dp))
                                        Column(modifier = Modifier.weight(1f)) {
                                            Text(
                                                text = item.name,
                                                style = MaterialTheme.typography.bodyMedium,
                                                fontWeight = FontWeight.Medium,
                                                maxLines = 1,
                                                overflow = TextOverflow.Ellipsis
                                            )
                                            Text(
                                                text = if (item.isDirectory) AppLocalization.t("文件夹", "Folder", lang) else DisplayFormat.bytes(item.sizeBytes),
                                                style = MaterialTheme.typography.labelSmall,
                                                color = MaterialTheme.colorScheme.onSurfaceVariant
                                            )
                                        }
                                        if (!item.isDirectory) {
                                            IconButton(
                                                onClick = {
                                                    activeTransfer?.cancelFlag?.set(true)
                                                    transferJob?.cancel()
                                                    val cancelFlag = AtomicBoolean(false)
                                                    transferJob = scope.launch {
                                                        activeTransfer = ActiveTransferUi(
                                                            isUpload = false,
                                                            fileName = item.name,
                                                            progress = PeerTransferProgress(0L, item.sizeBytes, 0.0),
                                                            cancelFlag = cancelFlag
                                                        )
                                                        runCatching {
                                                            if (usePeerAgent && authToken.isNotBlank()) {
                                                                withContext(Dispatchers.IO) {
                                                                    openDownloadOutputStream(context, item.name) { out ->
                                                                        viewModel.peerFileClient.downloadStream(
                                                                            host = host.hostName,
                                                                            authToken = authToken,
                                                                            remotePath = item.fullPath,
                                                                            expectedBytes = item.sizeBytes,
                                                                            outputStream = out,
                                                                            cancelFlag = cancelFlag,
                                                                            clientToken = viewModel.getHostClientToken(host)
                                                                        ) { prog ->
                                                                            activeTransfer = activeTransfer?.copy(progress = prog)
                                                                        }
                                                                    }
                                                                }
                                                            } else {
                                                                val bytes = viewModel.sshManager.readRemoteFileBytes(
                                                                    host, allHosts, item.fullPath, maxBytes = 50 * 1024 * 1024
                                                                )
                                                                withContext(Dispatchers.IO) {
                                                                    saveToDownloads(context, item.name, bytes)
                                                                }
                                                            }
                                                        }.onSuccess { savedPath ->
                                                            activeTransfer = null
                                                            snackbarHostState.showSnackbar(
                                                                AppLocalization.t("已保存到 $savedPath", "Saved to $savedPath", lang)
                                                            )
                                                        }.onFailure { err ->
                                                            activeTransfer = null
                                                            val msg = if (err is CancellationException || cancelFlag.get()) {
                                                                AppLocalization.t("已取消下载", "Download cancelled", lang)
                                                            } else {
                                                                err.message ?: "Download failed"
                                                            }
                                                            snackbarHostState.showSnackbar(msg)
                                                        }
                                                    }
                                                },
                                                modifier = Modifier.size(34.dp)
                                            ) {
                                                Icon(
                                                    Icons.Default.Download,
                                                    contentDescription = "Download",
                                                    tint = MaterialTheme.colorScheme.primary,
                                                    modifier = Modifier.size(19.dp)
                                                )
                                            }
                                        }
                                        if (usePeerAgent) {
                                            IconButton(
                                                onClick = { pendingDeleteItem = item },
                                                modifier = Modifier.size(32.dp)
                                            ) {
                                                Icon(
                                                    Icons.Default.DeleteOutline,
                                                    contentDescription = "Delete",
                                                    tint = MaterialTheme.colorScheme.onSurfaceVariant,
                                                    modifier = Modifier.size(18.dp)
                                                )
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    if (showMkdirDialog) {
        AlertDialog(
            onDismissRequest = { showMkdirDialog = false },
            title = { Text(AppLocalization.t("新建文件夹", "New Folder", lang)) },
            text = {
                OutlinedTextField(
                    value = newFolderName,
                    onValueChange = { newFolderName = it },
                    singleLine = true,
                    placeholder = { Text(AppLocalization.t("输入文件夹名称", "Folder name", lang)) }
                )
            },
            confirmButton = {
                TextButton(
                    onClick = {
                        val name = newFolderName.trim()
                        if (name.isNotEmpty()) {
                            showMkdirDialog = false
                            newFolderName = ""
                            scope.launch {
                                runCatching {
                                    viewModel.peerFileClient.mkdir(host.hostName, authToken, joinRemotePath(currentPath, name), clientToken = viewModel.getHostClientToken(host))
                                }.onSuccess {
                                    loadDirectory(currentPath)
                                }.onFailure {
                                    snackbarHostState.showSnackbar(it.message ?: "Create folder failed")
                                }
                            }
                        }
                    }
                ) { Text(AppLocalization.t("创建", "Create", lang)) }
            },
            dismissButton = {
                TextButton(onClick = { showMkdirDialog = false }) {
                    Text(AppLocalization.t("取消", "Cancel", lang))
                }
            }
        )
    }

    pendingDeleteItem?.let { target ->
        AlertDialog(
            onDismissRequest = { pendingDeleteItem = null },
            title = { Text(AppLocalization.t("确认删除", "Confirm Delete", lang)) },
            text = { Text("${AppLocalization.t("确定删除", "Delete", lang)} \"${target.name}\"?") },
            confirmButton = {
                TextButton(onClick = {
                    val item = target
                    pendingDeleteItem = null
                    scope.launch {
                        runCatching {
                            viewModel.peerFileClient.delete(host.hostName, authToken, item.fullPath, clientToken = viewModel.getHostClientToken(host))
                        }.onSuccess {
                            loadDirectory(currentPath)
                        }.onFailure {
                            snackbarHostState.showSnackbar(it.message ?: "Delete failed")
                        }
                    }
                }) {
                    Text(AppLocalization.t("删除", "Delete", lang), color = MaterialTheme.colorScheme.error)
                }
            },
            dismissButton = {
                TextButton(onClick = { pendingDeleteItem = null }) {
                    Text(AppLocalization.t("取消", "Cancel", lang))
                }
            }
        )
    }

    if (previewTitle != null && previewText != null) {
        AlertDialog(
            onDismissRequest = {
                previewTitle = null
                previewText = null
            },
            title = { Text(previewTitle!!, maxLines = 1, overflow = TextOverflow.Ellipsis) },
            text = {
                Surface(
                    shape = RoundedCornerShape(8.dp),
                    color = MaterialTheme.colorScheme.surfaceVariant
                ) {
                    Text(
                        text = previewText!!,
                        modifier = Modifier
                            .fillMaxWidth()
                            .padding(10.dp)
                            .verticalScroll(rememberScrollState()),
                        fontFamily = FontFamily.Monospace,
                        fontSize = 11.5.sp
                    )
                }
            },
            confirmButton = {
                TextButton(onClick = {
                    previewTitle = null
                    previewText = null
                }) {
                    Text(AppLocalization.t("关闭", "Close", lang))
                }
            }
        )
    }
}

private fun isWindowsPath(path: String): Boolean =
    path.length >= 2 && path[1] == ':' || path.contains('\\')

private fun joinRemotePath(dir: String, child: String): String {
    if (isWindowsPath(dir)) {
        val clean = dir.trimEnd('\\', '/')
        return "$clean\\$child"
    }
    return if (dir.endsWith("/")) "$dir$child" else "$dir/$child"
}

private fun parentRemotePath(path: String): String {
    if (isWindowsPath(path)) {
        val clean = path.trimEnd('\\', '/')
        val idx = maxOf(clean.lastIndexOf('\\'), clean.lastIndexOf('/'))
        if (idx <= 2) return clean.take(2) + "\\"
        return clean.substring(0, idx)
    }
    val parent = path.trimEnd('/').substringBeforeLast('/', "/")
    return parent.ifBlank { "/" }
}

private fun formatSpeed(bytesPerSec: Double): String {
    if (bytesPerSec <= 0.0) return "—"
    return when {
        bytesPerSec >= 1024.0 * 1024.0 -> String.format("%.1f MB/s", bytesPerSec / (1024.0 * 1024.0))
        bytesPerSec >= 1024.0 -> String.format("%.0f KB/s", bytesPerSec / 1024.0)
        else -> "${bytesPerSec.roundToInt()} B/s"
    }
}

private suspend fun openDownloadOutputStream(
    context: android.content.Context,
    fileName: String,
    writer: suspend (OutputStream) -> Unit
): String {
    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
        val values = ContentValues().apply {
            put(MediaStore.Downloads.DISPLAY_NAME, fileName)
            put(MediaStore.Downloads.RELATIVE_PATH, "${Environment.DIRECTORY_DOWNLOADS}/NodeDeck")
        }
        val uri = context.contentResolver.insert(MediaStore.Downloads.EXTERNAL_CONTENT_URI, values)
            ?: throw IllegalStateException("Cannot create download entry")
        val out = context.contentResolver.openOutputStream(uri)
            ?: throw IllegalStateException("Cannot write download file")
        try {
            writer(out)
            return "Downloads/NodeDeck/$fileName"
        } catch (t: Throwable) {
            runCatching { context.contentResolver.delete(uri, null, null) }
            throw t
        } finally {
            runCatching { out.close() }
        }
    } else {
        val dir = File(context.getExternalFilesDir(Environment.DIRECTORY_DOWNLOADS), "NodeDeck").apply { mkdirs() }
        val file = File(dir, fileName)
        val out = file.outputStream()
        try {
            writer(out)
            return file.absolutePath
        } catch (t: Throwable) {
            runCatching { file.delete() }
            throw t
        } finally {
            runCatching { out.close() }
        }
    }
}

private fun saveToDownloads(context: android.content.Context, fileName: String, bytes: ByteArray): String {
    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
        val values = ContentValues().apply {
            put(MediaStore.Downloads.DISPLAY_NAME, fileName)
            put(MediaStore.Downloads.RELATIVE_PATH, "${Environment.DIRECTORY_DOWNLOADS}/NodeDeck")
        }
        val uri = context.contentResolver.insert(MediaStore.Downloads.EXTERNAL_CONTENT_URI, values)
            ?: throw IllegalStateException("Cannot create download entry")
        context.contentResolver.openOutputStream(uri)?.use { it.write(bytes) }
            ?: throw IllegalStateException("Cannot write download file")
        return "Downloads/NodeDeck/$fileName"
    } else {
        val dir = File(context.getExternalFilesDir(Environment.DIRECTORY_DOWNLOADS), "NodeDeck").apply { mkdirs() }
        val file = File(dir, fileName)
        file.writeBytes(bytes)
        return file.absolutePath
    }
}
