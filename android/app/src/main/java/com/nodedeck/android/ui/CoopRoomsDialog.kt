package com.nodedeck.android.ui

import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.Card
import androidx.compose.material3.CardDefaults
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.unit.dp
import com.nodedeck.android.core.AccountSession
import com.nodedeck.android.core.AppLanguage
import com.nodedeck.android.core.AppLocalization
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import org.json.JSONArray
import org.json.JSONObject
import java.net.HttpURLConnection
import java.net.URL

data class CoopPortRule(
    val port: Int,
    val protocol: String,
    val label: String,
    val connectAddress: String = ""
)

data class CoopHostInfo(
    val userId: Long,
    val username: String,
    val deviceId: String,
    val deviceName: String,
    val platform: String,
    val virtualIp: String,
    val online: Boolean
)

data class CoopMemberInfo(
    val userId: Long,
    val username: String,
    val deviceId: String,
    val deviceName: String,
    val platform: String,
    val virtualIp: String,
    val role: String,
    val isOwner: Boolean,
    val isSelf: Boolean,
    val active: Boolean,
    val online: Boolean
)

data class CoopRoomItem(
    val id: String,
    val roomCode: String,
    val name: String,
    val gameName: String,
    val hasPassword: Boolean,
    val isOwner: Boolean,
    val isHost: Boolean,
    val myVirtualIp: String,
    val isActiveOnThisDevice: Boolean,
    val aclRevision: Int,
    val maxMembers: Int,
    val host: CoopHostInfo?,
    val exposedPorts: List<CoopPortRule>,
    val members: List<CoopMemberInfo>
)

private object CoopRoomApi {
    suspend fun request(
        session: AccountSession,
        method: String,
        path: String,
        body: JSONObject? = null
    ): JSONObject = withContext(Dispatchers.IO) {
        val base = session.serverUrl.trimEnd('/')
        val conn = (URL("$base$path").openConnection() as HttpURLConnection).apply {
            requestMethod = method
            connectTimeout = 12_000
            readTimeout = 15_000
            setRequestProperty("Authorization", "Bearer ${session.token}")
            setRequestProperty("Content-Type", "application/json")
            if (body != null) {
                doOutput = true
                outputStream.use { it.write(body.toString().toByteArray(Charsets.UTF_8)) }
            }
        }
        val code = conn.responseCode
        val stream = if (code in 200..299) conn.inputStream else (conn.errorStream ?: conn.inputStream)
        val raw = stream.bufferedReader().use { it.readText() }
        val json = runCatching { JSONObject(raw) }.getOrElse { JSONObject() }
        if (code !in 200..299) {
            throw IllegalStateException(json.optString("error").ifBlank { "HTTP $code" })
        }
        json
    }

    fun parseRoom(o: JSONObject): CoopRoomItem {
        val hostObj = o.optJSONObject("host")
        val host = hostObj?.let {
            CoopHostInfo(
                userId = it.optLong("user_id"),
                username = it.optString("username"),
                deviceId = it.optString("device_id"),
                deviceName = it.optString("device_name"),
                platform = it.optString("platform"),
                virtualIp = it.optString("virtual_ip"),
                online = it.optBoolean("online")
            )
        }
        val portsArr = o.optJSONArray("exposed_ports") ?: JSONArray()
        val ports = (0 until portsArr.length()).map { i ->
            val p = portsArr.getJSONObject(i)
            CoopPortRule(
                port = p.optInt("port"),
                protocol = p.optString("protocol", "tcp"),
                label = p.optString("label"),
                connectAddress = p.optString("connect_address")
            )
        }
        val memArr = o.optJSONArray("members") ?: JSONArray()
        val members = (0 until memArr.length()).map { i ->
            val m = memArr.getJSONObject(i)
            CoopMemberInfo(
                userId = m.optLong("user_id"),
                username = m.optString("username"),
                deviceId = m.optString("device_id"),
                deviceName = m.optString("device_name"),
                platform = m.optString("platform"),
                virtualIp = m.optString("virtual_ip"),
                role = m.optString("role", "member"),
                isOwner = m.optBoolean("is_owner"),
                isSelf = m.optBoolean("is_self"),
                active = m.optBoolean("active"),
                online = m.optBoolean("online")
            )
        }
        return CoopRoomItem(
            id = o.optString("id"),
            roomCode = o.optString("room_code"),
            name = o.optString("name"),
            gameName = o.optString("game_name"),
            hasPassword = o.optBoolean("has_password"),
            isOwner = o.optBoolean("is_owner"),
            isHost = o.optBoolean("is_host"),
            myVirtualIp = o.optString("my_virtual_ip"),
            isActiveOnThisDevice = o.optBoolean("is_active_on_this_device"),
            aclRevision = o.optInt("acl_revision", 1),
            maxMembers = o.optInt("max_members", 16),
            host = host,
            exposedPorts = ports,
            members = members
        )
    }

