//! `nodedeck-ffi` — UniFFI bridge exposing `nodedeck-core` to Swift (macOS/iOS) and Kotlin (Android).
//!
//! Single source of truth for EasyTier TOML & Zero-Trust ACL generation, peer transport parsing,
//! stream bitrate math, PeerFS/clipboard crypto, invite link parsing, room voice framing, and semver/SHA-256.

use std::collections::HashSet;
use std::net::{IpAddr, Ipv4Addr, SocketAddr};
use std::path::Path;

use nodedeck_core::mesh::{
    build_easytier_runtime_toml_with_mode, build_room_easytier_runtime_toml, derive_collab_pin,
    expand_seed_uris, parse_easytier_transports, MeshRoutingMode,
};
use nodedeck_core::models::{
    AccountSession, ControlPlaneDevice, ControlPlaneMeshInfo, ControlPlaneUser, CoopRoom,
    RoomPortRule,
};
use nodedeck_core::peer_protocol::{
    clipboard_hash, derive_auth_token, is_allowed_mesh_or_loopback_ip, is_protected_security_path,
    make_non_colliding_name, parse_invite_link,
};
use nodedeck_core::room_voice::{build_packet, is_room_mesh_ip, parse_packet};
use nodedeck_core::stream_math::recommended_bitrate_kbps;
use nodedeck_core::updater::{is_newer_version, parse_sha256_sums};

