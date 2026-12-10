package com.nodedeck.android.ui

import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.net.Uri
import android.os.Build
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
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
import java.util.UUID

private const val DEFAULT_CONTROL_PLANE_URL = "https://lockedflysher.duckdns.org:8443/nodedeck-api"

data class CoopPortRule(
    val port: Int,
    val protocol: String,
    val label: String,
    val connectAddress: String = ""
)

data class CoopHostInfo(
    val userId: Long,
    val username: String,
    val displayName: String = "",
    val avatar: String = "",
    val deviceId: String,
    val deviceName: String,
    val platform: String,
    val virtualIp: String,
    val online: Boolean
) {
    val effectiveDisplayName: String get() = displayName.ifBlank { username }
}

data class CoopMemberInfo(
    val userId: Long,
    val guestId: Long,
    val isGuest: Boolean,
    val username: String,
    val displayName: String = "",
    val avatar: String = "",
    val deviceId: String,
    val deviceName: String,
    val platform: String,
    val virtualIp: String,
    val role: String,
    val isOwner: Boolean,
    val isSelf: Boolean,
    val active: Boolean,
    val online: Boolean
) {
    val effectiveDisplayName: String get() = displayName.ifBlank { username }
}

data class CoopRoomItem(
    val id: String,
    val roomType: String,
    val status: String,
    val roomCode: String,
    val name: String,
    val gameName: String,
    val ownerUsername: String,
    val hasPassword: Boolean,
    val isOwner: Boolean,
    val isHost: Boolean,
    val isGuestViewer: Boolean,
    val myVirtualIp: String,
    val isActiveOnThisDevice: Boolean,
    val aclRevision: Int,
    val maxMembers: Int,
    val host: CoopHostInfo?,
    val exposedPorts: List<CoopPortRule>,
    val members: List<CoopMemberInfo>
) {
    val isCollab: Boolean get() = roomType.equals("collab", ignoreCase = true)
}

data class ParsedInviteLink(
    val kind: String, // "collab" | "room"
    val code: String,
    val inviter: String,
    val serverUrl: String
)

data class CollabInspectInfo(
    val inviteCode: String,
    val inviterUsername: String,
    val hostDeviceName: String,
    val hostPlatform: String,
    val status: String
)

internal fun parseNodeDeckInvite(raw: String): ParsedInviteLink? {
    val s = raw.trim()
    if (s.isEmpty()) return null
    if (s.startsWith("nodedeck://", ignoreCase = true)) {
        val uri = runCatching { Uri.parse(s) }.getOrNull()
        val host = uri?.host?.lowercase().orEmpty()
        val kind = if (host == "collab") "collab" else "room"
        val code = uri?.getQueryParameter("code")?.trim()?.uppercase().orEmpty()
        val inviter = uri?.getQueryParameter("inviter")?.trim().orEmpty()
        val server = uri?.getQueryParameter("server")?.trim()?.trimEnd('/').orEmpty()
        if (code.isNotEmpty()) {
            return ParsedInviteLink(kind, code, inviter, server.ifBlank { DEFAULT_CONTROL_PLANE_URL })
        }
    }
    var inviter = ""
    var code = ""
    var kind = "room"
    var server = DEFAULT_CONTROL_PLANE_URL
    val brackets = Regex("\\[([^\\]]+)\\]").findAll(s).map { it.groupValues[1] }.toList()
    if (brackets.size >= 4 && brackets[0].equals("nodedeck", ignoreCase = true)) {
        inviter = brackets[1].trim()
        code = brackets[3].trim().uppercase()
        if (brackets[2].contains("协作") || brackets[2].contains("collab", ignoreCase = true) || code.startsWith("C-")) {
            kind = "collab"
        }
    }
    for (tok in s.split(Regex("\\s+"))) {
        val clean = tok.trim('(', ')', '[', ']', '<', '>', '"', '\'')
        val collabIdx = clean.indexOf("/collab/")
        val roomIdx = clean.indexOf("/room/")
        if (collabIdx > 0) {
            server = clean.substring(0, collabIdx).trimEnd('/')
            if (code.isEmpty()) {
                code = clean.substring(collabIdx + 8).split('?', '#', '/').first().uppercase()
            }
            kind = "collab"
            break
        } else if (roomIdx > 0) {
            server = clean.substring(0, roomIdx).trimEnd('/')
            if (code.isEmpty()) {
                code = clean.substring(roomIdx + 6).split('?', '#', '/').first().uppercase()
            }
            kind = "room"
            break
        }
    }
    if (code.isEmpty()) {
        for (marker in listOf("协作口令：", "协作口令:", "房间码：", "房间码:", "Code:", "code:")) {
            val idx = s.indexOf(marker)
            if (idx >= 0) {
                val after = s.substring(idx + marker.length).trim()
                val cand = after.takeWhile { it.isLetterOrDigit() || it == '-' }.uppercase()
                if (cand.length in 4..24) {
                    code = cand
                    if (code.startsWith("C-")) kind = "collab"
                    break
                }
            }
        }
    }
    if (code.isEmpty()) {
        code = s.uppercase()
        if (code.startsWith("C-")) kind = "collab"
    }
    if (code.length < 4 || code.length > 24 || !code.all { it.isLetterOrDigit() || it == '-' }) return null
    return ParsedInviteLink(kind, code, inviter, server)
}