    suspend fun listRooms(session: AccountSession): List<CoopRoomItem> {
        val resp = request(session, "GET", "/api/v1/rooms")
        val arr = resp.optJSONArray("rooms") ?: JSONArray()
        return (0 until arr.length()).map { parseRoom(arr.getJSONObject(it)) }
    }
}

private fun parsePortsSpec(raw: String): JSONArray {
    val arr = JSONArray()
    raw.split(",").map { it.trim() }.filter { it.isNotEmpty() }.forEach { seg ->
        val parts = seg.split("/").map { it.trim() }
        val p = parts.firstOrNull()?.toIntOrNull() ?: return@forEach
        if (p !in 1..65535) return@forEach
        val proto = parts.getOrNull(1)?.lowercase()?.ifBlank { "tcp" } ?: "tcp"
        val lbl = parts.getOrNull(2) ?: ""
        arr.put(JSONObject().put("port", p).put("protocol", proto).put("label", lbl))
    }
    return arr
}

@Composable
fun CoopRoomsDialog(
    accountSession: AccountSession?,
    lang: AppLanguage,
    onDismiss: () -> Unit
) {
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    var mode by remember { mutableIntStateOf(0) } // 0=list, 1=create, 2=join
    var rooms by remember { mutableStateOf<List<CoopRoomItem>>(emptyList()) }
    var busy by remember { mutableStateOf(false) }
    var errMsg by remember { mutableStateOf<String?>(null) }
    var infoMsg by remember { mutableStateOf<String?>(null) }

    var createName by remember { mutableStateOf("") }
    var createGame by remember { mutableStateOf("Minecraft") }
    var createPorts by remember { mutableStateOf("25565/tcp/Minecraft") }
    var createPwd by remember { mutableStateOf("") }

    var joinCode by remember { mutableStateOf("") }
    var joinPwd by remember { mutableStateOf("") }

    var addPortNum by remember { mutableStateOf("") }
    var addPortProto by remember { mutableStateOf("tcp") }
    var addPortLbl by remember { mutableStateOf("") }

    fun copyText(value: String) {
        val cm = context.getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager
        cm?.setPrimaryClip(ClipData.newPlainText("NodeDeck", value))
        infoMsg = AppLocalization.t("已复制：$value", "Copied: $value", lang)
    }

    fun reload() {
        val sess = accountSession ?: return
        scope.launch {
            busy = true; errMsg = null
            runCatching { CoopRoomApi.listRooms(sess) }
                .onSuccess { rooms = it }
                .onFailure { errMsg = it.message }
            busy = false
        }
    }

    LaunchedEffect(accountSession?.token) { reload() }

    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text(AppLocalization.t("🎮 跨用户安全联机房间", "🎮 Cross-User Co-op Rooms", lang)) },
        text = {
            Column(
                modifier = Modifier
                    .fillMaxWidth()
                    .heightIn(max = 460.dp)
                    .verticalScroll(rememberScrollState()),
                verticalArrangement = Arrangement.spacedBy(8.dp)
            ) {
                if (accountSession == null || accountSession.token.isBlank()) {
                    Text(
                        AppLocalization.t(
                            "请先登录你的 NodeDeck 独立账号后再创建或加入跨用户联机房间。",
                            "Please sign in to your NodeDeck account first.",
                            lang
                        ),
                        style = MaterialTheme.typography.bodySmall
                    )
                } else {
                    Row(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                        OutlinedButton(onClick = { mode = 0; errMsg = null }) {
                            Text(AppLocalization.t("房间(${rooms.size})", "Rooms(${rooms.size})", lang))
                        }
                        OutlinedButton(onClick = { mode = 1; errMsg = null }) {
                            Text(AppLocalization.t("+ 创建", "+ Create", lang))
                        }
                        OutlinedButton(onClick = { mode = 2; errMsg = null }) {
                            Text(AppLocalization.t("加入", "Join", lang))
                        }
                    }

                    Text(
                        AppLocalization.t(
                            "🔒 独立 10.100.x.0/24 房间网段 + EasyTier ACL 默认拒绝入站，仅放行房主声明的游戏端口，SSH/SMB/远控全部阻断；踢人自动轮换密钥。",
                            "🔒 Isolated 10.100.x.0/24 room mesh with EasyTier ACL default-deny: only Host's declared game ports are open.",
                            lang
                        ),
                        style = MaterialTheme.typography.labelSmall,
                        color = MaterialTheme.colorScheme.onSurfaceVariant
                    )

                    if (!errMsg.isNullOrBlank()) {
                        Text(errMsg!!, color = MaterialTheme.colorScheme.error, style = MaterialTheme.typography.bodySmall)
                    }
                    if (!infoMsg.isNullOrBlank()) {
                        Text(infoMsg!!, color = MaterialTheme.colorScheme.primary, style = MaterialTheme.typography.bodySmall)
                    }

                    when (mode) {
                        1 -> {
                            OutlinedTextField(
                                value = createName, onValueChange = { createName = it }, singleLine = true,
                                label = { Text(AppLocalization.t("房间名称（如 MC 开黑）", "Room Name", lang)) },
                                modifier = Modifier.fillMaxWidth()
                            )
                            Row(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                                listOf(
                                    "Minecraft" to "25565/tcp/Minecraft",
                                    "Zomboid" to "16261/udp/Zomboid, 16262/udp/Direct",
                                    "Terraria" to "7777/tcp/Terraria"
                                ).forEach { (g, spec) ->
                                    TextButton(onClick = { createGame = g; createPorts = spec }) { Text(g) }
                                }
                            }
                            OutlinedTextField(
                                value = createPorts, onValueChange = { createPorts = it }, singleLine = true,
                                label = { Text(AppLocalization.t("开放端口 (端口/协议/备注)", "Open Ports", lang)) },
                                modifier = Modifier.fillMaxWidth()
                            )
                            OutlinedTextField(
                                value = createPwd, onValueChange = { createPwd = it }, singleLine = true,
                                visualTransformation = PasswordVisualTransformation(),
                                label = { Text(AppLocalization.t("入房密码（可选）", "Password (optional)", lang)) },
                                modifier = Modifier.fillMaxWidth()
                            )
                            Button(
                                enabled = !busy && createName.isNotBlank(),
                                onClick = {
                                    scope.launch {
                                        busy = true; errMsg = null
                                        runCatching {
                                            CoopRoomApi.request(
                                                accountSession, "POST", "/api/v1/rooms",
                                                JSONObject()
                                                    .put("name", createName.trim())
                                                    .put("game_name", createGame)
                                                    .put("password", createPwd)
                                                    .put("exposed_ports", parsePortsSpec(createPorts))
                                                    .put("activate", true)
                                            )
                                        }.onSuccess {
                                            createName = ""; createPwd = ""; mode = 0
                                            infoMsg = AppLocalization.t("房间已创建！", "Room created!", lang)
                                            reload()
                                        }.onFailure { errMsg = it.message }
                                        busy = false
                                    }
                                },
                                modifier = Modifier.fillMaxWidth()
                            ) { Text(AppLocalization.t("创建并成为房主", "Create & Become Host", lang)) }
                        }

                        2 -> {
                            OutlinedTextField(
                                value = joinCode, onValueChange = { joinCode = it.uppercase() }, singleLine = true,
                                label = { Text(AppLocalization.t("6 位房间码（如 K7M9P2）", "6-Char Room Code", lang)) },
                                modifier = Modifier.fillMaxWidth()
                            )
                            OutlinedTextField(
                                value = joinPwd, onValueChange = { joinPwd = it }, singleLine = true,
                                visualTransformation = PasswordVisualTransformation(),
                                label = { Text(AppLocalization.t("入房密码（如有）", "Password (if required)", lang)) },
                                modifier = Modifier.fillMaxWidth()
                            )
                            Button(
                                enabled = !busy && joinCode.isNotBlank(),
                                onClick = {
                                    scope.launch {
                                        busy = true; errMsg = null
                                        runCatching {
                                            CoopRoomApi.request(
                                                accountSession, "POST", "/api/v1/rooms/join",
                                                JSONObject()
                                                    .put("room_code", joinCode.trim().uppercase())
                                                    .put("password", joinPwd)
                                                    .put("activate", true)
                                            )
                                        }.onSuccess {
                                            joinCode = ""; joinPwd = ""; mode = 0
                                            infoMsg = AppLocalization.t("已加入房间！", "Joined room!", lang)
                                            reload()
                                        }.onFailure { errMsg = it.message }
                                        busy = false
                                    }
                                },
                                modifier = Modifier.fillMaxWidth()
                            ) { Text(AppLocalization.t("加入联机房间", "Join Room", lang)) }
                        }

                        else -> {
                            if (rooms.isEmpty()) {
                                Text(
                                    AppLocalization.t("暂无联机房间，点击「+ 创建」或「加入」。", "No rooms yet.", lang),
                                    style = MaterialTheme.typography.bodySmall,
                                    color = MaterialTheme.colorScheme.onSurfaceVariant
                                )
                            } else {
                                rooms.forEach { rm ->
                                    val canManage = rm.isHost || rm.isOwner
                                    Card(
                                        colors = CardDefaults.cardColors(containerColor = MaterialTheme.colorScheme.surfaceVariant.copy(alpha = 0.45f)),
                                        modifier = Modifier.fillMaxWidth()
                                    ) {
                                        Column(Modifier.padding(10.dp), verticalArrangement = Arrangement.spacedBy(5.dp)) {
                                            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.SpaceBetween, modifier = Modifier.fillMaxWidth()) {
                                                Text("${rm.name} (${rm.gameName})", fontWeight = FontWeight.Bold, style = MaterialTheme.typography.titleSmall)
                                                TextButton(onClick = { copyText(rm.roomCode) }) {
                                                    Text("${rm.roomCode} 📋", fontFamily = FontFamily.Monospace)
                                                }
                                            }
                                            Text(
                                                "My IP: ${rm.myVirtualIp} · ACL v${rm.aclRevision}",
                                                fontFamily = FontFamily.Monospace,
                                                style = MaterialTheme.typography.labelSmall
                                            )
                                            rm.host?.let { h ->
                                                Text(
                                                    "👑 Host: ${h.username} · ${h.deviceName} (${h.virtualIp}) ${if (h.online) "●在线" else "○离线"}",
                                                    style = MaterialTheme.typography.bodySmall,
                                                    fontWeight = FontWeight.SemiBold,
                                                    color = MaterialTheme.colorScheme.primary
                                                )
                                            }
                                            HorizontalDivider()
                                            Text(AppLocalization.t("🔌 开放端口：", "🔌 Open Ports:", lang), style = MaterialTheme.typography.labelSmall, fontWeight = FontWeight.SemiBold)
                                            rm.exposedPorts.forEachIndexed { idx, p ->
                                                Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.SpaceBetween, modifier = Modifier.fillMaxWidth()) {
                                                    Text(
                                                        "${p.protocol.uppercase()} :${p.port} (${p.label.ifBlank { rm.gameName }}) → ${p.connectAddress}",
                                                        fontFamily = FontFamily.Monospace,
                                                        style = MaterialTheme.typography.labelSmall,
                                                        modifier = Modifier.weight(1f)
                                                    )
                                                    if (p.connectAddress.isNotBlank()) {
                                                        TextButton(onClick = { copyText(p.connectAddress) }) {
                                                            Text(AppLocalization.t("复制", "Copy", lang))
                                                        }
                                                    }
                                                    if (canManage) {
                                                        TextButton(onClick = {
                                                            scope.launch {
                                                                val next = JSONArray()
                                                                rm.exposedPorts.filterIndexed { i, _ -> i != idx }.forEach {
                                                                    next.put(JSONObject().put("port", it.port).put("protocol", it.protocol).put("label", it.label))
                                                                }
                                                                runCatching {
                                                                    CoopRoomApi.request(accountSession, "POST", "/api/v1/rooms/${rm.id}/ports", JSONObject().put("exposed_ports", next))
                                                                }.onSuccess { reload() }.onFailure { errMsg = it.message }
                                                            }
                                                        }) { Text("×", color = MaterialTheme.colorScheme.error) }
                                                    }
                                                }
                                            }
                                            if (canManage) {
                                                Row(horizontalArrangement = Arrangement.spacedBy(4.dp), verticalAlignment = Alignment.CenterVertically) {
                                                    OutlinedTextField(value = addPortNum, onValueChange = { addPortNum = it }, singleLine = true, placeholder = { Text("Port") }, modifier = Modifier.weight(1f))
                                                    OutlinedTextField(value = addPortProto, onValueChange = { addPortProto = it }, singleLine = true, placeholder = { Text("tcp/udp") }, modifier = Modifier.weight(0.9f))
                                                    OutlinedTextField(value = addPortLbl, onValueChange = { addPortLbl = it }, singleLine = true, placeholder = { Text("Label") }, modifier = Modifier.weight(1f))
                                                    TextButton(onClick = {
                                                        val pnum = addPortNum.trim().toIntOrNull() ?: return@TextButton
                                                        scope.launch {
                                                            val next = JSONArray()
                                                            rm.exposedPorts.forEach { next.put(JSONObject().put("port", it.port).put("protocol", it.protocol).put("label", it.label)) }
                                                            next.put(JSONObject().put("port", pnum).put("protocol", addPortProto.trim().lowercase().ifBlank { "tcp" }).put("label", addPortLbl.trim()))
                                                            runCatching {
                                                                CoopRoomApi.request(accountSession, "POST", "/api/v1/rooms/${rm.id}/ports", JSONObject().put("exposed_ports", next))
                                                            }.onSuccess { addPortNum = ""; addPortLbl = ""; reload() }.onFailure { errMsg = it.message }
                                                        }
                                                    }) { Text("+") }
                                                }
                                            }
                                            HorizontalDivider()
                                            Text(
                                                AppLocalization.t("👥 成员 (${rm.members.size}/${rm.maxMembers})：", "👥 Members (${rm.members.size}/${rm.maxMembers}):", lang),
                                                style = MaterialTheme.typography.labelSmall, fontWeight = FontWeight.SemiBold
                                            )
                                            rm.members.forEach { m ->
                                                Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.SpaceBetween, modifier = Modifier.fillMaxWidth()) {
                                                    Text(
                                                        "${if (m.online) "🟢" else "⚪"} ${m.username} · ${m.deviceName} (${m.virtualIp})${if (m.role == "host") " 👑" else ""}",
                                                        style = MaterialTheme.typography.labelSmall,
                                                        modifier = Modifier.weight(1f)
                                                    )
                                                    if (canManage && m.role != "host") {
                                                        TextButton(onClick = {
                                                            scope.launch {
                                                                runCatching {
                                                                    CoopRoomApi.request(accountSession, "POST", "/api/v1/rooms/${rm.id}/transfer-host", JSONObject().put("user_id", m.userId).put("device_id", m.deviceId))
                                                                }.onSuccess { reload() }.onFailure { errMsg = it.message }
                                                            }
                                                        }) { Text(AppLocalization.t("设房主", "Host", lang)) }
                                                    }
                                                    if (canManage && !m.isSelf) {
                                                        TextButton(onClick = {
                                                            scope.launch {
                                                                runCatching {
                                                                    CoopRoomApi.request(accountSession, "POST", "/api/v1/rooms/${rm.id}/kick", JSONObject().put("user_id", m.userId).put("device_id", m.deviceId))
                                                                }.onSuccess { reload() }.onFailure { errMsg = it.message }
                                                            }
                                                        }) { Text(AppLocalization.t("踢出", "Kick", lang), color = MaterialTheme.colorScheme.error) }
                                                    }
                                                }
                                            }
                                            Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                                                TextButton(onClick = {
                                                    scope.launch {
                                                        val ep = if (rm.isActiveOnThisDevice) "deactivate" else "activate"
                                                        runCatching { CoopRoomApi.request(accountSession, "POST", "/api/v1/rooms/${rm.id}/$ep", JSONObject()) }
                                                            .onSuccess { reload() }.onFailure { errMsg = it.message }
                                                    }
                                                }) {
                                                    Text(if (rm.isActiveOnThisDevice) AppLocalization.t("断开房间", "Disconnect", lang) else AppLocalization.t("接入房间", "Connect", lang))
                                                }
                                                TextButton(onClick = {
                                                    scope.launch {
                                                        runCatching { CoopRoomApi.request(accountSession, "POST", "/api/v1/rooms/${rm.id}/leave", JSONObject()) }
                                                            .onSuccess { reload() }.onFailure { errMsg = it.message }
                                                    }
                                                }) { Text(AppLocalization.t("退出", "Leave", lang), color = MaterialTheme.colorScheme.error) }
                                                if (rm.isOwner) {
                                                    TextButton(onClick = {
                                                        scope.launch {
                                                            runCatching { CoopRoomApi.request(accountSession, "DELETE", "/api/v1/rooms/${rm.id}") }
                                                                .onSuccess { reload() }.onFailure { errMsg = it.message }
                                                        }
                                                    }) { Text(AppLocalization.t("解散", "Delete", lang), color = MaterialTheme.colorScheme.error) }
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
        },
        confirmButton = {
            TextButton(onClick = { reload() }) { Text(AppLocalization.t("刷新", "Refresh", lang)) }
        },
        dismissButton = {
            TextButton(onClick = onDismiss) { Text(AppLocalization.t("关闭", "Close", lang)) }
        }
    )
}
