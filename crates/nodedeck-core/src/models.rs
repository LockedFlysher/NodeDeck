use serde::{Deserialize, Deserializer, Serialize};

pub const DEFAULT_CONTROL_PLANE_URL: &str = "https://lockedflysher.duckdns.org:8443/nodedeck-api";

fn deserialize_null_default<'de, D, T>(deserializer: D) -> Result<T, D::Error>
where
    T: Default + Deserialize<'de>,
    D: Deserializer<'de>,
{
    let opt = Option::deserialize(deserializer)?;
    Ok(opt.unwrap_or_default())
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ControlPlaneUser {
    #[serde(default)]
    pub id: i64,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub username: String,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub display_name: String,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub avatar: String,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ControlPlaneMeshInfo {
    pub network_name: String,
    pub network_secret: String,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub subnet: String,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub seed_uri: String,
    #[serde(default = "default_listen_port")]
    pub listen_port: u16,
}

fn default_listen_port() -> u16 {
    28443
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ControlPlaneDevice {
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub device_id: String,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub device_name: String,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub platform: String,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub role: String,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub virtual_ip: String,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub virtual_cidr: String,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub ssh_user: String,
    #[serde(default = "default_ssh_port")]
    pub ssh_port: u16,
    #[serde(default = "default_sunshine_http")]
    pub sunshine_http_port: u16,
    #[serde(default = "default_sunshine_https")]
    pub sunshine_https_port: u16,
    #[serde(default)]
    pub sunshine_enabled: bool,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub lan_ips: Vec<String>,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub mac_addresses: Vec<String>,
    #[serde(default)]
    pub online: bool,
    #[serde(default)]
    pub last_seen: i64,
}

fn default_ssh_port() -> u16 {
    22
}
fn default_sunshine_http() -> u16 {
    47989
}
fn default_sunshine_https() -> u16 {
    47984
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ControlPlaneClientCert {
    pub device_id: String,
    pub device_name: String,
    pub unique_id: String,
    pub cert_pem: String,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ControlPlaneSshKey {
    pub device_id: String,
    pub device_name: String,
    pub public_key: String,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ControlPlanePendingCommand {
    pub id: i64,
    pub action: String,
    #[serde(default)]
    pub requester_device_name: String,
    #[serde(default)]
    pub created_at: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct RoomPortRule {
    pub port: u16,
    #[serde(default = "default_port_proto")]
    pub protocol: String,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub label: String,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub connect_address: String,
}

fn default_port_proto() -> String {
    "tcp".to_string()
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct RoomHostInfo {
    #[serde(default)]
    pub user_id: i64,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub username: String,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub display_name: String,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub avatar: String,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub device_id: String,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub device_name: String,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub platform: String,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub virtual_ip: String,
    #[serde(default)]
    pub online: bool,
    #[serde(default)]
    pub active: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct CollabPeerCert {
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub username: String,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub device_id: String,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub device_name: String,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub platform: String,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub virtual_ip: String,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub unique_id: String,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub cert_pem: String,
    #[serde(default)]
    pub is_guest: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct RoomMemberInfo {
    #[serde(default)]
    pub user_id: i64,
    #[serde(default)]
    pub guest_id: i64,
    #[serde(default)]
    pub is_guest: bool,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub username: String,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub display_name: String,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub avatar: String,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub device_id: String,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub device_name: String,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub platform: String,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub virtual_ip: String,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub role: String,
    #[serde(default)]
    pub is_owner: bool,
    #[serde(default)]
    pub is_self: bool,
    #[serde(default)]
    pub active: bool,
    #[serde(default)]
    pub online: bool,
    #[serde(default)]
    pub last_seen: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct CoopRoom {
    pub id: String,
    #[serde(default = "default_room_type")]
    pub room_type: String,
    #[serde(default = "default_room_status")]
    pub status: String,
    #[serde(default)]
    pub expires_at: i64,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub room_code: String,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub invite_code: String,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub share_url: String,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub share_text: String,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub name: String,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub game_name: String,
    #[serde(default)]
    pub has_password: bool,
    #[serde(default)]
    pub owner_user_id: i64,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub owner_username: String,
    #[serde(default)]
    pub is_owner: bool,
    #[serde(default)]
    pub is_host: bool,
    #[serde(default)]
    pub is_guest_viewer: bool,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub my_role: String,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub my_virtual_ip: String,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub my_virtual_cidr: String,
    #[serde(default)]
    pub is_active_on_this_device: bool,
    #[serde(default)]
    pub acl_revision: i64,
    #[serde(default)]
    pub max_members: i64,
    #[serde(default = "default_sunshine_http")]
    pub host_sunshine_http_port: u16,
    #[serde(default)]
    pub collab_peer: Option<CollabPeerCert>,
    #[serde(default)]
    pub host: Option<RoomHostInfo>,
    #[serde(default)]
    pub exposed_ports: Vec<RoomPortRule>,
    pub mesh: ControlPlaneMeshInfo,
    #[serde(default)]
    pub members: Vec<RoomMemberInfo>,
    #[serde(default)]
    pub created_at: i64,
    #[serde(default)]
    pub updated_at: i64,
}

fn default_room_type() -> String {
    "game".to_string()
}

fn default_room_status() -> String {
    "active".to_string()
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct GuestRoomSession {
    pub server_url: String,
    pub guest_token: String,
    pub device_name: String,
    pub room: CoopRoom,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct GuestJoinResponse {
    #[serde(default)]
    pub ok: bool,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub guest_token: String,
    #[serde(default)]
    pub room: Option<CoopRoom>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct CollabCreateResponse {
    #[serde(default)]
    pub ok: bool,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub invite_code: String,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub share_url: String,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub share_text: String,
    #[serde(default)]
    pub room: Option<CoopRoom>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct CollabInspectResponse {
    #[serde(default)]
    pub ok: bool,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub room_type: String,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub invite_code: String,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub inviter_username: String,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub room_name: String,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub host_device_name: String,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub host_platform: String,
    #[serde(default)]
    pub has_password: bool,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub status: String,
    #[serde(default)]
    pub expires_at: i64,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub share_url: String,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub share_text: String,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ParsedInviteLink {
    pub kind: String, // "collab" | "room"
    pub code: String,
    pub inviter: String,
    pub server_url: String,
}

/// Parses any NodeDeck share text, browser landing URL, custom `nodedeck://` deep link, or raw code:
/// - `nodedeck://collab?code=C-8K4M9P2X&inviter=alice&server=https%3A%2F%2F...`
/// - `nodedeck://room?code=K7M9P2&server=...`
/// - `[nodedeck][alice][邀请你来协作][C-8K4M9P2X] https://.../collab/C-8K4M9P2X`
/// - `https://lockedflysher.duckdns.org:8443/nodedeck-api/collab/C-8K4M9P2X`
/// - `C-8K4M9P2X` or `K7M9P2`
pub fn parse_nodedeck_invite(raw: &str) -> Option<ParsedInviteLink> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return None;
    }

    // 1. Custom URL scheme anywhere in input: nodedeck://lan-pair?..., nodedeck://collab[?code=|/CODE], nodedeck://join|room[?code=|/CODE]
    let lower_trimmed = trimmed.to_ascii_lowercase();
    if let Some(scheme_idx) = lower_trimmed.find("nodedeck://") {
        let rest_raw = &trimmed[scheme_idx + "nodedeck://".len()..];
        let rest = rest_raw
            .split_whitespace()
            .next()
            .unwrap_or("")
            .trim_end_matches(|c: char| matches!(c, ')' | ']' | ',' | '.' | ';' | '）' | '。' | '，'));
        let (host_and_path, query_part) = rest.split_once('?').unwrap_or((rest, ""));
        let (host_seg, path_seg) = host_and_path
            .split_once('/')
            .map(|(h, p)| (h.trim(), p.trim().trim_matches('/')))
            .unwrap_or((host_and_path.trim(), ""));

        if host_seg.eq_ignore_ascii_case("lan-pair") {
            let mut ip = String::new();
            let mut name = String::new();
            for pair in query_part.split('&') {
                let Some((k, v)) = pair.split_once('=') else { continue };
                let decoded = url_decode_simple(v);
                match k {
                    "ip" | "host" => ip = decoded.trim().to_string(),
                    "name" => name = decoded.trim().to_string(),
                    _ => {}
                }
            }
            if !ip.is_empty() {
                return Some(ParsedInviteLink {
                    kind: "lan-pair".to_string(),
                    code: format!("nodedeck://{rest}"),
                    inviter: name,
                    server_url: String::new(),
                });
            }
            return None;
        }

        let kind = if host_seg.eq_ignore_ascii_case("collab") || host_seg.eq_ignore_ascii_case("assist") {
            "collab"
        } else {
            "room"
        };
        let mut code = if !path_seg.is_empty() {
            url_decode_simple(path_seg).trim().to_ascii_uppercase()
        } else {
            String::new()
        };
        let mut inviter = String::new();
        let mut server_url = String::new();
        for pair in query_part.split('&') {
            let Some((k, v)) = pair.split_once('=') else { continue };
            let decoded = url_decode_simple(v);
            match k {
                "code" | "room_code" => code = decoded.trim().to_ascii_uppercase(),
                "inviter" => inviter = decoded.trim().to_string(),
                "server" | "server_url" => server_url = decoded.trim().trim_end_matches('/').to_string(),
                _ => {}
            }
        }
        if !code.is_empty() {
            let resolved_kind = if code.starts_with("C-") { "collab" } else { kind };
            return Some(ParsedInviteLink {
                kind: resolved_kind.to_string(),
                code,
                inviter,
                server_url: if server_url.is_empty() {
                    DEFAULT_CONTROL_PLANE_URL.to_string()
                } else {
                    server_url
                },
            });
        }
    }

    // 2. Bracket share token: [nodedeck][username][邀请你来协作][C-XXXXXXXX]
    let mut inviter = String::new();
    let mut code = String::new();
    let mut server_url = String::new();
    if let Some(pos) = lower_trimmed.find("[nodedeck]") {
        let mut segs: Vec<&str> = Vec::new();
        let mut s = &trimmed[pos..];
        while let Some(open) = s.find('[') {
            let after = &s[open + 1..];
            let Some(close) = after.find(']') else { break };
            segs.push(after[..close].trim());
            s = &after[close + 1..];
            if segs.len() >= 4 {
                break;
            }
        }
        if segs.len() >= 4 {
            inviter = segs[1].to_string();
            code = segs[3].replace(' ', "").to_ascii_uppercase();
        }
    }

    // 3. Extract http(s) landing URL anywhere in text (even right after Chinese punctuation like `：https://...`)
    let mut scan = trimmed;
    while let Some(url_start) = scan.find("https://").or_else(|| scan.find("http://")) {
        let tail = &scan[url_start..];
        let end = tail
            .find(|c: char| c.is_whitespace() || matches!(c, ')' | ']' | ',' | ';' | '）' | '。' | '，' | '"' | '\''))
            .unwrap_or(tail.len());
        let clean = tail[..end].trim_end_matches('.');
        if let Some((base, c)) = clean.rsplit_once("/collab/") {
            if server_url.is_empty() { server_url = base.to_string(); }
            if code.is_empty() { code = c.split('?').next().unwrap_or("").trim().to_ascii_uppercase(); }
        } else if let Some((base, c)) = clean.rsplit_once("/room/") {
            if server_url.is_empty() { server_url = base.to_string(); }
            if code.is_empty() { code = c.split('?').next().unwrap_or("").trim().to_ascii_uppercase(); }
        }
        scan = &tail[end..];
    }

    // 3b. Extract code from friendly Chinese/English labels (supporting `C-XXXX XXXX` spaced format)
    if code.is_empty() {
        for marker in [
            "协作口令：", "协作口令:", "邀请码：", "邀请码:", "邀请码 ",
            "房间码：", "房间码:", "Code:", "code:", "code ", "Code ",
        ] {
            if let Some(pos) = trimmed.find(marker) {
                let after = trimmed[pos + marker.len()..].trim();
                let cand = extract_invite_code_token(after);
                if cand.len() >= 4 && cand.len() <= 24 {
                    code = cand;
                    break;
                }
            }
        }
    }

    // 4. Bare invite/room code fallback (also accepts spaced collab code like `C-8K4M 9P2X`)
    if code.is_empty() {
        let compact = trimmed.replace(' ', "").to_ascii_uppercase();
        let is_spaced_collab = compact.starts_with("C-")
            && trimmed.split_whitespace().count() <= 2
            && compact.len() >= 6
            && compact.len() <= 24
            && compact.chars().all(|c| c.is_ascii_alphanumeric() || c == '-');
        if is_spaced_collab {
            code = compact;
        } else {
            let bare = trimmed.to_ascii_uppercase();
            if bare.len() >= 5
                && bare.len() <= 24
                && bare.chars().all(|c| c.is_ascii_alphanumeric() || c == '-')
            {
                code = bare;
            }
        }
    }

    if code.is_empty() {
        return None;
    }
    let kind = if code.starts_with("C-") { "collab" } else { "room" };
    Some(ParsedInviteLink {
        kind: kind.to_string(),
        code,
        inviter,
        server_url: if server_url.is_empty() {
            DEFAULT_CONTROL_PLANE_URL.to_string()
        } else {
            server_url
        },
    })
}

fn extract_invite_code_token(after: &str) -> String {
    let first: String = after
        .chars()
        .take_while(|c| c.is_ascii_alphanumeric() || *c == '-')
        .collect();
    let first_upper = first.to_ascii_uppercase();
    // Handle UI-formatted spaced collab code `C-XXXX XXXX` (e.g. `C-8K4M 9P2X`).
    if first_upper.starts_with("C-") && first_upper.len() == 6 {
        let rest = after[first.len()..].trim_start();
        let second: String = rest
            .chars()
            .take_while(|c| c.is_ascii_alphanumeric())
            .collect();
        if second.len() == 4 {
            return format!("{first_upper}{}", second.to_ascii_uppercase());
        }
    }
    first_upper
}

fn url_decode_simple(s: &str) -> String {
    let bytes = s.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%' && i + 2 < bytes.len() {
            if let Ok(hex_str) = std::str::from_utf8(&bytes[i + 1..i + 3]) {
                if let Ok(val) = u8::from_str_radix(hex_str, 16) {
                    out.push(val);
                    i += 3;
                    continue;
                }
            }
        } else if bytes[i] == b'+' {
            out.push(b' ');
            i += 1;
            continue;
        }
        out.push(bytes[i]);
        i += 1;
    }
    String::from_utf8_lossy(&out).into_owned()
}

impl CoopRoom {
    pub fn is_collab(&self) -> bool {
        self.room_type.eq_ignore_ascii_case("collab")
    }

    pub fn tunnel_identity_key(&self) -> (String, String, String, String, String, i64, Vec<(u16, String)>) {
        let mut ports: Vec<(u16, String)> = self
            .exposed_ports
            .iter()
            .map(|p| (p.port, p.protocol.clone()))
            .collect();
        if self.is_collab() {
            ports.push((self.host_sunshine_http_port, "collab".to_string()));
        }
        (
            self.id.clone(),
            self.mesh.network_name.clone(),
            self.mesh.network_secret.clone(),
            self.my_virtual_cidr.clone(),
            self.my_role.clone(),
            self.acl_revision,
            ports,
        )
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct RoomsListResponse {
    #[serde(default)]
    pub ok: bool,
    #[serde(default)]
    pub rooms: Vec<CoopRoom>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct RoomSingleResponse {
    #[serde(default)]
    pub ok: bool,
    #[serde(default)]
    pub secret_rotated: bool,
    #[serde(default)]
    pub room: Option<CoopRoom>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ControlPlaneStateResponse {
    pub token: Option<String>,
    pub user: ControlPlaneUser,
    pub device: ControlPlaneDevice,
    pub mesh: ControlPlaneMeshInfo,
    #[serde(default)]
    pub devices: Vec<ControlPlaneDevice>,
    #[serde(default)]
    pub client_certs: Vec<ControlPlaneClientCert>,
    #[serde(default)]
    pub ssh_public_keys: Vec<ControlPlaneSshKey>,
    #[serde(default)]
    pub pending_commands: Vec<ControlPlanePendingCommand>,
    #[serde(default)]
    pub active_room: Option<CoopRoom>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ControlPlaneActivateResponse {
    pub command_id: i64,
    pub status: String,
    pub target_device: Option<ControlPlaneDevice>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ControlPlaneCommandStatus {
    pub id: i64,
    pub status: String,
    pub error: Option<String>,
    pub sunshine_http_port: Option<u16>,
    pub sunshine_https_port: Option<u16>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct AccountSession {
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub server_url: String,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub token: String,
    #[serde(default, deserialize_with = "deserialize_null_default")]
    pub ssh_user: String,
    pub user: ControlPlaneUser,
    pub device: ControlPlaneDevice,
    pub mesh: ControlPlaneMeshInfo,
    #[serde(default)]
    pub devices: Vec<ControlPlaneDevice>,
    #[serde(default)]
    pub client_certs: Vec<ControlPlaneClientCert>,
    #[serde(default)]
    pub ssh_public_keys: Vec<ControlPlaneSshKey>,
    #[serde(default)]
    pub active_room: Option<CoopRoom>,
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn deserializes_real_python_account_json_without_user_id_and_with_null_ssh_user() {
        let raw = r#"{
            "server_url": "https://lockedflysher.duckdns.org:8443/nodedeck-api",
            "token": "tok123",
            "user": {"username": "sunnypea"},
            "device": {
                "device_id": "linux-mechrevo-123bf499",
                "device_name": "mechrevo",
                "platform": "linux",
                "role": "both",
                "virtual_ip": "10.99.0.5",
                "virtual_cidr": "10.99.0.5/24",
                "ssh_user": "sunnypea",
                "ssh_port": 22,
                "sunshine_http_port": 47989,
                "sunshine_https_port": 47984,
                "sunshine_enabled": true,
                "last_seen": 1795840000,
                "online": true
            },
            "mesh": {
                "network_name": "nd-sunnypea-14702d35",
                "network_secret": "sec",
                "subnet": "10.99.0.0/24",
                "seed_uri": "udp://lockedflysher.duckdns.org:25565,tcp://lockedflysher.duckdns.org:11010",
                "listen_port": 28443
            },
            "devices": [
                {
                    "device_id": "android-1",
                    "device_name": "android-v2405a",
                    "platform": "android",
                    "role": "controller",
                    "virtual_ip": "10.99.0.3",
                    "virtual_cidr": "10.99.0.3/24",
                    "ssh_user": null,
                    "ssh_port": 22,
                    "sunshine_http_port": 47989,
                    "sunshine_https_port": 47984,
                    "sunshine_enabled": false,
                    "last_seen": 1795840000,
                    "online": false
                }
            ]
        }"#;
        let sess: AccountSession = serde_json::from_str(raw).expect("must deserialize real account.json");
        assert_eq!(sess.user.username, "sunnypea");
        assert_eq!(sess.device.device_name, "mechrevo");
        assert_eq!(sess.devices[0].ssh_user, "");
    }
}

impl AccountSession {
    /// Parses both canonical Linux/Rust `account.json` and legacy macOS Swift camelCase `account.json`.
    pub fn parse_compat_json(raw: &str) -> Result<Self, serde_json::Error> {
        if let Ok(sess) = serde_json::from_str::<AccountSession>(raw) {
            return Ok(sess);
        }
        #[derive(Deserialize)]
        struct MacSwiftAccountJson {
            #[serde(rename = "serverUrl", default)]
            server_url: String,
            #[serde(default)]
            username: String,
            #[serde(default)]
            token: String,
            #[serde(rename = "deviceId", default)]
            device_id: String,
            #[serde(rename = "deviceName", default)]
            device_name: String,
            #[serde(rename = "virtualIp", default)]
            virtual_ip: String,
            #[serde(rename = "virtualCidr", default)]
            virtual_cidr: String,
            mesh: ControlPlaneMeshInfo,
        }
        let mac: MacSwiftAccountJson = serde_json::from_str(raw)?;
        let cidr = if mac.virtual_cidr.is_empty() && !mac.virtual_ip.is_empty() {
            format!("{}/24", mac.virtual_ip)
        } else {
            mac.virtual_cidr
        };
        Ok(AccountSession {
            server_url: mac.server_url,
            token: mac.token,
            ssh_user: std::env::var("USER").unwrap_or_else(|_| "mac".to_string()),
            user: ControlPlaneUser {
                id: 0,
                username: mac.username,
                display_name: String::new(),
                avatar: String::new(),
            },
            device: ControlPlaneDevice {
                device_id: mac.device_id,
                device_name: mac.device_name,
                platform: crate::platform::current_platform_name().to_string(),
                role: "both".to_string(),
                virtual_ip: mac.virtual_ip,
                virtual_cidr: cidr,
                ssh_user: std::env::var("USER").unwrap_or_else(|_| "mac".to_string()),
                ssh_port: 22,
                sunshine_http_port: 47989,
                sunshine_https_port: 47984,
                sunshine_enabled: true,
                lan_ips: Vec::new(),
                mac_addresses: Vec::new(),
                online: true,
                last_seen: 0,
            },
            mesh: mac.mesh,
            devices: Vec::new(),
            client_certs: Vec::new(),
            ssh_public_keys: Vec::new(),
            active_room: None,
        })
    }

    pub fn from_response(
        server_url: &str,
        fallback_token: &str,
        ssh_user: &str,
        resp: ControlPlaneStateResponse,
    ) -> Self {
        Self {
            server_url: server_url.trim_end_matches('/').to_string(),
            token: resp
                .token
                .filter(|t| !t.is_empty())
                .unwrap_or_else(|| fallback_token.to_string()),
            ssh_user: ssh_user.to_string(),
            user: resp.user,
            device: resp.device,
            mesh: resp.mesh,
            devices: resp.devices,
            client_certs: resp.client_certs,
            ssh_public_keys: resp.ssh_public_keys,
            active_room: resp.active_room,
        }
    }

    pub fn mesh_identity_key(&self) -> (String, String, String, String) {
        (
            self.mesh.network_name.clone(),
            self.mesh.network_secret.clone(),
            self.device.virtual_cidr.clone(),
            self.mesh.seed_uri.clone(),
        )
    }
}