private object CoopRoomApi {
    suspend fun requestRaw(
        serverUrl: String,
        bearerToken: String?,
        guestToken: String?,
        method: String,
        path: String,
        body: JSONObject? = null
    ): JSONObject = withContext(Dispatchers.IO) {
        val base = serverUrl.trimEnd('/')
        val conn = (URL("$base$path").openConnection() as HttpURLConnection).apply {
            requestMethod = method
            connectTimeout = 12_000
            readTimeout = 15_000
            if (!bearerToken.isNullOrBlank()) {
                setRequestProperty("Authorization", "Bearer $bearerToken")
            }
            if (!guestToken.isNullOrBlank()) {
                setRequestProperty("X-NodeDeck-Guest-Token", guestToken)
            }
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
            throw IllegalStateException("HTTP $code: ${json.optString("error").ifBlank { "Request failed" }}")
        }
        json
    }

    suspend fun request(
        session: AccountSession,
        method: String,
        path: String,
        body: JSONObject? = null
    ): JSONObject = requestRaw(session.serverUrl, session.token, null, method, path, body)

    fun parseRoom(o: JSONObject): CoopRoomItem {
        val hostObj = o.optJSONObject("host")
        val host = hostObj?.let {
            CoopHostInfo(
                userId = it.optLong("user_id"),
                username = it.optString("username"),
                displayName = it.optString("display_name"),
                avatar = it.optString("avatar"),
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
                guestId = m.optLong("guest_id"),
                isGuest = m.optBoolean("is_guest"),
                username = m.optString("username"),
                displayName = m.optString("display_name"),
                avatar = m.optString("avatar"),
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
            roomType = o.optString("room_type", "game"),
            status = o.optString("status", "active"),
            roomCode = o.optString("room_code"),
            name = o.optString("name"),
            gameName = o.optString("game_name"),
            ownerUsername = o.optString("owner_username"),
            hasPassword = o.optBoolean("has_password"),
            isOwner = o.optBoolean("is_owner"),
            isHost = o.optBoolean("is_host"),
            isGuestViewer = o.optBoolean("is_guest_viewer"),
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
    isAssistOnly: Boolean = false,
    pendingDeepLink: String? = null,
    onConsumeDeepLink: () -> String? = { null },
    getClientIdentity: suspend () -> Pair<String, String> = { "" to "" },
    onDismiss: () -> Unit
) {
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    val prefs = remember { context.getSharedPreferences("nodedeck_guest_room", Context.MODE_PRIVATE) }
    val isLoggedIn = accountSession != null && accountSession.token.isNotBlank()

    var mode by remember(isAssistOnly) { mutableIntStateOf(if (isAssistOnly) 1 else 0) } // 0=rooms, 1=assist, 2=create, 3=join
    var rooms by remember { mutableStateOf<List<CoopRoomItem>>(emptyList()) }
    var guestRoom by remember { mutableStateOf<CoopRoomItem?>(null) }
    var guestToken by remember { mutableStateOf(prefs.getString("guest_token", "").orEmpty()) }
    var guestServer by remember { mutableStateOf(prefs.getString("guest_server", DEFAULT_CONTROL_PLANE_URL).orEmpty().ifBlank { DEFAULT_CONTROL_PLANE_URL }) }
    var busy by remember { mutableStateOf(false) }
    var errMsg by remember { mutableStateOf<String?>(null) }
    var infoMsg by remember { mutableStateOf<String?>(null) }
    var pendingDeleteRoom by remember { mutableStateOf<CoopRoomItem?>(null) }

    var createName by remember { mutableStateOf("") }
    var createGame by remember { mutableStateOf("Minecraft") }
    var createPorts by remember { mutableStateOf("25565/tcp/Minecraft") }
    var createPwd by remember { mutableStateOf("") }

    var joinCode by remember { mutableStateOf("") }
    var joinPwd by remember { mutableStateOf("") }
    var joinGuestName by remember { mutableStateOf("访客") }

    var collabInput by remember { mutableStateOf("") }
    var collabGuestName by remember { mutableStateOf("协作者") }
    var collabInspect by remember { mutableStateOf<CollabInspectInfo?>(null) }
    var collabServer by remember { mutableStateOf(DEFAULT_CONTROL_PLANE_URL) }

    var addPortNum by remember { mutableStateOf("") }
    var addPortProto by remember { mutableStateOf("tcp") }
    var addPortLbl by remember { mutableStateOf("") }

    fun saveGuest(tok: String, srv: String) {
        guestToken = tok
        guestServer = srv
        prefs.edit().putString("guest_token", tok).putString("guest_server", srv).apply()
    }

    fun clearGuest() {
        guestToken = ""
        guestRoom = null
        prefs.edit().remove("guest_token").apply()
    }

    fun copyText(value: String) {
        val cm = context.getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager
        cm?.setPrimaryClip(ClipData.newPlainText("NodeDeck", value))
        infoMsg = AppLocalization.t("已复制：$value", "Copied: $value", lang)
    }

    fun reload() {
        scope.launch {
            busy = true; errMsg = null
            if (guestToken.isNotBlank()) {
                runCatching {
                    CoopRoomApi.requestRaw(guestServer, null, guestToken, "GET", "/api/v1/guest/room")
                }.onSuccess { resp ->
                    val ro = resp.optJSONObject("room")
                    if (ro != null && ro.optString("status") != "ended") {
                        guestRoom = CoopRoomApi.parseRoom(ro)
                    } else {
                        clearGuest()
                    }
                }.onFailure { e ->
                    val m = e.message.orEmpty()
                    if (m.contains("401") || m.contains("404") || m.contains("410")) clearGuest()
                }
            }
            if (isLoggedIn && accountSession != null) {
                runCatching { CoopRoomApi.listRooms(accountSession) }
                    .onSuccess { rooms = it }
                    .onFailure { errMsg = it.message }
            } else {
                rooms = emptyList()
            }
            busy = false
        }
    }

    fun inspectCollab(rawText: String) {
        val parsed = parseNodeDeckInvite(rawText)
        if (parsed == null) {
            errMsg = AppLocalization.t("无法解析协作邀请链接或邀请码", "Invalid invite link or code", lang)
            return
        }
        scope.launch {
            busy = true; errMsg = null
            runCatching {
                CoopRoomApi.requestRaw(parsed.serverUrl, null, null, "GET", "/api/v1/collab/inspect/${parsed.code}")
            }.onSuccess { o ->
                collabServer = parsed.serverUrl
                collabInspect = CollabInspectInfo(
                    inviteCode = o.optString("invite_code", parsed.code),
                    inviterUsername = o.optString("inviter_username", parsed.inviter),
                    hostDeviceName = o.optString("host_device_name"),
                    hostPlatform = o.optString("host_platform"),
                    status = o.optString("status")
                )
            }.onFailure {
                collabInspect = null
                errMsg = it.message
            }
            busy = false
        }
    }

    LaunchedEffect(accountSession?.token, pendingDeepLink) {
        val dl = onConsumeDeepLink() ?: pendingDeepLink
        if (!dl.isNullOrBlank()) {
            val parsed = parseNodeDeckInvite(dl)
            if (parsed != null) {
                if (parsed.kind == "collab") {
                    mode = 1
                    collabInput = dl
                    inspectCollab(dl)
                } else {
                    mode = 3
                    joinCode = parsed.code
                }
            }
        }
        reload()
    }

    val visibleGameRooms = remember(rooms, guestRoom) {
        buildList {
            addAll(rooms.filter { !it.isCollab })
            val g = guestRoom
            if (g != null && !g.isCollab && none { it.id == g.id }) add(g)
        }
    }
    val activeCollab = remember(rooms, guestRoom) {
        rooms.firstOrNull { it.isCollab && it.status != "ended" }
            ?: guestRoom?.takeIf { it.isCollab && it.status != "ended" }
    }

    AlertDialog(
        onDismissRequest = onDismiss,
        title = {
            Text(
                if (isAssistOnly) AppLocalization.t("临时远程协助", "Remote Assistance", lang)
                else AppLocalization.t("跨用户联机房间", "Co-op Rooms", lang)
            )
        },
        text = {
            Column(
                modifier = Modifier
                    .fillMaxWidth()
                    .heightIn(max = 480.dp)
                    .verticalScroll(rememberScrollState()),
                verticalArrangement = Arrangement.spacedBy(8.dp)
            ) {
                if (!isAssistOnly) {
                    Row(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                        OutlinedButton(onClick = { mode = 0; errMsg = null }) {
                            Text(AppLocalization.t("房间(${visibleGameRooms.size})", "Rooms(${visibleGameRooms.size})", lang))
                        }
                        OutlinedButton(onClick = { mode = 2; errMsg = null }) {
                            Text(AppLocalization.t("创建", "New", lang))
                        }
                        OutlinedButton(onClick = { mode = 3; errMsg = null }) {
                            Text(AppLocalization.t("加入", "Join", lang))
                        }
                    }
                }

                if (!isLoggedIn) {
                    Text(
                        if (isAssistOnly) {
                            AppLocalization.t(
                                "访客模式可用：无需账号即可粘贴好友的邀请链接或协作口令开始远程协助。",
                                "Guest mode ready: paste a friend's invite link or code to assist without an account.",
                                lang
                            )
                        } else {
                            AppLocalization.t(
                                "访客模式可用：无需账号即可凭房间码加入好友房间；创建新房间需登录账号。",
                                "Guest mode ready: join game rooms by code without an account; sign in to host.",
                                lang
                            )
                        },
                        style = MaterialTheme.typography.labelSmall,
                        color = MaterialTheme.colorScheme.primary
                    )
                }

                if (!isAssistOnly && (isLoggedIn || guestToken.isNotBlank())) {
                    var editingProfile by remember { mutableStateOf(false) }
                    var nickDraft by remember(accountSession?.displayName, accountSession?.username, guestRoom) {
                        mutableStateOf(
                            if (isLoggedIn) accountSession?.effectiveDisplayName.orEmpty()
                            else guestRoom?.members?.firstOrNull { it.isSelf }?.effectiveDisplayName ?: joinGuestName
                        )
                    }
                    var avatarDraft by remember(accountSession?.avatar, guestRoom) {
                        mutableStateOf(
                            if (isLoggedIn) accountSession?.avatar.orEmpty()
                            else guestRoom?.members?.firstOrNull { it.isSelf }?.avatar.orEmpty()
                        )
                    }
                    val badgePresets = remember {
                        listOf(
                            "badge:gamepad:#1f6f78" to "G",
                            "badge:bolt:#0ea5e9" to "B",
                            "badge:crown:#f59e0b" to "C",
                            "badge:mic:#10b981" to "M",
                            "badge:shield:#14b8a6" to "S",
                            "badge:cpu:#ec4899" to "X"
                        )
                    }
                    Card(
                        colors = CardDefaults.cardColors(containerColor = MaterialTheme.colorScheme.surfaceVariant.copy(alpha = 0.4f)),
                        modifier = Modifier.fillMaxWidth()
                    ) {
                        Column(Modifier.padding(8.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
                            Row(
                                verticalAlignment = Alignment.CenterVertically,
                                horizontalArrangement = Arrangement.SpaceBetween,
                                modifier = Modifier.fillMaxWidth()
                            ) {
                                Text(
                                    nickDraft.ifBlank { "NodeDeck" },
                                    style = MaterialTheme.typography.labelLarge,
                                    fontWeight = FontWeight.SemiBold
                                )
                                TextButton(onClick = { editingProfile = !editingProfile }) {
                                    Text(
                                        if (editingProfile) AppLocalization.t("收起", "Done", lang)
                                        else AppLocalization.t("修改资料", "Edit Profile", lang)
                                    )
                                }
                            }
                            if (editingProfile) {
                                OutlinedTextField(
                                    value = nickDraft,
                                    onValueChange = { nickDraft = it },
                                    singleLine = true,
                                    label = { Text(AppLocalization.t("房间显示昵称", "Room Nickname", lang)) },
                                    modifier = Modifier.fillMaxWidth()
                                )
                                Row(horizontalArrangement = Arrangement.spacedBy(4.dp)) {
                                    badgePresets.forEach { (code, tag) ->
                                        OutlinedButton(onClick = { avatarDraft = code }) { Text(tag) }
                                    }
                                }
                                Button(
                                    enabled = !busy,
                                    onClick = {
                                        scope.launch {
                                            busy = true; errMsg = null
                                            val payload = JSONObject()
                                                .put("display_name", nickDraft.trim())
                                                .put("avatar", avatarDraft.trim())
                                            val res = runCatching {
                                                if (isLoggedIn && accountSession != null) {
                                                    CoopRoomApi.request(accountSession, "POST", "/api/v1/account/profile", payload)
                                                } else {
                                                    CoopRoomApi.requestRaw(guestServer, null, guestToken, "POST", "/api/v1/guest/profile", payload)
                                                }
                                            }
                                            res.onSuccess {
                                                editingProfile = false
                                                infoMsg = AppLocalization.t("昵称与头像已同步。", "Profile synced.", lang)
                                                reload()
                                            }.onFailure { errMsg = it.message }
                                            busy = false
                                        }
                                    },
                                    modifier = Modifier.fillMaxWidth()
                                ) {
                                    Text(AppLocalization.t("保存资料", "Save Profile", lang))
                                }
                            }
                        }
                    }
                }

                Text(
                    if (isAssistOnly) {
                        AppLocalization.t(
                            "安全隔离：临时协助屏蔽 SSH / SMB / 文件传输，断开后立即收回全部控制权。",
                            "Zero-Trust Isolation: Blocks SSH/SMB/File Shares; control is revoked immediately on disconnect.",
                            lang
                        )
                    } else {
                        AppLocalization.t(
                            "安全隔离：独立 10.100.x.0/24 虚拟子网 + EasyTier ACL 默认拒绝入站，仅放行声明的游戏端口。",
                            "Zero-Trust Isolation: Isolated 10.100.x.0/24 EasyTier ACL mesh; only declared game ports open.",
                            lang
                        )
                    },
                    style = MaterialTheme.typography.labelSmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant
                )

                if (!errMsg.isNullOrBlank()) {
                    Text(errMsg!!, color = MaterialTheme.colorScheme.error, style = MaterialTheme.typography.bodySmall)
                }
                if (!infoMsg.isNullOrBlank()) {
                    Text(infoMsg!!, color = MaterialTheme.colorScheme.primary, style = MaterialTheme.typography.bodySmall)
                }

                when (if (isAssistOnly) 1 else mode) {
                    1 -> {
                        if (activeCollab != null) {
                            Card(
                                colors = CardDefaults.cardColors(containerColor = MaterialTheme.colorScheme.primaryContainer.copy(alpha = 0.4f)),
                                modifier = Modifier.fillMaxWidth()
                            ) {
                                Column(Modifier.padding(10.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
                                    Text("${activeCollab.name.ifBlank { activeCollab.roomCode }} (${activeCollab.roomCode})", fontWeight = FontWeight.Bold)
                                    Text(
                                        "Host: ${activeCollab.ownerUsername} · ${activeCollab.host?.deviceName ?: ""}",
                                        fontFamily = FontFamily.Monospace,
                                        style = MaterialTheme.typography.labelSmall
                                    )
                                    Button(
                                        colors = ButtonDefaults.buttonColors(containerColor = MaterialTheme.colorScheme.error),
                                        onClick = {
                                            scope.launch {
                                                if (guestToken.isNotBlank()) {
                                                    runCatching { CoopRoomApi.requestRaw(guestServer, null, guestToken, "POST", "/api/v1/collab/${activeCollab.id}/end", JSONObject()) }
                                                    clearGuest()
                                                }
                                                if (isLoggedIn && accountSession != null) {
                                                    runCatching { CoopRoomApi.request(accountSession, "POST", "/api/v1/collab/${activeCollab.id}/end", JSONObject()) }
                                                }
                                                infoMsg = AppLocalization.t("已断开临时协助并收回控制权。", "Session ended & control revoked.", lang)
                                                reload()
                                            }
                                        },
                                        modifier = Modifier.fillMaxWidth()
                                    ) { Text(AppLocalization.t("断开并收回控制权", "Disconnect & Revoke", lang)) }
                                }
                            }
                        }

                        OutlinedTextField(
                            value = collabInput,
                            onValueChange = { collabInput = it },
                            label = { Text(AppLocalization.t("粘贴好友分享的邀请消息、链接或协作口令", "Paste invite message, link, or code", lang)) },
                            modifier = Modifier.fillMaxWidth()
                        )
                        if (!isLoggedIn) {
                            OutlinedTextField(
                                value = collabGuestName,
                                onValueChange = { collabGuestName = it },
                                singleLine = true,
                                label = { Text(AppLocalization.t("你的显示昵称（无需账号）", "Display Name (Guest)", lang)) },
                                modifier = Modifier.fillMaxWidth()
                            )
                        }
                        OutlinedButton(
                            enabled = !busy && collabInput.isNotBlank(),
                            onClick = { inspectCollab(collabInput) },
                            modifier = Modifier.fillMaxWidth()
                        ) { Text(AppLocalization.t("🔍 解析邀请信息", "🔍 Inspect Invite", lang)) }

                        collabInspect?.let { info ->
                            Card(modifier = Modifier.fillMaxWidth()) {
                                Column(Modifier.padding(10.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
                                    Text(
                                        "📨 ${info.inviterUsername} · ${info.hostDeviceName} (${info.hostPlatform})",
                                        fontWeight = FontWeight.SemiBold,
                                        style = MaterialTheme.typography.bodySmall
                                    )
                                    Text("Code: ${info.inviteCode} · ${info.status}", fontFamily = FontFamily.Monospace, style = MaterialTheme.typography.labelSmall)
                                    Button(
                                        enabled = !busy,
                                        onClick = {
                                            scope.launch {
                                                busy = true; errMsg = null
                                                runCatching {
                                                    val (uid, certPem) = getClientIdentity()
                                                    val body = JSONObject()
                                                        .put("invite_code", info.inviteCode)
                                                        .put("guest_name", collabGuestName.trim().ifBlank { "协作者" })
                                                        .put("device_id", "collab-android-${uid.take(8).ifBlank { UUID.randomUUID().toString().take(8) }}")
                                                        .put("device_name", Build.MODEL ?: "Android")
                                                        .put("platform", "android")
                                                        .put("unique_id", uid)
                                                        .put("cert_pem", certPem)
                                                    CoopRoomApi.requestRaw(
                                                        collabServer,
                                                        if (isLoggedIn) accountSession?.token else null,
                                                        null,
                                                        "POST",
                                                        "/api/v1/collab/accept",
                                                        body
                                                    )
                                                }.onSuccess { resp ->
                                                    val gTok = resp.optString("guest_token")
                                                    if (gTok.isNotBlank()) saveGuest(gTok, collabServer)
                                                    collabInspect = null
                                                    collabInput = ""
                                                    infoMsg = AppLocalization.t("临时协作已接入！断开后将自动销毁控制权。", "Collab accepted! Control revokes on disconnect.", lang)
                                                    reload()
                                                }.onFailure { errMsg = it.message }
                                                busy = false
                                            }
                                        },
                                        modifier = Modifier.fillMaxWidth()
                                    ) { Text(AppLocalization.t("🚀 接受协作并建立临时组网", "🚀 Accept Collaboration", lang)) }
                                }
                            }
                        }
                    }

                    2 -> {
                        if (!isLoggedIn || accountSession == null) {
                            Text(
                                AppLocalization.t("创建跨用户联机房间需先登录 NodeDeck 账号（好友可免账号加入）。", "Sign in required to create a room (friends can join as guests).", lang),
                                style = MaterialTheme.typography.bodySmall
                            )
                        } else {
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
                    }

                    3 -> {
                        OutlinedTextField(
                            value = joinCode, onValueChange = { joinCode = it }, singleLine = true,
                            label = { Text(AppLocalization.t("6 位房间码或房间链接", "Room Code or Link", lang)) },
                            modifier = Modifier.fillMaxWidth()
                        )
                        if (!isLoggedIn) {
                            OutlinedTextField(
                                value = joinGuestName, onValueChange = { joinGuestName = it }, singleLine = true,
                                label = { Text(AppLocalization.t("你的游戏昵称（无需账号）", "Your Nickname (Guest)", lang)) },
                                modifier = Modifier.fillMaxWidth()
                            )
                        }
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
                                    val parsed = parseNodeDeckInvite(joinCode)
                                    val code = parsed?.code ?: joinCode.trim().uppercase()
                                    runCatching {
                                        if (isLoggedIn && accountSession != null) {
                                            CoopRoomApi.request(
                                                accountSession, "POST", "/api/v1/rooms/join",
                                                JSONObject()
                                                    .put("room_code", code)
                                                    .put("password", joinPwd)
                                                    .put("activate", true)
                                            )
                                        } else {
                                            val srv = parsed?.serverUrl ?: guestServer
                                            val resp = CoopRoomApi.requestRaw(
                                                srv, null, null, "POST", "/api/v1/rooms/guest-join",
                                                JSONObject()
                                                    .put("room_code", code)
                                                    .put("password", joinPwd)
                                                    .put("guest_name", joinGuestName.trim().ifBlank { "访客" })
                                                    .put("device_id", "guest-android-${UUID.randomUUID().toString().take(8)}")
                                                    .put("device_name", Build.MODEL ?: "Android")
                                                    .put("platform", "android")
                                            )
                                            val gTok = resp.optString("guest_token")
                                            if (gTok.isNotBlank()) saveGuest(gTok, srv)
                                            resp
                                        }
                                    }.onSuccess {
                                        joinCode = ""; joinPwd = ""; mode = 0
                                        infoMsg = AppLocalization.t("已加入房间！", "Joined room!", lang)
                                        reload()
                                    }.onFailure { errMsg = it.message }
                                    busy = false
                                }
                            },
                            modifier = Modifier.fillMaxWidth()
                        ) {
                            Text(
                                if (isLoggedIn) AppLocalization.t("加入联机房间", "Join Room", lang)
                                else AppLocalization.t("以访客身份免账号加入", "Join as Guest", lang)
                            )
                        }
                    }

                    else -> {
                        if (visibleGameRooms.isEmpty()) {
                            Text(
                                AppLocalization.t("暂无联机房间，可点击「加入」免账号进入好友房间，或切到「协作」接受临时远程协助。", "No rooms yet.", lang),
                                style = MaterialTheme.typography.bodySmall,
                                color = MaterialTheme.colorScheme.onSurfaceVariant
                            )
                        } else {
                            visibleGameRooms.forEach { rm ->
                                val canManage = (rm.isHost || rm.isOwner) && !rm.isGuestViewer && accountSession != null
                                Card(
                                    colors = CardDefaults.cardColors(containerColor = MaterialTheme.colorScheme.surfaceVariant.copy(alpha = 0.45f)),
                                    modifier = Modifier.fillMaxWidth()
                                ) {
                                    Column(Modifier.padding(10.dp), verticalArrangement = Arrangement.spacedBy(5.dp)) {
                                        Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.SpaceBetween, modifier = Modifier.fillMaxWidth()) {
                                            Text("${rm.name} (${rm.gameName})", fontWeight = FontWeight.Bold, style = MaterialTheme.typography.titleSmall)
                                            TextButton(onClick = { copyText(rm.roomCode) }) {
                                                Text(AppLocalization.t("复制 ${rm.roomCode}", "Copy ${rm.roomCode}", lang), fontFamily = FontFamily.Monospace)
                                            }
                                        }
                                        Text(
                                            "My IP: ${rm.myVirtualIp} · ACL v${rm.aclRevision}${if (rm.isGuestViewer) " · Guest" else ""}",
                                            fontFamily = FontFamily.Monospace,
                                            style = MaterialTheme.typography.labelSmall
                                        )
                                        rm.host?.let { h ->
                                            Text(
                                                "Host: ${h.effectiveDisplayName} · ${h.deviceName} (${h.virtualIp}) ${if (h.online) "●在线" else "○离线"}",
                                                style = MaterialTheme.typography.bodySmall,
                                                fontWeight = FontWeight.SemiBold,
                                                color = MaterialTheme.colorScheme.primary
                                            )
                                        }
                                        HorizontalDivider()
                                        Text(AppLocalization.t("开放端口：", "Open Ports:", lang), style = MaterialTheme.typography.labelSmall, fontWeight = FontWeight.SemiBold)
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
                                                if (canManage && accountSession != null) {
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
                                        if (canManage && accountSession != null) {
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
                                            AppLocalization.t("房间成员 (${rm.members.size}/${rm.maxMembers})：", "Members (${rm.members.size}/${rm.maxMembers}):", lang),
                                            style = MaterialTheme.typography.labelSmall, fontWeight = FontWeight.SemiBold
                                        )
                                        rm.members.forEach { m ->
                                            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.SpaceBetween, modifier = Modifier.fillMaxWidth()) {
                                                Text(
                                                    "${if (m.online) "●" else "○"} ${m.effectiveDisplayName}${if (m.isGuest) " (访客)" else ""} · ${m.deviceName} (${m.virtualIp})${if (m.role == "host") " [Host]" else ""}",
                                                    style = MaterialTheme.typography.labelSmall,
                                                    modifier = Modifier.weight(1f)
                                                )
                                                if (canManage && m.role != "host" && !m.isGuest && accountSession != null) {
                                                    TextButton(onClick = {
                                                        scope.launch {
                                                            runCatching {
                                                                CoopRoomApi.request(accountSession, "POST", "/api/v1/rooms/${rm.id}/transfer-host", JSONObject().put("user_id", m.userId).put("device_id", m.deviceId))
                                                            }.onSuccess { reload() }.onFailure { errMsg = it.message }
                                                        }
                                                    }) { Text(AppLocalization.t("设房主", "Host", lang)) }
                                                }
                                                if (canManage && !m.isSelf && accountSession != null) {
                                                    TextButton(onClick = {
                                                        scope.launch {
                                                            val body = JSONObject().put("user_id", m.userId).put("device_id", m.deviceId)
                                                            if (m.guestId > 0) body.put("guest_id", m.guestId)
                                                            runCatching {
                                                                CoopRoomApi.request(accountSession, "POST", "/api/v1/rooms/${rm.id}/kick", body)
                                                            }.onSuccess { reload() }.onFailure { errMsg = it.message }
                                                        }
                                                    }) { Text(AppLocalization.t("踢出", "Kick", lang), color = MaterialTheme.colorScheme.error) }
                                                }
                                            }
                                        }
                                        Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                                            if (rm.isGuestViewer) {
                                                TextButton(onClick = {
                                                    scope.launch {
                                                        if (guestToken.isNotBlank()) {
                                                            runCatching { CoopRoomApi.requestRaw(guestServer, null, guestToken, "POST", "/api/v1/guest/room/leave", JSONObject()) }
                                                        }
                                                        clearGuest()
                                                        reload()
                                                    }
                                                }) { Text(AppLocalization.t("断开并退出", "Leave Room", lang), color = MaterialTheme.colorScheme.error) }
                                            } else if (accountSession != null) {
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
                                                        pendingDeleteRoom = rm
                                                    }) { Text(AppLocalization.t("解散", "Disband", lang), color = MaterialTheme.colorScheme.error) }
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

    val roomToDelete = pendingDeleteRoom
    if (roomToDelete != null && accountSession != null) {
        AlertDialog(
            onDismissRequest = { pendingDeleteRoom = null },
            title = {
                Text(
                    AppLocalization.t("确认解散联机房间", "Disband Co-op Room", lang),
                    color = MaterialTheme.colorScheme.error,
                    fontWeight = FontWeight.SemiBold
                )
            },
            text = {
                Text(
                    AppLocalization.t(
                        "确定要解散房间「${roomToDelete.name}」吗？解散后所有成员将立即断开连接，房间与房间码将永久失效且不可恢复。",
                        "Are you sure you want to disband room \"${roomToDelete.name}\"? All members will disconnect immediately and the room code cannot be recovered.",
                        lang
                    )
                )
            },
            confirmButton = {
                TextButton(onClick = {
                    val targetId = roomToDelete.id
                    pendingDeleteRoom = null
                    scope.launch {
                        runCatching { CoopRoomApi.request(accountSession, "DELETE", "/api/v1/rooms/$targetId") }
                            .onSuccess { reload() }.onFailure { errMsg = it.message }
                    }
                }) {
                    Text(
                        AppLocalization.t("确认解散", "Confirm Disband", lang),
                        color = MaterialTheme.colorScheme.error,
                        fontWeight = FontWeight.SemiBold
                    )
                }
            },
            dismissButton = {
                TextButton(onClick = { pendingDeleteRoom = null }) {
                    Text(AppLocalization.t("取消", "Cancel", lang))
                }
            }
        )
    }
}
