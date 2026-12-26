//! Zero-Account LAN Auto-Discovery & 6-Digit Mutual Confirmation Pairing (`lan_discovery.rs`)
//!
//! 1. UDP Broadcast Beacon on port 48026 (`SO_REUSEADDR` + `SO_BROADCAST`, non-fatal if busy):
//!    broadcasts every 3s and tracks nearby LAN NodeDeck peers with a 15s TTL.
//! 2. 6-Digit Mutual Confirmation Pairing over PeerFS `:48025`:
//!    unauthenticated rate-limited request/status exchange that displays a CSPRNG 6-digit code
//!    on both devices, emits a real-time SSE `lan_pair_request` event to the Host UI, and upon
//!    approval issues a persistent `HostAccessStore` `client_token`, local `peer_token`, and
//!    injects the requester's Moonlight/Sunshine mTLS certificate automatically.

use anyhow::{anyhow, bail, Result};
use rand::RngCore;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::collections::HashMap;
use std::net::{IpAddr, Ipv4Addr, SocketAddr};
use std::path::Path;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use crate::peer_fs::PEER_FILE_AGENT_PORT;

pub const LAN_DISCOVERY_PORT: u16 = 48026;
pub const LAN_BEACON_MAGIC: &str = "nodedeck-lan-v1";
pub const LAN_BEACON_VERSION: &str = env!("CARGO_PKG_VERSION");
pub const LAN_PEER_TTL: Duration = Duration::from_secs(15);
pub const LAN_PAIR_REQUEST_TTL_SECS: u64 = 90;

const MAX_PAIR_REQUESTS_PER_MIN: usize = 10;
const MAX_PAIR_STATUS_POLLS_PER_MIN: usize = 120;
const MAX_PENDING_PAIR_REQUESTS: usize = 64;

/// Returns true for private RFC1918 LAN, link-local, ULA IPv6, personal mesh (`10.99.x.x`),
/// and loopback addresses; rejects public WAN, CGNAT (`100.64.0.0/10`), and cross-user co-op
/// room (`10.100.0.0/16`) ranges.
pub fn is_private_lan_or_loopback_ip(ip: IpAddr) -> bool {
    match ip {
        IpAddr::V4(v4) => is_private_lan_or_loopback_v4(v4),
        IpAddr::V6(v6) => {
            if v6.is_loopback() {
                return true;
            }
            if let Some(v4) = v6.to_ipv4_mapped() {
                return is_private_lan_or_loopback_v4(v4);
            }
            let seg0 = v6.segments()[0];
            // Unique Local Address fc00::/7 or Link-Local fe80::/10
            (seg0 & 0xfe00) == 0xfc00 || (seg0 & 0xffc0) == 0xfe80
        }
    }
}

fn is_private_lan_or_loopback_v4(v4: Ipv4Addr) -> bool {
    let [a, b, _, _] = v4.octets();
    if a == 127 {
        return true;
    }
    if a == 10 {
        // Reject cross-user co-op guest room subnets (10.100.0.0/16 and overflow 10.101.0.0/16)
        return b != 100 && b != 101;
    }
    if a == 172 && (16..=31).contains(&b) {
        return true;
    }
    if a == 192 && b == 168 {
        return true;
    }
    if a == 169 && b == 254 {
        return true;
    }
    false
}