uniffi::setup_scaffolding!();

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiRoomPortRule {
    pub port: u16,
    pub protocol: String,
    pub label: String,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiPeerTransport {
    pub hostname: String,
    pub ipv4: String,
    pub is_p2p: bool,
    pub is_udp_relay: bool,
    pub is_tcp_relay: bool,
    pub tunnel_proto: String,
    pub latency_ms: Option<f64>,
    pub loss_rate_pct: Option<f64>,
    pub badge: String,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiParsedInvite {
    pub kind: String,
    pub code: String,
    pub inviter: String,
    pub server_url: String,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiSha256Entry {
    pub filename: String,
    pub sha256: String,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct FfiVoiceFrame {
    pub sender_name: String,
    pub speaking: bool,
    pub level: u8,
    pub payload_b64: String,
}

#[uniffi::export]
pub fn nodedeck_core_version() -> String {
    env!("CARGO_PKG_VERSION").to_string()
}

#[uniffi::export]
pub fn ffi_expand_seed_uris(raw: String) -> Vec<String> {
    expand_seed_uris(&raw)
}

#[uniffi::export]
#[allow(clippy::too_many_arguments)]
pub fn ffi_build_easytier_runtime_toml(
    device_name: String,
    virtual_cidr: String,
    listen_port: u16,
    network_name: String,
    network_secret: String,
    seed_uri: String,
    lan_ips: Vec<String>,
    dev_name: String,
    routing_mode: String,
) -> String {
    let sess = AccountSession {
        server_url: String::new(),
        token: String::new(),
        ssh_user: String::new(),
        user: ControlPlaneUser {
            id: 0,
            username: String::new(),
            display_name: String::new(),
            avatar: String::new(),
        },
        device: ControlPlaneDevice {
            device_id: String::new(),
            device_name,
            platform: String::new(),
            role: String::new(),
            virtual_ip: virtual_cidr.split('/').next().unwrap_or("").to_string(),
            virtual_cidr,
            ssh_user: String::new(),
            ssh_port: 22,
            sunshine_http_port: 47989,
            sunshine_https_port: 47984,
            sunshine_enabled: false,
            lan_ips: lan_ips.clone(),
            mac_addresses: Vec::new(),
            online: true,
            last_seen: 0,
        },
        mesh: ControlPlaneMeshInfo {
            network_name,
            network_secret,
            seed_uri,
            subnet: String::new(),
            listen_port,
        },
        devices: Vec::new(),
        client_certs: Vec::new(),
        ssh_public_keys: Vec::new(),
        active_room: None,
    };
    let mode = MeshRoutingMode::from_str_loose(&routing_mode);
    let dev_opt = if dev_name.trim().is_empty() {
        None
    } else {
        Some(dev_name.as_str())
    };
    build_easytier_runtime_toml_with_mode(&sess, &lan_ips, dev_opt, mode)
}

#[uniffi::export]
#[allow(clippy::too_many_arguments)]
pub fn ffi_build_room_easytier_toml(
    device_name: String,
    room_type: String,
    room_virtual_cidr: String,
    room_listen_port: u16,
    room_network_name: String,
    room_network_secret: String,
    seed_uri: String,
    dev_name: String,
    is_host: bool,
    open_ports: Vec<FfiRoomPortRule>,
    routing_mode: String,
) -> String {
    let room = CoopRoom {
        id: String::new(),
        room_type,
        status: "active".into(),
        expires_at: 0,
        room_code: String::new(),
        invite_code: String::new(),
        share_url: String::new(),
        share_text: String::new(),
        name: String::new(),
        game_name: String::new(),
        has_password: false,
        owner_user_id: 0,
        owner_username: String::new(),
        is_owner: is_host,
        is_host,
        is_guest_viewer: false,
        my_role: if is_host { "host".into() } else { "member".into() },
        my_virtual_ip: room_virtual_cidr.split('/').next().unwrap_or("").to_string(),
        my_virtual_cidr: room_virtual_cidr,
        is_active_on_this_device: true,
        acl_revision: 1,
        max_members: 16,
        host_sunshine_http_port: 47989,
        collab_peer: None,
        host: None,
        exposed_ports: open_ports
            .into_iter()
            .map(|p| RoomPortRule {
                port: p.port,
                protocol: p.protocol,
                label: p.label,
                connect_address: String::new(),
            })
            .collect(),
        mesh: ControlPlaneMeshInfo {
            network_name: room_network_name,
            network_secret: room_network_secret,
            seed_uri,
            subnet: String::new(),
            listen_port: room_listen_port,
        },
        members: Vec::new(),
        created_at: 0,
        updated_at: 0,
    };
    let mode = MeshRoutingMode::from_str_loose(&routing_mode);
    let dev_opt = if dev_name.trim().is_empty() {
        None
    } else {
        Some(dev_name.as_str())
    };
    build_room_easytier_runtime_toml(&room, &device_name, dev_opt, mode)
}

#[uniffi::export]
pub fn ffi_parse_easytier_transports(
    peers_json: String,
    routes_json: String,
) -> Vec<FfiPeerTransport> {
    let routes_opt = if routes_json.trim().is_empty() {
        None
    } else {
        Some(routes_json.as_str())
    };
    parse_easytier_transports(&peers_json, routes_opt)
        .into_iter()
        .map(|t| {
            let badge = t.detailed_badge();
            FfiPeerTransport {
                hostname: t.hostname,
                ipv4: t.ipv4,
                is_p2p: t.is_p2p,
                is_udp_relay: !t.is_p2p && t.tunnel_proto.eq_ignore_ascii_case("udp"),
                is_tcp_relay: !t.is_p2p && t.tunnel_proto.eq_ignore_ascii_case("tcp"),
                tunnel_proto: t.tunnel_proto,
                latency_ms: t.latency_ms,
                loss_rate_pct: t.loss_rate_pct,
                badge,
            }
        })
        .collect()
}

#[uniffi::export]
pub fn ffi_derive_collab_pin(
    room_id: String,
    network_secret: String,
    peer_virtual_ip: String,
) -> String {
    derive_collab_pin(&room_id, &network_secret, &peer_virtual_ip)
}

#[uniffi::export]
pub fn ffi_recommended_stream_bitrate_kbps(width: u32, height: u32, fps: u32) -> u32 {
    recommended_bitrate_kbps(width, height, fps)
}

#[uniffi::export]
pub fn ffi_derive_peer_auth_token(network_name: String, network_secret: String) -> String {
    derive_auth_token(&network_name, &network_secret)
}

#[uniffi::export]
pub fn ffi_clipboard_content_hash(text: String) -> String {
    clipboard_hash(&text)
}

#[uniffi::export]
pub fn ffi_make_non_colliding_filename(
    original_name: String,
    is_dir: bool,
    existing_names: Vec<String>,
) -> String {
    let set: HashSet<String> = existing_names.into_iter().collect();
    make_non_colliding_name(&original_name, is_dir, &set)
}

#[uniffi::export]
pub fn ffi_is_allowed_mesh_or_loopback_ip(ip_str: String) -> bool {
    ip_str
        .trim()
        .parse::<IpAddr>()
        .map(is_allowed_mesh_or_loopback_ip)
        .unwrap_or(false)
}

#[uniffi::export]
pub fn ffi_is_room_mesh_ip(ip_str: String) -> bool {
    ip_str
        .trim()
        .parse::<IpAddr>()
        .map(is_room_mesh_ip)
        .unwrap_or(false)
}

#[uniffi::export]
pub fn ffi_is_protected_security_path(path_str: String) -> bool {
    is_protected_security_path(Path::new(&path_str))
}

#[uniffi::export]
pub fn ffi_parse_nodedeck_invite_link(
    raw: String,
    default_server_url: String,
) -> Option<FfiParsedInvite> {
    parse_invite_link(&raw, &default_server_url).map(|p| FfiParsedInvite {
        kind: p.kind,
        code: p.code,
        inviter: p.inviter,
        server_url: p.server_url,
    })
}

#[uniffi::export]
pub fn ffi_is_newer_version(candidate: String, current: String) -> bool {
    is_newer_version(&candidate, &current)
}

#[uniffi::export]
pub fn ffi_parse_sha256sums(raw: String) -> Vec<FfiSha256Entry> {
    let mut entries: Vec<FfiSha256Entry> = parse_sha256_sums(&raw)
        .into_iter()
        .map(|(filename, sha256)| FfiSha256Entry { filename, sha256 })
        .collect();
    entries.sort_by(|a, b| a.filename.cmp(&b.filename));
    entries
}

#[uniffi::export]
pub fn ffi_encode_room_voice_packet(
    seq: u16,
    speaking: bool,
    level: u8,
    sender_name: String,
    pcm_ulaw: Vec<u8>,
) -> Vec<u8> {
    build_packet(speaking, seq, level, &sender_name, &pcm_ulaw)
}

#[uniffi::export]
pub fn ffi_decode_room_voice_packet(bytes: Vec<u8>) -> Option<FfiVoiceFrame> {
    let dummy = SocketAddr::new(IpAddr::V4(Ipv4Addr::new(10, 100, 0, 1)), 28445);
    parse_packet(&bytes, dummy).map(|f| FfiVoiceFrame {
        sender_name: f.name,
        speaking: f.speaking,
        level: f.level,
        payload_b64: f.b64,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn ffi_bridge_roundtrips_core_primitives() {
        assert_eq!(nodedeck_core_version(), env!("CARGO_PKG_VERSION"));
        assert!(ffi_is_allowed_mesh_or_loopback_ip("10.99.0.1".into()));
        assert!(!ffi_is_allowed_mesh_or_loopback_ip("10.100.1.2".into()));
        assert!(ffi_is_room_mesh_ip("10.100.3.2".into()));
        assert!(!ffi_is_room_mesh_ip("192.168.1.5".into()));
        assert!(ffi_is_protected_security_path("/Users/x/.ssh/id_ed25519".into()));
        assert!(ffi_is_newer_version("v3.3.0".into(), "3.2.1".into()));
        assert!(!ffi_is_newer_version("3.2.1".into(), "3.3.0".into()));
        let pkt = ffi_encode_room_voice_packet(7, true, 120, "Alex".into(), vec![0xaa, 0xbb]);
        let dec = ffi_decode_room_voice_packet(pkt).expect("valid voice packet");
        assert!(dec.speaking);
        assert_eq!(dec.level, 120);
        assert_eq!(dec.sender_name, "Alex");
        assert!(!dec.payload_b64.is_empty());
        let inv = ffi_parse_nodedeck_invite_link("C-1234ABCD".into(), "https://srv".into()).unwrap();
        assert_eq!(inv.kind, "collab");
        assert_eq!(inv.code, "C-1234ABCD");
    }
}
