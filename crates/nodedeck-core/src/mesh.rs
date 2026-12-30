use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::collections::HashMap;
use std::fs;
use std::net::UdpSocket;
use std::path::Path;
use std::process::Command;

use crate::models::AccountSession;

/// High-level user routing preference exposed as a simple 2-way toggle:
/// - `Latency` ("延迟优先", default): disables UPnP & symmetric WAN hole-punching so multi-homed
///   campus/carrier gateways cannot hijack traffic onto slow overseas detours, while preserving
///   LAN P2P (2-15ms), normal PortRestricted P2P, and fast domestic UDP 25565 Relay (55-90ms).
/// - `Quality` ("清晰度优先"): enables aggressive UPnP & WAN P2P hole-punching to bypass cloud
///   relay bandwidth caps for high-bitrate video streaming.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "lowercase")]
pub enum MeshRoutingMode {
    #[default]
    Latency,
    Quality,
}

impl MeshRoutingMode {
    pub fn as_str(&self) -> &'static str {
        match self {
            MeshRoutingMode::Latency => "latency",
            MeshRoutingMode::Quality => "quality",
        }
    }

    pub fn from_str_loose(s: &str) -> Self {
        match s.trim().to_ascii_lowercase().as_str() {
            "quality" | "clarity" | "bandwidth" | "p2p" => MeshRoutingMode::Quality,
            _ => MeshRoutingMode::Latency,
        }
    }
}

/// Reads the user's `MeshRoutingMode` from `<state_dir>/mesh_prefs.json` (or `settings.json`).
/// Defaults to `MeshRoutingMode::Latency` when missing or unreadable.
pub fn load_routing_mode(state_dir: &Path) -> MeshRoutingMode {
    for (filename, key) in [
        ("mesh_prefs.json", "routing_mode"),
        ("settings.json", "mesh_routing_mode"),
    ] {
        let p = state_dir.join(filename);
        if let Ok(raw) = fs::read_to_string(&p) {
            if let Ok(v) = serde_json::from_str::<Value>(&raw) {
                if let Some(mode_str) = v.get(key).and_then(Value::as_str) {
                    return MeshRoutingMode::from_str_loose(mode_str);
                }
            }
        }
    }
    MeshRoutingMode::Latency
}

#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq)]
pub enum TransportKind {
    P2pUdp,
    P2pTcp,
    UdpRelay,
    TcpRelay,
    Direct,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct MeshPeerTransport {
    pub ipv4: String,
    pub hostname: String,
    pub is_p2p: bool,
    pub hop_count: u8,
    pub tunnel_proto: String,
    pub relay_via: String,
    pub latency_ms: Option<f64>,
    pub loss_rate_pct: Option<f64>,
}

impl MeshPeerTransport {
    pub fn kind(&self) -> TransportKind {
        let p = self.tunnel_proto.to_lowercase();
        if self.is_p2p {
            if p.contains("tcp") && !p.contains("udp") {
                TransportKind::P2pTcp
            } else {
                TransportKind::P2pUdp
            }
        } else if p.contains("udp") {
            TransportKind::UdpRelay
        } else if p.contains("tcp") {
            TransportKind::TcpRelay
        } else {
            TransportKind::UdpRelay
        }
    }

    pub fn is_tcp_relay(&self) -> bool {
        self.kind() == TransportKind::TcpRelay
    }

    pub fn short_badge(&self) -> String {
        let p = self.tunnel_proto.to_lowercase();
        if self.is_p2p {
            if p.contains("udp") {
                "P2P · UDP".to_string()
            } else if p.contains("tcp") {
                "P2P · TCP".to_string()
            } else if !p.is_empty() {
                format!("P2P · {}", p.to_uppercase())
            } else {
                "P2P".to_string()
            }
        } else if p.contains("udp") {
            "UDP Relay".to_string()
        } else if p.contains("tcp") {
            "TCP Relay".to_string()
        } else {
            format!("Relay({})", self.hop_count)
        }
    }