/// Loads or creates a persistent per-host CSPRNG `lan_peer_token` stored at
/// `<state_dir>/lan_peer_token.txt` (0600 permissions) so zero-account LAN mode always has
/// a stable host peer token independent of cloud login state.
pub fn load_or_create_lan_peer_token(state_dir: &Path) -> String {
    let path = state_dir.join("lan_peer_token.txt");
    if let Ok(raw) = std::fs::read_to_string(&path) {
        let trimmed = raw.trim().to_string();
        if trimmed.len() >= 32 {
            return trimmed;
        }
    }
    let tok = nodedeck_core::platform::generate_secure_hex_token(32);
    let _ = nodedeck_core::platform::secure_write_file(&path, tok.as_bytes());
    tok
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct LanBeaconPayload {
    pub magic: String,
    pub device_id: String,
    pub device_name: String,
    pub os: String,
    #[serde(default = "default_peer_fs_port")]
    pub peer_fs_port: u16,
    #[serde(default = "default_sunshine_port")]
    pub sunshine_port: u16,
    #[serde(default)]
    pub version: String,
}

fn default_peer_fs_port() -> u16 {
    PEER_FILE_AGENT_PORT
}

fn default_sunshine_port() -> u16 {
    47989
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct LanPeer {
    pub device_id: String,
    pub device_name: String,
    pub os: String,
    pub lan_ip: String,
    pub peer_fs_port: u16,
    pub sunshine_port: u16,
    pub version: String,
    pub last_seen_epoch: u64,
}

struct LanPeerEntry {
    peer: LanPeer,
    last_seen: Instant,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct IncomingLanPairRequestView {
    pub request_id: String,
    pub code: String,
    pub requester_device_id: String,
    pub requester_name: String,
    pub requester_os: String,
    pub requester_ip: String,
    pub created_at_epoch: u64,
    pub expires_in_sec: u64,
}

#[derive(Debug, Clone)]
pub struct PendingRequesterDetails {
    pub request_id: String,
    pub requester_device_id: String,
    pub requester_name: String,
    pub requester_os: String,
    pub requester_cert_pem: String,
    pub requester_unique_id: String,
}

#[derive(Debug, Clone)]
pub struct ApprovedLanPairBundle {
    pub peer_token: String,
    pub client_token: String,
    pub host_device_id: String,
    pub host_name: String,
    pub host_os: String,
    pub sunshine_port: u16,
}

#[derive(Debug, Clone)]
pub enum LanPairStatus {
    Pending,
    Approved(ApprovedLanPairBundle),
    Rejected,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CreateLanPairResponse {
    pub ok: bool,
    pub request_id: String,
    pub code: String,
    pub host_name: String,
    pub host_os: String,
    pub expires_in_sec: u64,
}

#[derive(Debug, Clone)]
pub enum LanPairError {
    RateLimited,
    InvalidRequest(String),
}

struct StoredLanPairRequest {
    request_id: String,
    code: String,
    requester_device_id: String,
    requester_name: String,
    requester_os: String,
    requester_ip: String,
    requester_cert_pem: String,
    requester_unique_id: String,
    created_at_epoch: u64,
    expires_at: Instant,
    status: LanPairStatus,
}

impl StoredLanPairRequest {
    fn remaining_secs(&self, now: Instant) -> u64 {
        self.expires_at
            .checked_duration_since(now)
            .map(|d| d.as_secs())
            .unwrap_or(0)
    }

    fn to_view(&self, now: Instant) -> IncomingLanPairRequestView {
        IncomingLanPairRequestView {
            request_id: self.request_id.clone(),
            code: self.code.clone(),
            requester_device_id: self.requester_device_id.clone(),
            requester_name: self.requester_name.clone(),
            requester_os: self.requester_os.clone(),
            requester_ip: self.requester_ip.clone(),
            created_at_epoch: self.created_at_epoch,
            expires_in_sec: self.remaining_secs(now),
        }
    }
}

fn generate_request_id_16hex() -> String {
    let mut bytes = [0u8; 8];
    rand::rngs::OsRng.fill_bytes(&mut bytes);
    hex::encode(bytes)
}

fn generate_6_digit_code() -> String {
    // Uniform rejection sampling in [0, 1_000_000) backed by OS CSPRNG.
    const LIMIT: u32 = (u32::MAX / 1_000_000) * 1_000_000;
    loop {
        let mut buf = [0u8; 4];
        rand::rngs::OsRng.fill_bytes(&mut buf);
        let val = u32::from_le_bytes(buf);
        if val < LIMIT {
            return format!("{:06}", val % 1_000_000);
        }
    }
}

fn now_epoch_secs() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0)
}

fn now_epoch_millis() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as u64)
        .unwrap_or(0)
}

fn normalize_ip_string(ip: IpAddr) -> String {
    match ip {
        IpAddr::V6(v6) => {
            if let Some(v4) = v6.to_ipv4_mapped() {
                v4.to_string()
            } else {
                v6.to_string()
            }
        }
        IpAddr::V4(v4) => v4.to_string(),
    }
}

