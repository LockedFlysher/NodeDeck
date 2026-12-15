package com.nodedeck.android.ui

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.FilterChip
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.nodedeck.android.core.AppLocalization
import com.nodedeck.android.core.LinuxHostDisplayMode
import com.nodedeck.android.core.LinuxHostProfile
import com.nodedeck.android.core.SSHHost
import com.nodedeck.android.core.SunshineClient
import com.nodedeck.android.core.SunshineHostConfig

@Composable
fun SunshinePairDialog(
    host: SSHHost,
    existingConfig: SunshineHostConfig?,
    viewModel: MainViewModel,
    onDismiss: () -> Unit
) {
    val lang by AppLocalization.language.collectAsState()
    val accountSession by viewModel.accountSession.collectAsState()
    // 0 = Unified Host Pairing Code (Local Access Password via PeerFS :48025), 1 = SSH Fallback, 2 = 4-digit PIN
    var mode by remember { mutableIntStateOf(0) }
    var accessPassword by remember { mutableStateOf("") }
    var rememberDevice by remember { mutableStateOf(true) }
    var address by remember { mutableStateOf(existingConfig?.address ?: host.hostName) }
    var httpPortText by remember { mutableStateOf((existingConfig?.httpPort ?: 47989).toString()) }
    var pin by remember { mutableStateOf(SunshineClient.generateRandomPin()) }
    var busy by remember { mutableStateOf(false) }
    var errorMsg by remember { mutableStateOf<String?>(null) }

    AlertDialog(
        onDismissRequest = { if (!busy) onDismiss() },
        title = { Text(AppLocalization.t("配对 ${host.alias}", "Pair ${host.alias}", lang)) },
        text = {
            Column(
                modifier = Modifier.fillMaxWidth().verticalScroll(rememberScrollState()),
                verticalArrangement = Arrangement.spacedBy(10.dp)
            ) {
                Row(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                    FilterChip(
                        selected = mode == 0,
                        onClick = { if (!busy) { mode = 0; errorMsg = null } },
                        label = { Text(AppLocalization.t("配对码", "Pairing Code", lang), maxLines = 1, softWrap = false) }
                    )
                    FilterChip(
                        selected = mode == 1,
                        onClick = { if (!busy) { mode = 1; errorMsg = null } },
                        label = { Text(AppLocalization.t("SSH 备用", "SSH", lang), maxLines = 1, softWrap = false) }
                    )
                    FilterChip(
                        selected = mode == 2,
                        onClick = { if (!busy) { mode = 2; errorMsg = null } },
                        label = { Text(AppLocalization.t("PIN 码", "PIN", lang), maxLines = 1, softWrap = false) }
                    )
                }

                when (mode) {
                    0 -> {
                        Text(
                            text = AppLocalization.t(
                                "输入 ${host.alias}「本机被控设置」中的配对码（本机访问密码），验证后自动下发本机证书完成配对。",
                                "Enter ${host.alias}'s Pairing Code (Local Access Password) to automatically authorize and pair this device.",
                                lang
                            ),
                            style = MaterialTheme.typography.bodySmall,
                            color = MaterialTheme.colorScheme.onSurfaceVariant
                        )
                        OutlinedTextField(
                            value = accessPassword,
                            onValueChange = { accessPassword = it },
                            label = { Text(AppLocalization.t("配对码（例如 7K4M-9P2X）", "Pairing Code (e.g. 7K4M-9P2X)", lang)) },
                            singleLine = true,
                            modifier = Modifier.fillMaxWidth()
                        )
                        Row(
                            modifier = Modifier.fillMaxWidth(),
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.SpaceBetween
                        ) {
                            Text(
                                text = AppLocalization.t("记住此设备（下次无感直连）", "Remember this device", lang),
                                style = MaterialTheme.typography.bodySmall
                            )
                            Switch(checked = rememberDevice, onCheckedChange = { rememberDevice = it })
                        }
                    }
                    1 -> {
                        Text(
                            text = AppLocalization.t(
                                "复用当前 SSH 信任链，自动将本机生成的 RSA-2048 证书注入远端 sunshine_state.json 并重载 nodedeck-host / sunshine。",
                                "Reuses your trusted SSH session to inject this device's local RSA-2048 certificate into remote sunshine_state.json and reload the host service.",
                                lang
                            ),
                            style = MaterialTheme.typography.bodySmall,
                            color = MaterialTheme.colorScheme.onSurfaceVariant
                        )
                        OutlinedTextField(
                            value = httpPortText,
                            onValueChange = { httpPortText = it.filter { ch -> ch.isDigit() } },
                            label = { Text(AppLocalization.t("默认端口 (会自动读取远端 conf 覆盖)", "Default HTTP Port", lang)) },
                            singleLine = true,
                            keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Number),
                            modifier = Modifier.fillMaxWidth()
                        )
                    }
                    else -> {
                        Text(
                            text = AppLocalization.t(
                                "请在远端 Sunshine / NodeDeck Host Web 控制台的 PIN 页面输入以下 4 位数字，然后点击“开始 PIN 配对”：",
                                "Enter this 4-digit PIN in the remote Sunshine Web UI, then tap Start PIN Pairing:",
                                lang
                            ),
                            style = MaterialTheme.typography.bodySmall,
                            color = MaterialTheme.colorScheme.onSurfaceVariant
                        )
                        Text(
                            text = pin,
                            fontSize = 28.sp,
                            fontWeight = FontWeight.Bold,
                            color = MaterialTheme.colorScheme.primary
                        )
                        OutlinedTextField(
                            value = address,
                            onValueChange = { address = it },
                            label = { Text(AppLocalization.t("主机地址", "Host Address", lang)) },
                            singleLine = true,
                            modifier = Modifier.fillMaxWidth()
                        )
                        OutlinedTextField(
                            value = httpPortText,
                            onValueChange = { httpPortText = it.filter { ch -> ch.isDigit() } },
                            label = { Text("HTTP Port") },
                            singleLine = true,
                            keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Number),
                            modifier = Modifier.fillMaxWidth()
                        )
                    }
                }

                errorMsg?.let {
                    Text(it, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.error)
                }
            }
        },
        confirmButton = {
            Button(
                enabled = !busy && (mode != 0 || accessPassword.trim().isNotEmpty()),
                onClick = {
                    val port = httpPortText.toIntOrNull()?.coerceIn(1, 65535) ?: 47989
                    busy = true
                    errorMsg = null
                    when (mode) {
                        0 -> {
                            viewModel.pairWithAccessPassword(host, address.trim(), port, accessPassword, rememberDevice) { res ->
                                busy = false
                                res.onSuccess { onDismiss() }
                                    .onFailure { errorMsg = it.message ?: "Pairing code verification failed" }
                            }
                        }
                        1 -> {
                            viewModel.pairZeroPinViaSsh(host, port) { res ->
                                busy = false
                                res.onSuccess { onDismiss() }
                                    .onFailure { errorMsg = it.message ?: "Zero-PIN pairing failed" }
                            }
                        }
                        else -> {
                            viewModel.pairWithPin(host.alias, address.trim(), port, pin) { res ->
                                busy = false
                                res.onSuccess { onDismiss() }
                                    .onFailure { errorMsg = it.message ?: "PIN pairing failed" }
                            }
                        }
                    }
                }
            ) {
                if (busy) {
                    CircularProgressIndicator(modifier = Modifier.size(16.dp), strokeWidth = 2.dp)
                    Spacer(Modifier.width(6.dp))
                }
                Text(
                    when (mode) {
                        0 -> AppLocalization.t("验证配对码并配对", "Verify & Pair", lang)
                        1 -> AppLocalization.t("SSH 备用配对", "Pair via SSH", lang)
                        else -> AppLocalization.t("开始 PIN 配对", "Start PIN Pair", lang)
                    }
                )
            }
        },
        dismissButton = {
            TextButton(enabled = !busy, onClick = onDismiss) {
                Text(AppLocalization.t("取消", "Cancel", lang))
            }
        }
    )
}