    pub fn detailed_badge(&self) -> String {
        let mut parts = vec![self.short_badge()];
        if let Some(lat) = self.latency_ms {
            if lat > 0.0 {
                parts.push(format!("{}ms", lat.round() as i64));
            }
        }
        if let Some(loss) = self.loss_rate_pct {
            if loss >= 5.0 {
                parts.push(format!("loss {}%", loss.round() as i64));
            }
        }
        parts.join(" · ")
    }
}

/// Expands seed URI(s) so UDP relay is always preferred before TCP fallback.
/// When multiple explicit URIs are configured (e.g. `udp://host:25565,tcp://host:11010`),
/// preserves them verbatim with UDP ordered first and never fabricates mismatched port pairs.
pub fn expand_seed_uris(raw: &str) -> Vec<String> {
    let tokens: Vec<String> = raw
        .split(|c: char| c == ',' || c.is_whitespace())
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
        .collect();

    if tokens.len() > 1 {
        let mut ordered = Vec::with_capacity(tokens.len());
        for uri in tokens.iter().filter(|u| u.starts_with("udp://")) {
            if !ordered.contains(uri) {
                ordered.push(uri.clone());
            }
        }
        for uri in tokens.iter().filter(|u| !u.starts_with("udp://")) {
            if !ordered.contains(uri) {
                ordered.push(uri.clone());
            }
        }
        return ordered;
    }

    let mut ordered = Vec::new();
    for uri in tokens {
        if let Some(rest) = uri.strip_prefix("tcp://") {
            let udp = format!("udp://{rest}");
            if !ordered.contains(&udp) {
                ordered.push(udp);
            }
            if !ordered.contains(&uri) {
                ordered.push(uri);
            }
        } else if !ordered.contains(&uri) {
            // Explicit udp:// (or ws/wg/quic) URI is preserved verbatim without synthesizing TCP.
            ordered.push(uri);
        }
    }
    ordered
}

/// Discovers primary LAN IPv4 addresses while excluding loopback, link-local,
/// and the EasyTier virtual mesh subnet.
pub fn discover_lan_ips(virtual_cidr: &str) -> Vec<String> {
    let mesh_prefix3 = {
        let ip_only = virtual_cidr.split('/').next().unwrap_or("");
        let octets: Vec<&str> = ip_only.split('.').collect();
        if octets.len() == 4 {
            format!("{}.{}.{}.", octets[0], octets[1], octets[2])
        } else {
            String::new()
        }
    };

    let mut ips = Vec::new();
    // Respect explicit LAN IP hint injected by mobile OS native bridge (e.g. Android Wi-Fi NIC)
    // so VPN TUN interfaces like Clash/ikuuu (172.19.0.1 / 198.18.x.x) never hijack LAN QR links.
    if let Ok(hint) = std::env::var("NODEDECK_LAN_IP") {
        for part in hint.split(',') {
            let ip = part.trim().to_string();
            if is_usable_lan_ip(&ip, &mesh_prefix3) && !ips.contains(&ip) {
                ips.push(ip);
            }
        }
    }
    if !ips.is_empty() {
        return ips;
    }
    for probe in ["119.29.29.29:53", "8.8.8.8:53", "1.1.1.1:53"] {
        if let Ok(sock) = UdpSocket::bind("0.0.0.0:0") {
            if sock.connect(probe).is_ok() {
                if let Ok(local) = sock.local_addr() {
                    let ip = local.ip().to_string();
                    if is_usable_lan_ip(&ip, &mesh_prefix3) && !ips.contains(&ip) {
                        ips.push(ip);
                    }
                }
            }
        }
    }
    // When a system proxy/VPN TUN (e.g. Clash/Surge 198.18.0.1) hijacks the default route,
    // UDP default-route probes miss the physical NIC; enumerate local interface IPv4s as fallback.
    if ips.is_empty() {
        for ip in enumerate_os_lan_ips() {
            if is_usable_lan_ip(&ip, &mesh_prefix3) && !ips.contains(&ip) {
                ips.push(ip);
            }
        }
    }
    // Preserve physical-NIC preference (en0 / wlan0 / 192.168.x.x first) rather than
    // lexicographical sorting that could put VM bridge 10.211.x.x ahead of Wi-Fi 192.168.x.x.
    ips
}

fn enumerate_os_lan_ips() -> Vec<String> {
    #[allow(unused_mut)]
    let mut preferred = Vec::new();
    #[allow(unused_mut)]
    let mut fallback = Vec::new();
    #[cfg(target_os = "macos")]
    {
        if let Ok(res) = Command::new("/sbin/ifconfig").output() {
            let text = String::from_utf8_lossy(&res.stdout);
            let mut cur_iface = "";
            for line in text.lines() {
                if !line.starts_with('\t') && !line.starts_with(' ') {
                    cur_iface = line.split(':').next().unwrap_or("").trim();
                }
                // Skip VPN TUN, loopback, Apple Wireless Direct, VM bridges (Parallels/VMware/Docker),
                // and virtual USB/tethering interfaces.
                if cur_iface.starts_with("utun")
                    || cur_iface.starts_with("lo")
                    || cur_iface.starts_with("awdl")
                    || cur_iface.starts_with("llw")
                    || cur_iface.starts_with("bridge")
                    || cur_iface.starts_with("vmnet")
                    || cur_iface.starts_with("vmenet")
                    || cur_iface.starts_with("anpi")
                    || cur_iface.starts_with("ap")
                    || cur_iface.starts_with("gif")
                    || cur_iface.starts_with("stf")
                {
                    continue;
                }
                let trimmed = line.trim();
                if let Some(rest) = trimmed.strip_prefix("inet ") {
                    if let Some(ip) = rest.split_whitespace().next() {
                        if cur_iface.starts_with("en") {
                            preferred.push(ip.to_string());
                        } else {
                            fallback.push(ip.to_string());
                        }
                    }
                }
            }
        }
    }
    #[cfg(any(target_os = "linux", target_os = "android"))]
    {
        if let Ok(res) = Command::new("ip").args(["-4", "-o", "addr", "show", "scope", "global"]).output() {
            let text = String::from_utf8_lossy(&res.stdout);
            for line in text.lines() {
                let cols: Vec<&str> = line.split_whitespace().collect();
                if cols.len() >= 4 {
                    let iface = cols[1];
                    if iface.starts_with("tun")
                        || iface.starts_with("utun")
                        || iface.starts_with("et-")
                        || iface.starts_with("wg")
                        || iface.starts_with("docker")
                        || iface.starts_with("br-")
                        || iface.starts_with("virbr")
                        || iface.starts_with("veth")
                        || iface.starts_with("rmnet")
                        || iface.starts_with("ccmni")
                        || iface.starts_with("v4-")
                        || iface.starts_with("clat")
                        || iface.starts_with("dummy")
                        || iface.starts_with("p2p")
                    {
                        continue;
                    }
                    if let Some(ip) = cols[3].split('/').next() {
                        if iface.starts_with("wlan") || iface.starts_with("eth") || iface.starts_with("en") {
                            preferred.push(ip.to_string());
                        } else {
                            fallback.push(ip.to_string());
                        }
                    }
                }
            }
        }
    }
    #[cfg(target_os = "windows")]
    {
        use std::os::windows::process::CommandExt;
        const CREATE_NO_WINDOW: u32 = 0x0800_0000;
        if let Ok(res) = Command::new("ipconfig").creation_flags(CREATE_NO_WINDOW).output() {
            let text = String::from_utf8_lossy(&res.stdout);
            let mut skip_adapter = false;
            for line in text.lines() {
                if !line.starts_with(' ') && !line.starts_with('\t') && line.contains("adapter") {
                    let h = line.to_ascii_lowercase();
                    skip_adapter = h.contains("vethernet")
                        || h.contains("wsl")
                        || h.contains("vmware")
                        || h.contains("vmnet")
                        || h.contains("virtualbox")
                        || h.contains("tap-")
                        || h.contains("wintun")
                        || h.contains("wireguard")
                        || h.contains("easytier")
                        || h.contains("loopback")
                        || h.contains("bluetooth");
                    continue;
                }
                if skip_adapter {
                    continue;
                }
                if (line.contains("IPv4") || line.contains("IP Address")) && line.contains(':') {
                    if let Some(rhs) = line.rsplit(':').next() {
                        let ip = rhs.trim().trim_end_matches("(Preferred)").trim();
                        if ip.parse::<std::net::Ipv4Addr>().is_ok() {
                            preferred.push(ip.to_string());
                        }
                    }
                }
            }
        }
    }
    preferred.extend(fallback);
    preferred
}

fn is_usable_lan_ip(ip: &str, mesh_prefix3: &str) -> bool {
    if ip.is_empty()
        || ip.starts_with("127.")
        || ip.starts_with("169.254.")
        || ip.starts_with("198.18.")
        || ip.starts_with("198.19.")
        || ip.starts_with("10.99.")
        || ip.starts_with("10.100.")
        || ip.starts_with("10.101.")
        || ip.contains(':')
    {
        return false;
    }
    if !mesh_prefix3.is_empty() && ip.starts_with(mesh_prefix3) {
        return false;
    }
    true
}

fn escape_toml_str(raw: &str) -> String {
    let mut out = String::with_capacity(raw.len());
    for ch in raw.chars() {
        match ch {
            '\\' => out.push_str("\\\\"),
            '"' => out.push_str("\\\""),
            '\r' | '\n' | '\0' => {}
            c if c.is_control() => {}
            c => out.push(c),
        }
    }
    out
}

/// Generates a uniform EasyTier runtime TOML parameterized by `MeshRoutingMode`.
/// Uses pure UDP listeners and disables TCP hole-punching in all modes.
/// - `Latency` (default): sets `disable_upnp = true` and `disable_sym_hole_punching = true`
///   to avoid multi-homed overseas WAN detours while keeping LAN P2P and fast domestic UDP Relay.
/// - `Quality`: allows UPnP and aggressive UDP hole-punching to maximize direct bandwidth.
pub fn build_easytier_runtime_toml_with_mode(
    session: &AccountSession,
    _lan_ips: &[String],
    dev_name: Option<&str>,
    mode: MeshRoutingMode,
) -> String {
    let port = if session.mesh.listen_port >= 1024 {
        session.mesh.listen_port
    } else {
        28443
    };
    let clean_host = escape_toml_str(&session.device.device_name);
    let clean_cidr = escape_toml_str(&session.device.virtual_cidr);
    let clean_net = escape_toml_str(&session.mesh.network_name);
    let clean_sec = escape_toml_str(&session.mesh.network_secret);
    let peer_blocks: Vec<String> = expand_seed_uris(&session.mesh.seed_uri)
        .into_iter()
        .map(|uri| format!("[[peer]]\nuri = \"{}\"", escape_toml_str(&uri)))
        .collect();

    let (disable_sym, disable_upnp) = match mode {
        MeshRoutingMode::Latency => (true, true),
        MeshRoutingMode::Quality => (false, false),
    };

    let mut out = format!(
        "instance_name = \"nodedeck-mesh\"\n\
         hostname = \"{clean_host}\"\n\
         ipv4 = \"{clean_cidr}\"\n\
         listeners = [\"udp://0.0.0.0:{port}\"]\n\
         rpc_portal = \"127.0.0.1:15888\"\n\n\
         [network_identity]\n\
         network_name = \"{clean_net}\"\n\
         network_secret = \"{clean_sec}\"\n\n\
         {}\n\n\
         [flags]\n\
         default_protocol = \"udp\"\n\
         multi_thread = true\n\
         latency_first = true\n\
         disable_tcp_hole_punching = true\n\
         disable_sym_hole_punching = {disable_sym}\n\
         disable_upnp = {disable_upnp}\n",
        peer_blocks.join("\n\n"),
    );
    if let Some(dev) = dev_name {
        if !dev.is_empty() {
            out.push_str(&format!("dev_name = \"{dev}\"\n"));
        }
    }
    out
}

/// Generates an EasyTier runtime TOML for mobile embedded JNI (`EasyTierJNI`).
/// Mobile JNI reports live peers via `EasyTierJNI.collectNetworkInfos(16)` (no TCP RPC portal needed).
pub fn build_easytier_mobile_toml(
    session: &AccountSession,
    mode: MeshRoutingMode,
    instance_name: &str,
) -> String {
    let base = build_easytier_runtime_toml_with_mode(session, &[], None, mode);
    let clean_inst = instance_name.replace('"', "");
    // Strip `instance_name = "..."` and `rpc_portal = "..."` headers emitted by
    // `build_easytier_runtime_toml_with_mode` so EasyTierJNI never sees duplicates or binds TCP RPC.
    let body: String = base
        .lines()
        .filter(|line| {
            let t = line.trim_start();
            !t.starts_with("instance_name") && !t.starts_with("rpc_portal")
        })
        .collect::<Vec<_>>()
        .join("\n");
    format!("instance_name = \"{clean_inst}\"\n{body}\n")
}

pub const ROOM_EASYTIER_RPC_PORTAL: &str = "127.0.0.1:15889";
pub const ROOM_VOICE_UDP_PORT: u16 = 28445;
const FORBIDDEN_ROOM_PORTS: &[u16] = &[22, 23, 135, 137, 138, 139, 445, 3389, 5900, 47984, 47989, 47990, 48010, 48025];

/// Generates a zero-trust, port-whitelisted EasyTier runtime TOML for a cross-user Co-op Gaming Room.
///
/// Security model (enforced directly inside EasyTier `acl.acl_v1` stateful inbound firewall):
/// - `default_action = 2` (DENY ALL unsolicited inbound packets by default!)
/// - `allow_icmp` (`protocol = 1`, `stateful = true`) so peers can see live latency / ping.
/// - If `room.my_role == "host"`, ONLY the explicitly declared `room.exposed_ports` (excluding
///   protected admin/remote-control ports like SSH 22, SMB 445, RDP 3389, Sunshine 47984/47989/48010,
///   and NodeDeck PeerFS 48025) are permitted inbound!
/// - If `room.my_role != "host"`, ZERO inbound service ports are opened (outbound game connections
///   to the Host's game ports succeed via stateful connection tracking).
pub fn build_room_easytier_runtime_toml(
    room: &crate::models::CoopRoom,
    device_name: &str,
    dev_name: Option<&str>,
    mode: MeshRoutingMode,
) -> String {
    let port = if room.mesh.listen_port >= 1024 && room.mesh.listen_port != 28443 {
        room.mesh.listen_port
    } else {
        28444
    };
    let peer_blocks: Vec<String> = expand_seed_uris(&room.mesh.seed_uri)
        .into_iter()
        .map(|uri| format!("[[peer]]\nuri = \"{}\"", escape_toml_str(&uri)))
        .collect();
    // Co-op Rooms connect friends across heterogeneous home/campus/mobile ISPs where
    // Symmetric NAT is common. Always allow UDP symmetric hole-punching & UPnP so peers
    // achieve reliable P2P traversal while still falling back to UDP relay when needed.
    let _ = mode;
    let (disable_sym, disable_upnp) = (false, false);
    let clean_host = escape_toml_str(device_name);
    let clean_cidr = escape_toml_str(&room.my_virtual_cidr);
    let clean_net = escape_toml_str(&room.mesh.network_name);
    let clean_sec = escape_toml_str(&room.mesh.network_secret);
    let is_host = room.my_role.eq_ignore_ascii_case("host") || room.is_host;
    let role_tag = if is_host { "host" } else { "member" };

    let mut out = format!(
        "instance_name = \"nodedeck-room\"\n\
         hostname = \"{clean_host}\"\n\
         ipv4 = \"{clean_cidr}\"\n\
         listeners = [\"udp://0.0.0.0:{port}\"]\n\
         rpc_portal = \"{ROOM_EASYTIER_RPC_PORTAL}\"\n\n\
         [network_identity]\n\
         network_name = \"{clean_net}\"\n\
         network_secret = \"{clean_sec}\"\n\n\
         {}\n\n\
         [flags]\n\
         default_protocol = \"udp\"\n\
         multi_thread = true\n\
         latency_first = true\n\
         disable_tcp_hole_punching = true\n\
         disable_sym_hole_punching = {disable_sym}\n\
         disable_upnp = {disable_upnp}\n",
        peer_blocks.join("\n\n"),
    );
    if let Some(dev) = dev_name {
        if !dev.is_empty() {
            out.push_str(&format!("dev_name = \"{dev}\"\n"));
        }
    }

    // EasyTier `acl.acl_v1` Protobuf `enum Protocol` values (NOT IP protocol numbers!):
    //   0 = Unspecified (any), 1 = TCP, 2 = UDP, 3 = ICMP, 4 = ICMPv6
    out.push_str(&format!(
        "\n[acl.acl_v1.group]\n\
         members = [\"{role_tag}\"]\n\n\
         [[acl.acl_v1.chains]]\n\
         name = \"nodedeck_room_inbound\"\n\
         chain_type = 1\n\
         description = \"Zero-trust co-op room inbound firewall (default deny)\"\n\
         enabled = true\n\
         default_action = 2\n\n\
         [[acl.acl_v1.chains.rules]]\n\
         name = \"allow_room_icmp\"\n\
         priority = 1000\n\
         action = 1\n\
         enabled = true\n\
         protocol = 3\n\
         ports = []\n\
         stateful = true\n"
    ));

    // Co-op Game Rooms allow encrypted peer-to-peer room voice chat on UDP 28445 inside 10.100.x.0/24!
    if !room.room_type.eq_ignore_ascii_case("collab") {
        out.push_str(&format!(
            "\n[[acl.acl_v1.chains.rules]]\n\
             name = \"allow_room_voice_udp\"\n\
             priority = 990\n\
             action = 1\n\
             enabled = true\n\
             protocol = 2\n\
             ports = [\"{ROOM_VOICE_UDP_PORT}\"]\n\
             stateful = true\n"
        ));
    }

    let http_p = if room.host_sunshine_http_port >= 1024 {
        room.host_sunshine_http_port
    } else {
        47989
    };
    let https_p = http_p.saturating_sub(5);
    let rtsp_p = http_p.saturating_add(21);
    let ctrl_p = http_p.saturating_add(10);
    let video_p = http_p.saturating_add(9);
    let audio_p = http_p.saturating_add(11);
    let tcp_ports = format!("\"{http_p}\", \"{https_p}\", \"{rtsp_p}\"");
    let udp_ports = format!("\"{video_p}\", \"{ctrl_p}\", \"{audio_p}\", \"{rtsp_p}\"");

    let host_ip_cidr: Option<String> = room
        .host
        .as_ref()
        .map(|h| h.virtual_ip.trim().to_string())
        .filter(|s| !s.is_empty())
        .or_else(|| {
            room.members
                .iter()
                .find(|m| m.role == "host")
                .map(|m| m.virtual_ip.trim().to_string())
                .filter(|s| !s.is_empty())
        })
        .map(|ip| if ip.contains('/') { ip } else { format!("{ip}/32") });

    if is_host {
        let mut prio: u32 = 900;
        if room.room_type.eq_ignore_ascii_case("collab") {
            // Temporary Remote Collaboration Host ACL:
            // ONLY permit Sunshine streaming ports (derived from host_sunshine_http_port) + ICMP.
            // SSH (22), SMB (445), RDP (3389), VNC (5900), and all other services remain HARD-BLOCKED!
            out.push_str(&format!(
                "\n[[acl.acl_v1.chains.rules]]\n\
                 name = \"allow_collab_sunshine_tcp\"\n\
                 priority = 900\n\
                 action = 1\n\
                 enabled = true\n\
                 protocol = 1\n\
                 ports = [{tcp_ports}]\n\
                 stateful = true\n\n\
                 [[acl.acl_v1.chains.rules]]\n\
                 name = \"allow_collab_sunshine_udp\"\n\
                 priority = 899\n\
                 action = 1\n\
                 enabled = true\n\
                 protocol = 2\n\
                 ports = [{udp_ports}]\n\
                 stateful = true\n"
            ));
        } else {
            for (idx, p) in room.exposed_ports.iter().enumerate() {
                if p.port == 0 || FORBIDDEN_ROOM_PORTS.contains(&p.port) {
                    continue;
                }
                let proto_lc = p.protocol.trim().to_ascii_lowercase();
                let protos: &[(&str, u8)] = match proto_lc.as_str() {
                    "udp" => &[("udp", 2)],
                    "both" | "tcp+udp" | "udp+tcp" => &[("tcp", 1), ("udp", 2)],
                    _ => &[("tcp", 1)],
                };
                for (tag, proto_num) in protos {
                    out.push_str(&format!(
                        "\n[[acl.acl_v1.chains.rules]]\n\
                         name = \"allow_game_{idx}_{tag}_{}\"\n\
                         priority = {prio}\n\
                         action = 1\n\
                         enabled = true\n\
                         protocol = {proto_num}\n\
                         ports = [\"{}\"]\n\
                         stateful = true\n",
                        p.port, p.port
                    ));
                    prio = prio.saturating_sub(1);
                }
            }
        }
    } else if room.room_type.eq_ignore_ascii_case("collab") {
        // EasyTier ACL stateful conntrack ONLY tracks TCP (EasyTier/EasyTier#1564), NOT UDP.
        // Collaborator keeps default-deny inbound (all local ports remain closed), while permitting
        // return UDP video/audio/ENet datagrams originating strictly from the Host's Sunshine ports.
        let src_ips_line = host_ip_cidr
            .as_deref()
            .map(|c| format!("source_ips = [\"{c}\"]\n"))
            .unwrap_or_default();
        out.push_str(&format!(
            "\n[[acl.acl_v1.chains.rules]]\n\
             name = \"allow_collab_sunshine_udp_return\"\n\
             priority = 950\n\
             action = 1\n\
             enabled = true\n\
             protocol = 2\n\
             {src_ips_line}\
             source_ports = [{udp_ports}]\n\
             ports = []\n\
             stateful = true\n"
        ));
    } else {
        // Co-op Game Room member: permit return UDP datagrams originating strictly from the Host's
        // declared UDP/both game ports so UDP games work cleanly under default-deny inbound ACL.
        let udp_game_ports: Vec<String> = room
            .exposed_ports
            .iter()
            .filter(|p| {
                p.port != 0
                    && !FORBIDDEN_ROOM_PORTS.contains(&p.port)
                    && matches!(
                        p.protocol.trim().to_ascii_lowercase().as_str(),
                        "udp" | "both" | "tcp+udp" | "udp+tcp"
                    )
            })
            .map(|p| format!("\"{}\"", p.port))
            .collect();
        if !udp_game_ports.is_empty() {
            let src_ips_line = host_ip_cidr
                .as_deref()
                .map(|c| format!("source_ips = [\"{c}\"]\n"))
                .unwrap_or_default();
            out.push_str(&format!(
                "\n[[acl.acl_v1.chains.rules]]\n\
                 name = \"allow_game_udp_return\"\n\
                 priority = 950\n\
                 action = 1\n\
                 enabled = true\n\
                 protocol = 2\n\
                 {src_ips_line}\
                 source_ports = [{}]\n\
                 ports = []\n\
                 stateful = true\n",
                udp_game_ports.join(", ")
            ));
        }
    }

    // Explicit Outbound chain (`chain_type = 2`) with stateful TCP tracking so TCP return traffic
    // for outbound connections initiated by this node is ALWAYS tracked in EasyTier ConnTrack.
    out.push_str(
        "\n[[acl.acl_v1.chains]]\n\
         name = \"nodedeck_room_outbound\"\n\
         chain_type = 2\n\
         description = \"Allow outbound room traffic with stateful TCP conntrack\"\n\
         enabled = true\n\
         default_action = 1\n\n\
         [[acl.acl_v1.chains.rules]]\n\
         name = \"allow_room_outbound_tcp_stateful\"\n\
         priority = 1000\n\
         action = 1\n\
         enabled = true\n\
         protocol = 1\n\
         ports = []\n\
         stateful = true\n",
    );

    out
}

/// Derives a cryptographically-bound 4-digit ephemeral Sunshine pairing PIN shared solely between
/// the Host and Collaborator from the room's 192-bit secret, room ID, and collaborator virtual IP.
pub fn derive_collab_pin(room_id: &str, network_secret: &str, peer_virtual_ip: &str) -> String {
    use sha2::{Digest, Sha256};
    let clean_ip = peer_virtual_ip
        .trim()
        .split('/')
        .next()
        .unwrap_or("")
        .trim();
    let mut hasher = Sha256::new();
    hasher.update(format!("nd-collab-pin:{}:{}:{}", room_id.trim(), network_secret.trim(), clean_ip).as_bytes());
    let digest = hasher.finalize();
    let n = u32::from_be_bytes([digest[0], digest[1], digest[2], digest[3]]) % 10_000;
    format!("{n:04}")
}

/// Parses `easytier-cli -o json peer` and optional `easytier-cli -o json route` JSON outputs
/// into canonical `MeshPeerTransport` records, resolving relayed hops' true protocol (`udp` vs `tcp`).
pub fn parse_easytier_transports(
    peer_json: &str,
    route_json: Option<&str>,
) -> Vec<MeshPeerTransport> {
    let peers: Vec<Value> = serde_json::from_str(peer_json).unwrap_or_default();
    let mut proto_by_host: HashMap<String, String> = HashMap::new();
    let mut loss_by_host: HashMap<String, f64> = HashMap::new();

    for item in &peers {
        let host = item
            .get("hostname")
            .and_then(Value::as_str)
            .unwrap_or("")
            .trim()
            .to_lowercase();
        let tp = item
            .get("tunnel_proto")
            .and_then(Value::as_str)
            .unwrap_or("")
            .trim()
            .to_lowercase();
        if !host.is_empty() && !tp.is_empty() && tp != "-" {
            proto_by_host.insert(host.clone(), tp);
        }
        if !host.is_empty() {
            if let Some(loss) = parse_pct_value(item.get("loss_rate")) {
                loss_by_host.insert(host, loss);
            }
        }
    }

    let mut next_hop_by_ip: HashMap<String, String> = HashMap::new();
    let mut next_hop_by_host: HashMap<String, String> = HashMap::new();
    if let Some(rjson) = route_json {
        if let Ok(routes) = serde_json::from_str::<Vec<Value>>(rjson) {
            for r in routes {
                let ip = r
                    .get("ipv4")
                    .and_then(Value::as_str)
                    .unwrap_or("")
                    .split('/')
                    .next()
                    .unwrap_or("")
                    .trim()
                    .to_string();
                let h = r
                    .get("hostname")
                    .and_then(Value::as_str)
                    .unwrap_or("")
                    .trim()
                    .to_lowercase();
                let nh = r
                    .get("next_hop_hostname")
                    .and_then(Value::as_str)
                    .unwrap_or("")
                    .trim()
                    .to_string();
                if !nh.is_empty() && nh != "DIRECT" && nh != "Local" {
                    if !ip.is_empty() {
                        next_hop_by_ip.insert(ip, nh.clone());
                    }
                    if !h.is_empty() {
                        next_hop_by_host.insert(h, nh);
                    }
                }
            }
        }
    }

    let mut out = Vec::new();
    for item in peers {
        let cost_raw = item
            .get("cost")
            .and_then(Value::as_str)
            .unwrap_or("")
            .trim();
        if cost_raw.eq_ignore_ascii_case("Local") {
            continue;
        }
        let ipv4 = item
            .get("ipv4")
            .and_then(Value::as_str)
            .unwrap_or("")
            .split('/')
            .next()
            .unwrap_or("")
            .trim()
            .to_string();
        let hostname = item
            .get("hostname")
            .and_then(Value::as_str)
            .unwrap_or("")
            .trim()
            .to_string();
        if ipv4.is_empty() && hostname.is_empty() {
            continue;
        }

        let is_p2p = cost_raw.eq_ignore_ascii_case("p2p");
        let hop_count = if is_p2p {
            1
        } else {
            parse_relay_hops(cost_raw).unwrap_or(2)
        };

        let mut proto = item
            .get("tunnel_proto")
            .and_then(Value::as_str)
            .unwrap_or("")
            .trim()
            .to_lowercase();
        if proto == "-" {
            proto.clear();
        }
        let relay_via = next_hop_by_ip
            .get(&ipv4)
            .or_else(|| next_hop_by_host.get(&hostname.to_lowercase()))
            .cloned()
            .unwrap_or_default();

        if !is_p2p && proto.is_empty() {
            if !relay_via.is_empty() {
                if let Some(hp) = proto_by_host.get(&relay_via.to_lowercase()) {
                    proto = hp.clone();
                }
            }
            if proto.is_empty() {
                if let Some((_, sp)) = proto_by_host
                    .iter()
                    .find(|(k, _)| k.contains("seed") || k.contains("public"))
                {
                    proto = sp.clone();
                }
            }
        }

        let latency_ms = parse_float_value(item.get("lat_ms"));
        let mut loss_rate_pct = parse_pct_value(item.get("loss_rate"));
        if !is_p2p && loss_rate_pct.unwrap_or(0.0) == 0.0 && !relay_via.is_empty() {
            if let Some(&hop_loss) = loss_by_host.get(&relay_via.to_lowercase()) {
                if hop_loss > 0.0 {
                    loss_rate_pct = Some(hop_loss);
                }
            }
        }

        out.push(MeshPeerTransport {
            ipv4,
            hostname,
            is_p2p,
            hop_count,
            tunnel_proto: proto,
            relay_via,
            latency_ms,
            loss_rate_pct,
        });
    }
    out
}

pub fn match_peer_transport<'a>(
    peers: &'a [MeshPeerTransport],
    address: &str,
    alias: Option<&str>,
) -> Option<&'a MeshPeerTransport> {
    let addr = address.trim().to_lowercase();
    if !addr.is_empty() {
        if let Some(p) = peers
            .iter()
            .find(|p| !p.ipv4.is_empty() && p.ipv4.to_lowercase() == addr)
        {
            return Some(p);
        }
    }
    if let Some(a) = alias.map(|s| s.trim().to_lowercase()).filter(|s| !s.is_empty()) {
        // When a specific target mesh IP was requested (e.g. 10.99.0.4), NEVER fall back
        // to a peer that owns a *different* mesh IP (e.g. 10.99.0.6 with the same hostname
        // "iPad"), otherwise offline duplicate devices falsely show up as online.
        let addr_is_ip = addr.parse::<std::net::Ipv4Addr>().is_ok();
        if let Some(p) = peers.iter().find(|p| {
            p.hostname.to_lowercase() == a
                && (!addr_is_ip || p.ipv4.is_empty() || p.ipv4.to_lowercase() == addr)
        }) {
            return Some(p);
        }
    }
    None
}