fn check_rate_limit(map: &mut HashMap<String, Vec<Instant>>, ip: &str, max_per_min: usize) -> bool {
    let now = Instant::now();
    let window = Duration::from_secs(60);
    let list = map.entry(ip.to_string()).or_default();
    list.retain(|t| now.saturating_duration_since(*t) < window);
    if list.len() >= max_per_min {
        return false;
    }
    list.push(now);
    true
}

pub struct LanDiscoveryManager {
    lan_peer_token: String,
    peers: Mutex<HashMap<String, LanPeerEntry>>,
    pair_requests: Mutex<HashMap<String, StoredLanPairRequest>>,
    req_rate_by_ip: Mutex<HashMap<String, Vec<Instant>>>,
    status_rate_by_ip: Mutex<HashMap<String, Vec<Instant>>>,
    events_tx: tokio::sync::broadcast::Sender<Value>,
}

impl LanDiscoveryManager {
    pub fn new(
        lan_peer_token: String,
        events_tx: tokio::sync::broadcast::Sender<Value>,
    ) -> Self {
        Self {
            lan_peer_token,
            peers: Mutex::new(HashMap::new()),
            pair_requests: Mutex::new(HashMap::new()),
            req_rate_by_ip: Mutex::new(HashMap::new()),
            status_rate_by_ip: Mutex::new(HashMap::new()),
            events_tx,
        }
    }

    pub fn lan_peer_token(&self) -> &str {
        &self.lan_peer_token
    }

    /// Records an incoming LAN UDP beacon and returns `true` when this peer is newly discovered
    /// or changed its LAN IPv4 address (so callers can immediately probe matching offline hosts).
    pub fn record_beacon(
        &self,
        payload: LanBeaconPayload,
        src_ip: IpAddr,
        self_device_ids: &[String],
    ) -> bool {
        if payload.magic != LAN_BEACON_MAGIC {
            return false;
        }
        let dev_id = payload.device_id.trim();
        if dev_id.is_empty() {
            return false;
        }
        if self_device_ids
            .iter()
            .any(|id| !id.is_empty() && id.eq_ignore_ascii_case(dev_id))
        {
            return false;
        }
        let lan_ip = normalize_ip_string(src_ip);
        let peer_fs_port = if payload.peer_fs_port >= 1024 {
            payload.peer_fs_port
        } else {
            PEER_FILE_AGENT_PORT
        };
        let sunshine_port = if payload.sunshine_port >= 1024 {
            payload.sunshine_port
        } else {
            47989
        };
        let device_name = {
            let trimmed = payload.device_name.trim();
            if trimmed.is_empty() {
                lan_ip.clone()
            } else {
                trimmed.to_string()
            }
        };
        let peer = LanPeer {
            device_id: dev_id.to_string(),
            device_name,
            os: payload.os.trim().to_ascii_lowercase(),
            lan_ip: lan_ip.clone(),
            peer_fs_port,
            sunshine_port,
            version: payload.version.trim().to_string(),
            last_seen_epoch: now_epoch_secs(),
        };
        if let Ok(mut map) = self.peers.lock() {
            let is_new_or_changed = match map.get(dev_id) {
                Some(prev) => prev.peer.lan_ip != lan_ip,
                None => true,
            };
            map.insert(
                dev_id.to_string(),
                LanPeerEntry {
                    peer,
                    last_seen: Instant::now(),
                },
            );
            return is_new_or_changed;
        }
        false
    }

    pub fn prune_stale_peers(&self) {
        if let Ok(mut map) = self.peers.lock() {
            map.retain(|_, e| e.last_seen.elapsed() < LAN_PEER_TTL);
        }
    }

    pub fn list_peers(&self) -> Vec<LanPeer> {
        self.prune_stale_peers();
        let mut out: Vec<LanPeer> = self
            .peers
            .lock()
            .map(|m| m.values().map(|e| e.peer.clone()).collect())
            .unwrap_or_default();
        out.sort_by(|a, b| {
            a.device_name
                .to_lowercase()
                .cmp(&b.device_name.to_lowercase())
                .then_with(|| a.lan_ip.cmp(&b.lan_ip))
        });
        out
    }