@Composable
fun LinuxHostProfileDialog(
    host: SSHHost,
    initialProfile: LinuxHostProfile,
    viewModel: MainViewModel,
    onDismiss: () -> Unit
) {
    val lang by AppLocalization.language.collectAsState()
    var mode by remember { mutableStateOf(initialProfile.mode) }
    var display by remember { mutableStateOf(initialProfile.display) }
    var basePort by remember { mutableStateOf(initialProfile.basePort.toString()) }
    var encoder by remember { mutableStateOf(initialProfile.encoder.ifBlank { "auto" }) }
    var captureMethod by remember { mutableStateOf(initialProfile.captureMethod.ifBlank { "auto" }) }
    var drmNode by remember { mutableStateOf(initialProfile.drmRenderNode) }
    var virtualAudio by remember { mutableStateOf(initialProfile.virtualAudioSink) }
    var clipboardSync by remember { mutableStateOf(initialProfile.clipboardSync) }
    var busy by remember { mutableStateOf(false) }
    var errorMsg by remember { mutableStateOf<String?>(null) }

    AlertDialog(
        onDismissRequest = { if (!busy) onDismiss() },
        title = { Text(AppLocalization.t("远端主机编码与配置", "Remote Host Encoder & Profile", lang)) },
        text = {
            Column(
                modifier = Modifier.fillMaxWidth().verticalScroll(rememberScrollState()),
                verticalArrangement = Arrangement.spacedBy(8.dp)
            ) {
                Text(
                    text = AppLocalization.t("视频编码器（双显卡 Linux 笔记本优先选 软编 或 自动）", "Video Encoder (pick Auto or Software for hybrid laptops)", lang),
                    style = MaterialTheme.typography.labelMedium
                )
                Row(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                    listOf("auto" to AppLocalization.t("自动", "Auto", lang), "nvenc" to "NVENC", "vaapi" to "VAAPI", "software" to AppLocalization.t("软编", "CPU", lang)).forEach { (id, lbl) ->
                        FilterChip(
                            selected = encoder.equals(id, ignoreCase = true),
                            onClick = { encoder = id },
                            label = { Text(lbl, maxLines = 1, softWrap = false) }
                        )
                    }
                }

                Text(
                    text = AppLocalization.t("画面采集方式（Wayland 选 自动 / KMS，Xorg 选 X11）", "Capture Method (Auto / KMS for Wayland, X11 for Xorg)", lang),
                    style = MaterialTheme.typography.labelMedium
                )
                Row(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                    listOf("auto" to AppLocalization.t("自动", "Auto", lang), "kms" to "KMS", "x11" to "X11").forEach { (id, lbl) ->
                        FilterChip(
                            selected = captureMethod.equals(id, ignoreCase = true),
                            onClick = { captureMethod = id },
                            label = { Text(lbl, maxLines = 1, softWrap = false) }
                        )
                    }
                }

                Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    FilterChip(
                        selected = mode == LinuxHostDisplayMode.PHYSICAL_DESKTOP,
                        onClick = { mode = LinuxHostDisplayMode.PHYSICAL_DESKTOP },
                        label = { Text(AppLocalization.t("物理桌面", "Physical", lang), maxLines = 1, softWrap = false) }
                    )
                    FilterChip(
                        selected = mode == LinuxHostDisplayMode.ISOLATED_VIRTUAL_DESKTOP,
                        onClick = { mode = LinuxHostDisplayMode.ISOLATED_VIRTUAL_DESKTOP },
                        label = { Text(AppLocalization.t("虚拟隔离桌面", "Isolated", lang), maxLines = 1, softWrap = false) }
                    )
                }

                OutlinedTextField(
                    value = basePort,
                    onValueChange = { basePort = it.filter { ch -> ch.isDigit() } },
                    label = { Text(AppLocalization.t("起始端口 (Base Port)", "Base Port", lang)) },
                    singleLine = true,
                    keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Number),
                    modifier = Modifier.fillMaxWidth()
                )
                if (mode == LinuxHostDisplayMode.ISOLATED_VIRTUAL_DESKTOP) {
                    OutlinedTextField(
                        value = display,
                        onValueChange = { display = it },
                        label = { Text("X11 Display (:99)") },
                        singleLine = true,
                        modifier = Modifier.fillMaxWidth()
                    )
                    OutlinedTextField(
                        value = drmNode,
                        onValueChange = { drmNode = it },
                        label = { Text("DRM Render Node (/dev/dri/renderD128)") },
                        singleLine = true,
                        modifier = Modifier.fillMaxWidth()
                    )
                }
                Row(
                    modifier = Modifier.fillMaxWidth(),
                    horizontalArrangement = Arrangement.SpaceBetween,
                    verticalAlignment = Alignment.CenterVertically
                ) {
                    Text(AppLocalization.t("虚拟音频 Sink", "Virtual Audio Sink", lang), style = MaterialTheme.typography.bodySmall)
                    Switch(checked = virtualAudio, onCheckedChange = { virtualAudio = it })
                }
                Row(
                    modifier = Modifier.fillMaxWidth(),
                    horizontalArrangement = Arrangement.SpaceBetween,
                    verticalAlignment = Alignment.CenterVertically
                ) {
                    Text(AppLocalization.t("剪贴板同步", "Clipboard Sync", lang), style = MaterialTheme.typography.bodySmall)
                    Switch(checked = clipboardSync, onCheckedChange = { clipboardSync = it })
                }

                errorMsg?.let {
                    Text(it, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.error)
                }
            }
        },
        confirmButton = {
            Button(
                enabled = !busy,
                onClick = {
                    val profile = initialProfile.copy(
                        mode = mode,
                        display = display.trim().ifBlank { ":99" },
                        basePort = basePort.toIntOrNull()?.coerceIn(1024, 65000) ?: 47989,
                        encoder = encoder.trim().ifBlank { "auto" },
                        captureMethod = captureMethod.trim().ifBlank { "auto" },
                        drmRenderNode = drmNode.trim(),
                        virtualAudioSink = virtualAudio,
                        clipboardSync = clipboardSync
                    )
                    busy = true
                    errorMsg = null
                    viewModel.saveAndReconcileHostProfile(profile, host) { res ->
                        busy = false
                        res.onSuccess { onDismiss() }
                            .onFailure { errorMsg = it.message ?: "Sync failed" }
                    }
                }
            ) {
                if (busy) {
                    CircularProgressIndicator(modifier = Modifier.size(16.dp), strokeWidth = 2.dp)
                    Spacer(Modifier.width(6.dp))
                }
                Text(AppLocalization.t("同步到远端", "Sync via SSH", lang))
            }
        },
        dismissButton = {
            TextButton(enabled = !busy, onClick = onDismiss) {
                Text(AppLocalization.t("取消", "Cancel", lang))
            }
        }
    )
}