/// Queries EasyTier's local RPC portal directly over loopback TCP without spawning
/// `easytier-cli`. Falls back to an empty list when no `easytier-core` is listening.
pub fn fetch_live_peer_transports_direct(rpc_portal: Option<&str>) -> Vec<MeshPeerTransport> {
    crate::easytier_rpc::fetch_live_peer_transports_rpc(rpc_portal).unwrap_or_default()
}

fn parse_relay_hops(cost: &str) -> Option<u8> {
    let start = cost.find('(')?;
    let end = cost.find(')')?;
    if start + 1 < end {
        cost[start + 1..end].parse::<u8>().ok()
    } else {
        None
    }
}

fn parse_float_value(v: Option<&Value>) -> Option<f64> {
    let v = v?;
    if let Some(n) = v.as_f64() {
        return Some(n);
    }
    let s = v.as_str()?.trim();
    if s.is_empty() || s == "-" {
        None
    } else {
        s.parse::<f64>().ok()
    }
}

fn parse_pct_value(v: Option<&Value>) -> Option<f64> {
    let v = v?;
    if let Some(n) = v.as_f64() {
        return Some(n);
    }
    let s = v.as_str()?.replace('%', "").trim().to_string();
    if s.is_empty() || s == "-" {
        None
    } else {
        s.parse::<f64>().ok()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn expand_seed_uris_preserves_distinct_udp_and_tcp_ports() {
        let uris = expand_seed_uris(
            "tcp://lockedflysher.duckdns.org:11010,udp://lockedflysher.duckdns.org:25565",
        );
        assert_eq!(
            uris,
            vec![
                "udp://lockedflysher.duckdns.org:25565",
                "tcp://lockedflysher.duckdns.org:11010",
            ]
        );
    }

    #[test]
    fn expand_seed_uris_expands_single_legacy_tcp_uri() {
        let uris = expand_seed_uris("tcp://seed.example.com:11010");
        assert_eq!(
            uris,
            vec![
                "udp://seed.example.com:11010",
                "tcp://seed.example.com:11010",
            ]
        );
    }

    #[test]
    fn expand_seed_uris_preserves_single_udp_without_synthesizing_tcp() {
        let uris = expand_seed_uris("udp://lockedflysher.duckdns.org:25565");
        assert_eq!(uris, vec!["udp://lockedflysher.duckdns.org:25565"]);
    }

    #[test]
    fn build_runtime_toml_enforces_pure_udp_without_private_mapped_listeners() {
        let json = r#"{
            "server_url": "https://lockedflysher.duckdns.org",
            "token": "t",
            "user": {"email": "a@b.c", "username": "u"},
            "device": {"id": "1", "device_name": "mechrevo", "platform": "linux", "virtual_ip": "10.99.0.5", "virtual_cidr": "10.99.0.5/24"},
            "mesh": {"network_name": "nd-u", "network_secret": "sec", "seed_uri": "udp://lockedflysher.duckdns.org:25565", "listen_port": 28443}
        }"#;
        let session = AccountSession::parse_compat_json(json).unwrap();
        let toml = build_easytier_runtime_toml_with_mode(
            &session,
            &["192.168.31.254".into()],
            Some("et-nodedeck"),
            MeshRoutingMode::Latency,
        );
        assert!(toml.contains("listeners = [\"udp://0.0.0.0:28443\"]"));
        assert!(!toml.contains("tcp://0.0.0.0:28443"));
        assert!(!toml.contains("mapped_listeners"));
        assert!(toml.contains("disable_tcp_hole_punching = true"));
        assert!(toml.contains("disable_sym_hole_punching = true"));
        assert!(toml.contains("disable_upnp = true"));
        assert!(toml.contains("uri = \"udp://lockedflysher.duckdns.org:25565\""));
        assert!(!toml.contains("tcp://lockedflysher.duckdns.org"));

        let q_toml = build_easytier_runtime_toml_with_mode(
            &session,
            &[],
            Some("et-nodedeck"),
            MeshRoutingMode::Quality,
        );
        assert!(q_toml.contains("disable_sym_hole_punching = false"));
        assert!(q_toml.contains("disable_upnp = false"));
        assert!(q_toml.contains("disable_tcp_hole_punching = true"));
    }

    #[test]
    fn parse_transports_resolves_udp_relay_for_dual_tcp_udp_seed() {
        let peer_json = r#"[
            {"ipv4": "10.99.0.5/24", "hostname": "mechrevo", "cost": "Local", "lat_ms": "-", "loss_rate": "-", "tunnel_proto": "-"},
            {"ipv4": "", "hostname": "PublicServer_cloud-seed", "cost": "p2p", "lat_ms": "34.5", "loss_rate": "0.0%", "tunnel_proto": "tcp,udp"},
            {"ipv4": "10.99.0.10/24", "hostname": "mac", "cost": "relay(2)", "lat_ms": "86.0", "loss_rate": "0.0%", "tunnel_proto": ""}
        ]"#;
        let route_json = r#"[
            {"ipv4": "10.99.0.10/24", "hostname": "mac", "next_hop_hostname": "PublicServer_cloud-seed"}
        ]"#;
        let peers = parse_easytier_transports(peer_json, Some(route_json));
        let mac = match_peer_transport(&peers, "10.99.0.10", Some("mac")).expect("mac peer");
        assert!(!mac.is_p2p);
        assert_eq!(mac.kind(), TransportKind::UdpRelay);
        assert!(!mac.is_tcp_relay());
        assert_eq!(mac.short_badge(), "UDP Relay");
        assert_eq!(mac.detailed_badge(), "UDP Relay · 86ms");
    }

    #[test]
    fn parse_transports_flags_pure_tcp_relay_and_inherits_hop_loss() {
        let peer_json = r#"[
            {"ipv4": "", "hostname": "PublicServer_cloud-seed", "cost": "p2p", "lat_ms": "165.4", "loss_rate": "48.0%", "tunnel_proto": "tcp"},
            {"ipv4": "10.99.0.5/24", "hostname": "mechrevo", "cost": "relay(2)", "lat_ms": "229.0", "loss_rate": "0.0%", "tunnel_proto": ""}
        ]"#;
        let route_json = r#"[
            {"ipv4": "10.99.0.5/24", "hostname": "mechrevo", "next_hop_hostname": "PublicServer_cloud-seed"}
        ]"#;
        let peers = parse_easytier_transports(peer_json, Some(route_json));
        let mech = match_peer_transport(&peers, "10.99.0.5", None).expect("mechrevo peer");
        assert!(mech.is_tcp_relay());
        assert_eq!(mech.short_badge(), "TCP Relay");
        assert_eq!(mech.detailed_badge(), "TCP Relay · 229ms · loss 48%");
    }

    #[test]
    fn match_peer_transport_does_not_falsely_match_offline_duplicate_alias_on_different_ip() {
        let peer_json = r#"[
            {"ipv4": "10.99.0.6/24", "hostname": "iPad", "cost": "p2p", "lat_ms": "22.0", "loss_rate": "0.0%", "tunnel_proto": "udp"}
        ]"#;
        let peers = parse_easytier_transports(peer_json, None);
        assert!(match_peer_transport(&peers, "10.99.0.6", Some("iPad")).is_some());
        assert!(
            match_peer_transport(&peers, "10.99.0.4", Some("iPad")).is_none(),
            "offline duplicate iPad at 10.99.0.4 must NOT match active peer 10.99.0.6 by alias"
        );
        assert!(
            match_peer_transport(&peers, "", Some("iPad")).is_some(),
            "alias-only lookup when address is empty still works"
        );
    }

    #[test]
    fn build_room_toml_enforces_default_deny_acl_for_host_and_member() {
        use crate::models::{parse_nodedeck_invite, ControlPlaneMeshInfo, CoopRoom, RoomPortRule};
        let mut room = CoopRoom {
            id: "rm-test01".into(),
            room_type: "game".into(),
            status: "active".into(),
            expires_at: 0,
            room_code: "K7M9P2".into(),
            invite_code: "K7M9P2".into(),
            share_url: String::new(),
            share_text: String::new(),
            name: "MC Room".into(),
            game_name: "Minecraft".into(),
            has_password: true,
            owner_user_id: 1,
            owner_username: "alice".into(),
            is_owner: true,
            is_host: true,
            is_guest_viewer: false,
            my_role: "host".into(),
            my_virtual_ip: "10.100.1.1".into(),
            my_virtual_cidr: "10.100.1.1/24".into(),
            is_active_on_this_device: true,
            acl_revision: 1,
            max_members: 16,
            host_sunshine_http_port: 47989,
            collab_peer: None,
            host: None,
            exposed_ports: vec![
                RoomPortRule { port: 25565, protocol: "tcp".into(), label: "MC".into(), connect_address: "10.100.1.1:25565".into() },
                RoomPortRule { port: 22, protocol: "tcp".into(), label: "SSH".into(), connect_address: "".into() },
                RoomPortRule { port: 48025, protocol: "tcp".into(), label: "PeerFS".into(), connect_address: "".into() },
            ],
            mesh: ControlPlaneMeshInfo {
                network_name: "nd-room-abc".into(),
                network_secret: "roomsec".into(),
                subnet: "10.100.1.0/24".into(),
                seed_uri: "udp://lockedflysher.duckdns.org:25565".into(),
                listen_port: 28444,
            },
            members: vec![],
            created_at: 0,
            updated_at: 0,
        };
        let host_toml = build_room_easytier_runtime_toml(&room, "mac", Some("et-ndroom"), MeshRoutingMode::Latency);
        assert!(host_toml.contains("default_action = 2"));
        assert!(host_toml.contains("name = \"allow_room_icmp\"\npriority = 1000\naction = 1\nenabled = true\nprotocol = 3\nports = []"));
        assert!(host_toml.contains("name = \"allow_room_voice_udp\"\npriority = 990\naction = 1\nenabled = true\nprotocol = 2\nports = [\"28445\"]"));
        assert!(host_toml.contains("protocol = 1\nports = [\"25565\"]"));
        assert!(!host_toml.contains("ports = [\"22\"]"), "SSH port 22 must NEVER be allowed!");
        assert!(!host_toml.contains("ports = [\"48025\"]"), "PeerFS port 48025 must NEVER be allowed!");
        assert!(host_toml.contains("rpc_portal = \"127.0.0.1:15889\""));

        // Collab host mode opens ONLY Sunshine ports and still blocks SSH 22 & SMB 445
        room.room_type = "collab".into();
        let collab_host_toml = build_room_easytier_runtime_toml(&room, "mac", None, MeshRoutingMode::Latency);
        assert!(collab_host_toml.contains("default_action = 2"));
        assert!(collab_host_toml.contains("name = \"allow_room_icmp\"\npriority = 1000\naction = 1\nenabled = true\nprotocol = 3\nports = []"));
        assert!(collab_host_toml.contains("name = \"allow_collab_sunshine_tcp\"\npriority = 900\naction = 1\nenabled = true\nprotocol = 1\nports = [\"47989\", \"47984\", \"48010\"]"));
        assert!(collab_host_toml.contains("name = \"allow_collab_sunshine_udp\"\npriority = 899\naction = 1\nenabled = true\nprotocol = 2\nports = [\"47998\", \"47999\", \"48000\", \"48010\"]"));
        assert!(!collab_host_toml.contains("\"22\""));
        assert!(!collab_host_toml.contains("\"445\""));

        room.is_host = false;
        room.my_role = "member".into();
        let member_toml = build_room_easytier_runtime_toml(&room, "bob-pc", None, MeshRoutingMode::Latency);
        assert!(member_toml.contains("default_action = 2"));
        assert!(member_toml.contains("allow_room_icmp"));
        assert!(member_toml.contains("allow_collab_sunshine_udp_return"));
        assert!(member_toml.contains("source_ports = [\"47998\", \"47999\", \"48000\", \"48010\"]"));
        assert!(member_toml.contains("chain_type = 2"));
        assert!(!member_toml.contains("allow_collab_sunshine_tcp"), "Collaborator must NOT open inbound TCP ports!");

        // Deterministic PIN derivation parity across CIDR and bare IP
        let pin_a = derive_collab_pin("cl-abc123", "secret-xyz", "10.100.5.2/24");
        let pin_b = derive_collab_pin("cl-abc123", "secret-xyz", "10.100.5.2");
        assert_eq!(pin_a.len(), 4);
        assert_eq!(pin_a, pin_b);
        assert!(pin_a.chars().all(|c| c.is_ascii_digit()));

        // Share text & deep link parser tests
        let p1 = parse_nodedeck_invite("[nodedeck][alice][邀请你来协作][C-8K4M9P2X] https://example.com/nodedeck-api/collab/C-8K4M9P2X").unwrap();
        assert_eq!(p1.kind, "collab");
        assert_eq!(p1.code, "C-8K4M9P2X");
        assert_eq!(p1.inviter, "alice");
        assert_eq!(p1.server_url, "https://example.com/nodedeck-api");

        let p2 = parse_nodedeck_invite("nodedeck://collab?code=C-ABCD1234&inviter=sunnypea&server=https%3A%2F%2Flockedflysher.duckdns.org%3A8443%2Fnodedeck-api").unwrap();
        assert_eq!(p2.kind, "collab");
        assert_eq!(p2.code, "C-ABCD1234");
        assert_eq!(p2.inviter, "sunnypea");
        assert_eq!(p2.server_url, "https://lockedflysher.duckdns.org:8443/nodedeck-api");

        // Regression: spaced assist code `C-XXXX XXXX` & Chinese share text without space before https://
        let p3 = parse_nodedeck_invite("C-8K4M 9P2X").unwrap();
        assert_eq!(p3.kind, "collab");
        assert_eq!(p3.code, "C-8K4M9P2X");

        let p4 = parse_nodedeck_invite(
            "我邀请你通过 NodeDeck 远程协助「MyMac」，打开链接或输入邀请码 C-8K4M 9P2X 即可临时连接（断开即收回权限）：https://example.com/nodedeck-api/collab/C-8K4M9P2X"
        ).unwrap();
        assert_eq!(p4.kind, "collab");
        assert_eq!(p4.code, "C-8K4M9P2X");
        assert_eq!(p4.server_url, "https://example.com/nodedeck-api");

        let p5 = parse_nodedeck_invite(
            "alice 邀请你一起玩「Project Zomboid」，房间「PZ」已就绪：\nhttps://lockedflysher.duckdns.org:8443/nodedeck-api/room/MDC7ER\n房间码：MDC7ER"
        ).unwrap();
        assert_eq!(p5.kind, "room");
        assert_eq!(p5.code, "MDC7ER");
        assert_eq!(p5.server_url, "https://lockedflysher.duckdns.org:8443/nodedeck-api");
    }

    #[test]
    fn build_mobile_toml_has_single_instance_name_and_valid_toml() {
        let json = r#"{
            "server_url": "https://example.com/nodedeck-api",
            "token": "tok",
            "user": {"email": "a@b.c", "username": "alice"},
            "device": {"id": "android-1", "device_name": "Pixel", "platform": "android", "virtual_ip": "10.99.0.9", "virtual_cidr": "10.99.0.9/24"},
            "mesh": {"network_name": "nd-net", "network_secret": "nd-sec", "seed_uri": "udp://seed.example.com:25565", "listen_port": 28443}
        }"#;
        let session = AccountSession::parse_compat_json(json).unwrap();
        let toml = build_easytier_mobile_toml(&session, MeshRoutingMode::Latency, "nodedeck-mesh");
        assert_eq!(
            toml.lines().filter(|l| l.trim_start().starts_with("instance_name")).count(),
            1,
            "mobile TOML must contain exactly one instance_name line:\n{toml}"
        );
    }

    #[test]
    fn usable_lan_ip_rejects_proxy_fake_ip_and_mesh_subnet() {
        assert!(!is_usable_lan_ip("198.18.0.1", "10.99.0."));
        assert!(!is_usable_lan_ip("198.19.255.1", "10.99.0."));
        assert!(!is_usable_lan_ip("10.99.0.10", "10.99.0."));
        assert!(!is_usable_lan_ip("127.0.0.1", "10.99.0."));
        assert!(!is_usable_lan_ip("169.254.1.2", "10.99.0."));
        assert!(is_usable_lan_ip("192.168.31.184", "10.99.0."));
        assert!(is_usable_lan_ip("10.211.55.2", "10.99.0."));
        let discovered = discover_lan_ips("10.99.0.10/24");
        assert!(discovered.iter().all(|ip| !ip.starts_with("198.18.") && !ip.starts_with("198.19.")));
    }
}