    pub fn list_pending_incoming(&self) -> Vec<IncomingLanPairRequestView> {
        let now = Instant::now();
        let mut map = self.pair_requests.lock().unwrap();
        map.retain(|_, r| r.expires_at > now);
        let mut out: Vec<IncomingLanPairRequestView> = map
            .values()
            .filter(|r| matches!(r.status, LanPairStatus::Pending))
            .map(|r| r.to_view(now))
            .collect();
        out.sort_by_key(|r| r.created_at_epoch);
        out
    }

    #[allow(clippy::too_many_arguments)]
    pub fn create_incoming_request(
        &self,
        peer_ip: &str,
        requester_device_id: &str,
        requester_name: &str,
        requester_os: &str,
        requester_cert_pem: &str,
        requester_unique_id: &str,
        host_name: &str,
        host_os: &str,
    ) -> std::result::Result<CreateLanPairResponse, LanPairError> {
        {
            let mut rl = self.req_rate_by_ip.lock().unwrap();
            if !check_rate_limit(&mut rl, peer_ip, MAX_PAIR_REQUESTS_PER_MIN) {
                return Err(LanPairError::RateLimited);
            }
        }

        let dev_id = requester_device_id.trim();
        if dev_id.is_empty() {
            return Err(LanPairError::InvalidRequest(
                "Missing requester_device_id".into(),
            ));
        }

        let req_name = {
            let t = requester_name.trim();
            if t.is_empty() {
                peer_ip.to_string()
            } else {
                t.chars().take(128).collect()
            }
        };
        let req_os: String = requester_os
            .trim()
            .to_ascii_lowercase()
            .chars()
            .take(32)
            .collect();

        let now = Instant::now();
        let created_at_epoch = now_epoch_secs();
        let request_id = generate_request_id_16hex();
        let code = generate_6_digit_code();

        let stored = StoredLanPairRequest {
            request_id: request_id.clone(),
            code: code.clone(),
            requester_device_id: dev_id.chars().take(128).collect(),
            requester_name: req_name,
            requester_os: req_os,
            requester_ip: peer_ip.to_string(),
            requester_cert_pem: requester_cert_pem.trim().to_string(),
            requester_unique_id: requester_unique_id.trim().to_string(),
            created_at_epoch,
            expires_at: now + Duration::from_secs(LAN_PAIR_REQUEST_TTL_SECS),
            status: LanPairStatus::Pending,
        };
        let view = stored.to_view(now);

        {
            let mut map = self.pair_requests.lock().unwrap();
            map.retain(|_, r| r.expires_at > now);
            if map.len() >= MAX_PENDING_PAIR_REQUESTS {
                if let Some(oldest_key) = map
                    .iter()
                    .min_by_key(|(_, r)| r.created_at_epoch)
                    .map(|(k, _)| k.clone())
                {
                    map.remove(&oldest_key);
                }
            }
            map.insert(request_id.clone(), stored);
        }

        // Emit real-time SSE event to Host UI (exposing top-level `request` and `data.request`).
        let _ = self.events_tx.send(json!({
            "type": "lan_pair_request",
            "request": view,
            "data": { "request": view },
            "ts": now_epoch_millis(),
        }));

        Ok(CreateLanPairResponse {
            ok: true,
            request_id,
            code,
            host_name: host_name.to_string(),
            host_os: host_os.to_string(),
            expires_in_sec: LAN_PAIR_REQUEST_TTL_SECS,
        })
    }

    pub fn poll_status(
        &self,
        peer_ip: &str,
        request_id: &str,
    ) -> std::result::Result<Value, LanPairError> {
        {
            let mut rl = self.status_rate_by_ip.lock().unwrap();
            if !check_rate_limit(&mut rl, peer_ip, MAX_PAIR_STATUS_POLLS_PER_MIN) {
                return Err(LanPairError::RateLimited);
            }
        }

        let rid = request_id.trim();
        if rid.is_empty() {
            return Ok(json!({ "ok": true, "status": "expired" }));
        }

        let now = Instant::now();
        let mut map = self.pair_requests.lock().unwrap();
        map.retain(|_, r| r.expires_at > now);

        let Some(entry) = map.get(rid) else {
            return Ok(json!({ "ok": true, "status": "expired" }));
        };

        match &entry.status {
            LanPairStatus::Pending => {
                let rem = entry.remaining_secs(now);
                Ok(json!({
                    "ok": true,
                    "status": "pending",
                    "expires_in_sec": rem,
                }))
            }
            LanPairStatus::Rejected => {
                map.remove(rid);
                Ok(json!({
                    "ok": true,
                    "status": "rejected",
                }))
            }
            LanPairStatus::Approved(_) => {
                // Consume atomically so credentials are returned ONLY ONCE!
                let removed = map.remove(rid).unwrap();
                if let LanPairStatus::Approved(bundle) = removed.status {
                    Ok(json!({
                        "ok": true,
                        "status": "approved",
                        "peer_token": bundle.peer_token,
                        "client_token": bundle.client_token,
                        "host_device_id": bundle.host_device_id,
                        "host_name": bundle.host_name,
                        "host_os": bundle.host_os,
                        "sunshine_port": bundle.sunshine_port,
                    }))
                } else {
                    Ok(json!({ "ok": true, "status": "expired" }))
                }
            }
        }
    }

    pub fn get_pending_request_details(&self, request_id: &str) -> Result<PendingRequesterDetails> {
        let now = Instant::now();
        let mut map = self.pair_requests.lock().unwrap();
        map.retain(|_, r| r.expires_at > now);
        let req = map
            .get(request_id.trim())
            .ok_or_else(|| anyhow!("Pairing request not found or expired"))?;
        if !matches!(req.status, LanPairStatus::Pending) {
            bail!("Pairing request has already been handled");
        }
        Ok(PendingRequesterDetails {
            request_id: req.request_id.clone(),
            requester_device_id: req.requester_device_id.clone(),
            requester_name: req.requester_name.clone(),
            requester_os: req.requester_os.clone(),
            requester_cert_pem: req.requester_cert_pem.clone(),
            requester_unique_id: req.requester_unique_id.clone(),
        })
    }

    pub fn complete_request_decision(
        &self,
        request_id: &str,
        decision: LanPairStatus,
    ) -> Result<()> {
        let now = Instant::now();
        let mut map = self.pair_requests.lock().unwrap();
        map.retain(|_, r| r.expires_at > now);
        let req = map
            .get_mut(request_id.trim())
            .ok_or_else(|| anyhow!("Pairing request expired before completion"))?;
        if !matches!(req.status, LanPairStatus::Pending) {
            bail!("Pairing request has already been handled");
        }
        req.status = decision;
        // Give requester at least 30s to pick up the approval/rejection result.
        let min_pickup = now + Duration::from_secs(30);
        if req.expires_at < min_pickup {
            req.expires_at = min_pickup;
        }
        Ok(())
    }
}

fn bind_lan_udp_socket(port: u16) -> std::io::Result<tokio::net::UdpSocket> {
    let sock = socket2::Socket::new(
        socket2::Domain::IPV4,
        socket2::Type::DGRAM,
        Some(socket2::Protocol::UDP),
    )?;
    sock.set_reuse_address(true)?;
    sock.set_broadcast(true)?;
    sock.set_nonblocking(true)?;
    let addr = SocketAddr::from(([0, 0, 0, 0], port));
    sock.bind(&socket2::SockAddr::from(addr))?;
    let std_sock: std::net::UdpSocket = sock.into();
    tokio::net::UdpSocket::from_std(std_sock)
}

/// Spawns the non-fatal background UDP LAN beacon broadcaster & listener on port `48026`.
pub fn spawn_lan_beacon_loop(state: Arc<crate::AppState>) {
    tokio::spawn(async move {
        let (sock, listen_enabled) = match bind_lan_udp_socket(LAN_DISCOVERY_PORT) {
            Ok(s) => (s, true),
            Err(_) => {
                // Non-fatal fallback: still broadcast from an ephemeral port if 48026 is busy.
                match bind_lan_udp_socket(0) {
                    Ok(s) => (s, false),
                    Err(_) => return,
                }
            }
        };

        let broadcast_target = SocketAddr::from(([255, 255, 255, 255], LAN_DISCOVERY_PORT));
        let mut tick = tokio::time::interval(Duration::from_secs(3));
        tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
        let mut recv_buf = [0u8; 4096];

        loop {
            if state.is_shutting_down() {
                break;
            }
            if listen_enabled {
                tokio::select! {
                    _ = tick.tick() => {
                        if state.is_shutting_down() {
                            break;
                        }
                        state.lan_discovery.prune_stale_peers();
                        let beacon = state.build_lan_beacon_payload();
                        if let Ok(bytes) = serde_json::to_vec(&beacon) {
                            let _ = sock.send_to(&bytes, broadcast_target).await;
                        }
                    }
                    res = sock.recv_from(&mut recv_buf) => {
                        if let Ok((n, src)) = res {
                            if let Ok(payload) = serde_json::from_slice::<LanBeaconPayload>(&recv_buf[..n]) {
                                let self_ids = state.local_self_device_ids();
                                let dev_id = payload.device_id.clone();
                                let dev_name = payload.device_name.clone();
                                let changed = state.lan_discovery.record_beacon(payload, src.ip(), &self_ids);
                                if changed {
                                    state.trigger_probe_for_lan_peer(&dev_id, &dev_name);
                                }
                            }
                        }
                    }
                }
            } else {
                tick.tick().await;
                if state.is_shutting_down() {
                    break;
                }
                state.lan_discovery.prune_stale_peers();
                let beacon = state.build_lan_beacon_payload();
                if let Ok(bytes) = serde_json::to_vec(&beacon) {
                    let _ = sock.send_to(&bytes, broadcast_target).await;
                }
            }
        }
    });
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn lan_ip_filter_allows_private_and_loopback_and_rejects_wan_and_coop() {
        assert!(is_private_lan_or_loopback_ip("127.0.0.1".parse().unwrap()));
        assert!(is_private_lan_or_loopback_ip("::1".parse().unwrap()));
        assert!(is_private_lan_or_loopback_ip("192.168.1.42".parse().unwrap()));
        assert!(is_private_lan_or_loopback_ip("10.0.0.5".parse().unwrap()));
        assert!(is_private_lan_or_loopback_ip("10.99.0.8".parse().unwrap()));
        assert!(is_private_lan_or_loopback_ip("172.16.5.9".parse().unwrap()));
        assert!(is_private_lan_or_loopback_ip("169.254.1.2".parse().unwrap()));

        // Cross-user co-op room, CGNAT, and public WAN must be rejected
        assert!(!is_private_lan_or_loopback_ip("10.100.1.2".parse().unwrap()));
        assert!(!is_private_lan_or_loopback_ip("100.64.0.1".parse().unwrap()));
        assert!(!is_private_lan_or_loopback_ip("8.8.8.8".parse().unwrap()));
        assert!(!is_private_lan_or_loopback_ip("198.51.100.1".parse().unwrap()));
    }

    #[test]
    fn beacon_records_peer_filters_self_and_generates_valid_6digit_code() {
        let (tx, _rx) = tokio::sync::broadcast::channel(16);
        let mgr = LanDiscoveryManager::new("tok-local".into(), tx);
        let self_ids = vec!["dev-self".to_string()];

        // Own beacon is ignored
        mgr.record_beacon(
            LanBeaconPayload {
                magic: LAN_BEACON_MAGIC.into(),
                device_id: "dev-self".into(),
                device_name: "MyMac".into(),
                os: "macos".into(),
                peer_fs_port: 48025,
                sunshine_port: 47989,
                version: "4.0.0".into(),
            },
            "192.168.1.10".parse().unwrap(),
            &self_ids,
        );
        assert!(mgr.list_peers().is_empty());

        // Remote beacon is recorded with UDP source IP
        mgr.record_beacon(
            LanBeaconPayload {
                magic: LAN_BEACON_MAGIC.into(),
                device_id: "dev-win".into(),
                device_name: "Workstation".into(),
                os: "windows".into(),
                peer_fs_port: 48025,
                sunshine_port: 47989,
                version: "4.0.0".into(),
            },
            "192.168.1.55".parse().unwrap(),
            &self_ids,
        );
        let peers = mgr.list_peers();
        assert_eq!(peers.len(), 1);
        assert_eq!(peers[0].lan_ip, "192.168.1.55");
        assert_eq!(peers[0].device_name, "Workstation");

        // 6-digit code format
        for _ in 0..50 {
            let c = generate_6_digit_code();
            assert_eq!(c.len(), 6);
            assert!(c.bytes().all(|b| b.is_ascii_digit()));
        }
    }
}
