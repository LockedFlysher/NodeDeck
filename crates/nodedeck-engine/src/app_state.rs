use anyhow::{anyhow, bail, Context, Result};
use nodedeck_core::platform::{current_platform_name, default_platform_paths};
use nodedeck_core::{
    delete_ssh_host, discover_lan_ips, fetch_live_peer_transports_direct, lookup_arp_mac_for_ips,
    match_peer_transport, normalize_mac_list, parse_host_conf, parse_ssh_config,
    recommended_bitrate_kbps, resolve_state_file_path, send_wol_magic_packets,
    upsert_ssh_host, write_host_conf, AccountSession,
    ControlPlaneClient, HostConfPatch, MeshPeerTransport, SshHost,
    DEFAULT_CONTROL_PLANE_URL,
};
use serde::{Deserialize, Serialize};
use std::collections::{HashMap, HashSet};
use std::fs;
use std::net::TcpStream;
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use crate::crypto::{self, ClientIdentity};
use crate::ssh_ops::{
    self, FullHostMetrics, PortForwardRule, PortForwardSupervisor, RemoteEncoderProfile,
    RemoteEncoderStatus, SshTarget,
};
use crate::sunshine;

#[cfg(target_os = "windows")]
const CREATE_NO_WINDOW: u32 = 0x0800_0000;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct HostRecord {
    pub id: String,
    pub alias: String,
    pub hostname: String,
    #[serde(default)]
    pub virtual_ip: String,
    #[serde(default)]
    pub lan_ip: String,
    #[serde(default)]
    pub lan_ips: Vec<String>,
    #[serde(default)]
    pub mac_addresses: Vec<String>,
    #[serde(default)]
    pub ssh_user: String,
    #[serde(default = "default_ssh_port")]
    pub ssh_port: u16,
    #[serde(default)]
    pub ssh_password: String,
    #[serde(default)]
    pub identity_file: String,
    #[serde(default)]
    pub proxy_jump: String,
    #[serde(default = "default_http_port")]
    pub http_port: u16,
    #[serde(default = "default_https_port")]
    pub https_port: u16,
    #[serde(default)]
    pub has_custom_port: bool,
    #[serde(default)]
    pub pinned: bool,
    #[serde(default)]
    pub source: String, // "account" | "ssh_config" | "manual"
    #[serde(default)]
    pub device_id: String,
    #[serde(default)]
    pub platform: String,
    #[serde(default = "default_res")]
    pub resolution: String, // "720p" | "1080p" | "1440p" | "4k" | "native"
    #[serde(default = "default_fps")]
    pub fps: u32,
    #[serde(default = "default_codec")]
    pub codec: String, // "auto" | "hevc" | "h264" | "av1"
    #[serde(default = "default_hwaccel")]
    pub hwaccel: String, // "auto" | "d3d11va" | "dxva2" | "cuda" | "none"
    #[serde(default = "default_true")]
    pub auto_bitrate: bool,
    #[serde(default = "default_bitrate")]
    pub custom_bitrate_kbps: u32,
    #[serde(default = "default_true")]
    pub clipboard_sync: bool,
    #[serde(default)]
    pub privacy_screen: bool,
    #[serde(default)]
    pub virtual_display: bool,
    #[serde(default = "default_true")]
    pub match_client_aspect: bool,
    #[serde(default = "default_extend_placement")]
    pub extend_placement: String, // "right" | "left" | "top" | "bottom"
    #[serde(default)]
    pub recent_vscode_paths: Vec<String>,
}

fn default_ssh_port() -> u16 { 22 }
fn default_http_port() -> u16 { 47989 }
fn default_https_port() -> u16 { 47984 }
fn default_res() -> String { "1080p".into() }
fn default_fps() -> u32 { 60 }
fn default_codec() -> String { "auto".into() }
fn default_hwaccel() -> String { "auto".into() }
fn default_true() -> bool { true }
fn default_bitrate() -> u32 { 25000 }
fn default_extend_placement() -> String { "right".into() }

fn is_unusable_remote_lan_ip(ip: &str) -> bool {
    let s = ip.trim();
    s.starts_with("127.")
        || s.starts_with("169.254.")
        || s.starts_with("198.18.")
        || s.starts_with("198.19.")
}

fn is_mesh_virtual_ip(addr: &str) -> bool {
    let s = addr.trim();
    s.starts_with("10.99.") || s.starts_with("10.100.")
}

impl HostRecord {
    pub fn primary_address(&self) -> String {
        if !self.virtual_ip.is_empty() {
            self.virtual_ip.clone()
        } else if !self.hostname.is_empty() {
            self.hostname.clone()
        } else {
            self.lan_ip.clone()
        }
    }

    pub fn candidate_addresses(&self) -> Vec<String> {
        let local_ips = discover_lan_ips("");
        let mut out = Vec::new();
        // Always prioritize EasyTier virtual_ip / hostname first (EasyTier already uses direct
        // <1ms LAN P2P when on the same LAN, and virtual_ip NEVER collides across separate home routers).
        // Fall back to ALL usable lan_ip / lan_ips (filtering out proxy TUN 198.18.0.0/15 and local collisions).
        for addr in [&self.virtual_ip, &self.hostname] {
            let s = addr.trim();
            if !s.is_empty() && !is_unusable_remote_lan_ip(s) && !out.iter().any(|x| x == s) {
                out.push(s.to_string());
            }
        }
        for lan in std::iter::once(self.lan_ip.as_str()).chain(self.lan_ips.iter().map(|s| s.as_str())) {
            let s = lan.trim();
            if !s.is_empty()
                && !is_unusable_remote_lan_ip(s)
                && !local_ips.iter().any(|lip| lip == s)
                && !out.iter().any(|x| x == s)
            {
                out.push(s.to_string());
            }
        }
        out
    }

    pub fn ssh_target(&self, resolved_host: Option<&str>) -> SshTarget {
        let host = resolved_host
            .filter(|s| !s.is_empty())
            .map(ToString::to_string)
            .unwrap_or_else(|| self.primary_address());
        SshTarget {
            host,
            port: if self.ssh_port > 0 { self.ssh_port } else { 22 },
            user: self.ssh_user.clone(),
            password: self.ssh_password.clone(),
            identity_file: self.identity_file.clone(),
            proxy_jump: self.proxy_jump.clone(),
            alias: self.alias.clone(),
        }
    }

    pub fn resolution_dims(&self) -> (u32, u32) {
        match self.resolution.as_str() {
            "720p" => (1280, 720),
            "1440p" => (2560, 1440),
            "4k" => (3840, 2160),
            "native" => crate::display_privacy::detect_primary_monitor_dims(),
            other => {
                if let Some((w_s, h_s)) = other.split_once('x').or_else(|| other.split_once('X')) {
                    if let (Ok(w), Ok(h)) = (w_s.trim().parse::<u32>(), h_s.trim().parse::<u32>()) {
                        if w >= 800 && h >= 600 {
                            return ((w.clamp(800, 3840) & !15).max(800), (h.clamp(600, 2160) & !15).max(600));
                        }
                    }
                }
                (1920, 1080)
            }
        }
    }
}

/// Normal Remote Desktop sessions must stream/mirror the Mac's primary physical
/// display directly instead of auto-spawning a virtual `NodeDeck MatchDisplay` monitor.
#[inline]
fn should_auto_match_mac_vdisplay(
    _secondary_display: bool,
    _explicit_virtual_display: bool,
    _match_client_aspect: bool,
    _remote_is_macos: bool,
) -> bool {
    false
}

/// Returns `true` when the Control Plane has a matching live device heartbeat
/// for `host` (within 180s TTL so stale offline caches never stay stuck online).
fn is_cloud_device_online(
    account: &Option<AccountSession>,
    host: &HostRecord,
    now_epoch: i64,
) -> bool {
    let Some(acct) = account.as_ref() else {
        return false;
    };
    acct.devices.iter().any(|d| {
        let id_match = !host.device_id.is_empty()
            && !d.device_id.is_empty()
            && d.device_id.eq_ignore_ascii_case(&host.device_id);
        let vip_match = !host.virtual_ip.is_empty()
            && !d.virtual_ip.is_empty()
            && d.virtual_ip == host.virtual_ip;
        if !id_match && !vip_match {
            return false;
        }
        d.online && (d.last_seen <= 0 || now_epoch.saturating_sub(d.last_seen) <= 180)
    })
}

/// Only invoke remote `virtual_display(enabled: false)` cleanup when the peer reports
/// an active virtual display; if the status probe fails (older peer), fall back to
/// cleaning up only macOS peers (to avoid unnecessary Sunshine restarts on Windows/Linux).
#[inline]
fn should_clear_stale_virtual_display(remote_active: Option<bool>, remote_is_macos: bool) -> bool {
    match remote_active {
        Some(active) => active,
        None => remote_is_macos,
    }
}

fn fit_dims_to_monitor_aspect(req_w: u32, req_h: u32, mon_w: u32, mon_h: u32) -> (u32, u32) {
    if req_w < 800 || req_h < 600 || mon_w < 800 || mon_h < 600 {
        return (req_w, req_h);
    }
    let req_aspect = req_w as f64 / req_h as f64;
    let mon_aspect = mon_w as f64 / mon_h as f64;
    if ((req_aspect - mon_aspect) / mon_aspect).abs() < 0.02 {
        return (req_w, req_h);
    }
    let mut w = (req_h as f64 * mon_aspect).round() as u32;
    let mut h = req_h;
    if w > 3840 {
        w = 3840;
        h = (3840.0 / mon_aspect).round() as u32;
    }
    if h > 2160 {
        h = 2160;
        w = (2160.0 * mon_aspect).round() as u32;
    }
    let w_aligned = ((w.clamp(800, 3840) + 8) & !15).clamp(800, 3840);
    let h_aligned = ((h.clamp(600, 2160) + 8) & !15).clamp(600, 2160);
    (w_aligned, h_aligned)
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct HostProbeSnapshot {
    pub host_id: String,
    pub online: bool,
    #[serde(default)]
    pub is_current_device: bool,
    #[serde(default)]
    pub ssh_reachable: bool,
    #[serde(default)]
    pub mesh_reachable: bool,
    #[serde(default)]
    pub ping_reachable: bool,
    #[serde(default)]
    pub file_agent_reachable: bool,
    #[serde(default)]
    pub agent_version: String,
    #[serde(default)]
    pub remote_update_supported: bool,
    pub active_address: String,
    pub route_badge: String,
    pub is_p2p: bool,
    pub latency_ms: Option<f64>,
    pub sunshine_reachable: bool,
    #[serde(default)]
    pub sunshine_busy: bool,
    pub sunshine_paired: bool,
    pub metrics: Option<FullHostMetrics>,
    pub last_checked_epoch: i64,
    pub last_error: String,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct LocalHostStatus {
    pub available: bool,
    pub binary_path: String,
    pub running: bool,
    pub conf_path: String,
    pub encoder: String,
    pub port: u16,
    pub paired_clients_count: usize,
    #[serde(default)]
    pub ssh_installed: bool,
    #[serde(default)]
    pub ssh_running: bool,
    #[serde(default)]
    pub mesh_running: bool,
    #[serde(default)]
    pub full_ready: bool,
    #[serde(default)]
    pub ssh_user: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AppSettings {
    #[serde(default = "default_lang")]
    pub language: String, // "zh" | "en"
    #[serde(default = "default_routing_mode")]
    pub mesh_routing_mode: String, // "latency" | "quality"
    #[serde(default = "default_theme")]
    pub theme: String, // "system" | "light" | "dark"
    #[serde(default)]
    pub launch_at_login: bool,
    #[serde(default)]
    pub silent_start: bool,
    #[serde(default = "default_true")]
    pub auto_start_host: bool,
    #[serde(default)]
    pub auto_lock_on_disconnect: bool,
    #[serde(default)]
    pub accepted_terms_version: String,
}

fn default_lang() -> String { "zh".into() }
fn default_routing_mode() -> String { "latency".into() }
fn default_theme() -> String { "system".into() }

impl Default for AppSettings {
    fn default() -> Self {
        Self {
            language: default_lang(),
            mesh_routing_mode: default_routing_mode(),
            theme: default_theme(),
            launch_at_login: false,
            silent_start: false,
            auto_start_host: !cfg!(any(target_os = "android", target_os = "ios")),
            auto_lock_on_disconnect: false,
            accepted_terms_version: String::new(),
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct MeshOverview {
    pub logged_in: bool,
    pub username: String,
    pub display_name: String,
    pub avatar: String,
    pub server_url: String,
    pub device_name: String,
    pub virtual_ip: String,
    pub virtual_cidr: String,
    pub seed_uri: String,
    pub routing_mode: String,
    pub daemon_running: bool,
    pub peers: Vec<MeshPeerTransport>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct StreamExitNotice {
    pub id: u64,
    pub host_alias: String,
    pub code: i32,
    pub message_zh: String,
    pub message_en: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct FullStatePayload {
    pub host_platform: String,
    pub hosts: Vec<HostRecord>,
    pub probes: HashMap<String, HostProbeSnapshot>,
    pub mesh: MeshOverview,
    pub local_host: LocalHostStatus,
    pub port_forwards: Vec<PortForwardRule>,
    pub active_forward_ids: Vec<String>,
    pub settings: AppSettings,
    pub state_dir: String,
    pub client_unique_id: String,
    pub last_stream_notice: Option<StreamExitNotice>,
    pub update: crate::updater::UpdateSnapshot,
    #[serde(default)]
    pub has_pending_deeplink: bool,
}

#[derive(Debug, Default, Clone, Copy)]
pub struct HostMissCounters {
    pub offline: u8,
    pub ssh: u8,
    pub file_agent: u8,
    pub sunshine: u8,
}

const OFFLINE_CONFIRM_THRESHOLD: u8 = 2;
const CAPABILITY_MISS_THRESHOLD: u8 = 2;

/// Non-disruptive state transition guard:
/// - Never flips an online host offline on a single transient probe miss.
/// - Returns `(resolved_snapshot, needs_confirm_reprobe)`.
/// - While online, shields `ssh_reachable`, `file_agent_reachable`, `sunshine_reachable`,
///   and cached `metrics` from 1-tick network jitter.
pub fn apply_probe_hysteresis(
    prev: Option<&HostProbeSnapshot>,
    mut candidate: HostProbeSnapshot,
    counters: &mut HostMissCounters,
) -> (HostProbeSnapshot, bool) {
    let was_online = prev.map(|p| p.online).unwrap_or(false);
    if !candidate.online {
        if was_online {
            counters.offline = counters.offline.saturating_add(1);
            if counters.offline < OFFLINE_CONFIRM_THRESHOLD {
                let mut held = prev.unwrap().clone();
                held.last_checked_epoch = candidate.last_checked_epoch;
                return (held, true);
            }
        }
        counters.ssh = 0;
        counters.file_agent = 0;
        counters.sunshine = 0;
        if candidate.metrics.is_none() {
            if let Some(p) = prev {
                candidate.metrics = p.metrics.clone();
            }
        }
        return (candidate, false);
    }

    counters.offline = 0;

    if let Some(p) = prev {
        if candidate.ssh_reachable {
            counters.ssh = 0;
        } else if p.ssh_reachable {
            counters.ssh = counters.ssh.saturating_add(1);
            if counters.ssh < CAPABILITY_MISS_THRESHOLD {
                candidate.ssh_reachable = true;
                if candidate.metrics.is_none() {
                    candidate.metrics = p.metrics.clone();
                }
            }
        }

        if candidate.file_agent_reachable {
            counters.file_agent = 0;
            if candidate.agent_version.is_empty() && !p.agent_version.is_empty() {
                candidate.agent_version = p.agent_version.clone();
                candidate.remote_update_supported = p.remote_update_supported;
            }
        } else if p.file_agent_reachable {
            counters.file_agent = counters.file_agent.saturating_add(1);
            if counters.file_agent < CAPABILITY_MISS_THRESHOLD {
                candidate.file_agent_reachable = true;
                if candidate.agent_version.is_empty() && !p.agent_version.is_empty() {
                    candidate.agent_version = p.agent_version.clone();
                    candidate.remote_update_supported = p.remote_update_supported;
                }
            }
        }

        if candidate.sunshine_reachable {
            counters.sunshine = 0;
        } else if p.sunshine_reachable {
            counters.sunshine = counters.sunshine.saturating_add(1);
            if counters.sunshine < CAPABILITY_MISS_THRESHOLD {
                candidate.sunshine_reachable = true;
                candidate.sunshine_busy = p.sunshine_busy;
                candidate.sunshine_paired = p.sunshine_paired;
            }
        }
    }

    (candidate, false)
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct LastStreamLaunchArgs {
    pub host_id: String,
    pub host_name: String,
    pub app_title: Option<String>,
    pub secondary_display: bool,
    pub placement_override: Option<String>,
}

#[derive(Debug, Clone, Default)]
pub struct StreamMonitorState {
    pub active_stream_host_id: Option<String>,
    pub active_stream_args: Option<LastStreamLaunchArgs>,
    pub last_stream_args: Option<LastStreamLaunchArgs>,
    pub last_frame_at: Option<std::time::Instant>,
    pub stall_emitted: bool,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum StreamLogSignal {
    HealthyFrame,
    StallWarning(String),
    Neutral,
}

/// Parses a single `nodedeck-stream` stdout/stderr log line to distinguish active decoded frames
/// from 0-FPS stalls or decode/network warnings.
pub fn classify_stream_log_line(line: &str) -> StreamLogSignal {
    let trimmed = line.trim();
    if trimmed.is_empty() {
        return StreamLogSignal::Neutral;
    }
    if trimmed.contains("FIRST_FRAME_DECODED") {
        return StreamLogSignal::HealthyFrame;
    }
    if let Some(pos) = trimmed.find("STATS ") {
        let rest = &trimmed[pos + 6..];
        let mut fps_val: Option<u32> = None;
        let mut frames_val: Option<u64> = None;
        for tok in rest.split_whitespace() {
            if let Some(v) = tok.strip_prefix("fps=") {
                fps_val = v.parse::<u32>().ok();
            } else if let Some(v) = tok.strip_prefix("frames=") {
                frames_val = v.parse::<u64>().ok();
            }
        }
        if fps_val.unwrap_or(0) > 0 || frames_val.unwrap_or(0) > 0 {
            return StreamLogSignal::HealthyFrame;
        }
        if fps_val == Some(0) && frames_val.unwrap_or(0) == 0 {
            return StreamLogSignal::StallWarning(
                "Stream receiving 0 FPS (network or encoder stall)".to_string(),
            );
        }
    }
    let low = trimmed.to_ascii_lowercase();
    if low.contains("stream terminated by remote/network") {
        return StreamLogSignal::StallWarning(trimmed.to_string());
    }
    if low.contains("decode stall")
        || low.contains("network stall")
        || low.contains("no video frames")
        || low.contains("video decode failed")
        || low.contains("requesting idr keyframe")
    {
        return StreamLogSignal::StallWarning(trimmed.to_string());
    }
    StreamLogSignal::Neutral
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct NativeStreamLaunchParams {
    pub address: String,
    pub app_version: String,
    pub gfe_version: String,
    pub rtsp_session_url: String,
    pub rikey_hex: String,
    pub rikey_id: u32,
    pub server_codec_mode_support: i32,
    pub width: u32,
    pub height: u32,
    pub fps: u32,
    pub bitrate_kbps: u32,
    pub enable_hevc: bool,
    pub remote_os: String,
    pub route_badge: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PreparedStreamSession {
    pub ok: bool,
    pub mode: String,
    pub host_id: String,
    pub host_name: String,
    pub host_os: String,
    pub active_ip: String,
    pub width: u32,
    pub height: u32,
    pub fps: u32,
    pub bitrate_kbps: u32,
    pub codec: String,
    pub secondary_display: bool,
    pub display_mode: String,
    pub privacy_active: bool,
    pub message: String,
    pub prompt_remember: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub native_launch: Option<NativeStreamLaunchParams>,
}

#[derive(Clone)]
pub struct ActiveStreamTeardown {
    pub session_id: u64,
    pub pid: Option<u32>,
    pub host_id: String,
    pub addr: String,
    pub https_port: u16,
    pub peer_tok: String,
    pub client_tok: String,
    pub ephemeral: bool,
    pub enabled_vd: bool,
    pub vd_mode: String,
    pub vd_placement: String,
    pub vd_width: u32,
    pub vd_height: u32,
    pub vd_fps: u32,
    pub enabled_privacy: bool,
    pub ssh_target: Option<SshTarget>,
    pub collab_room_id: Option<String>,
    pub collab_server_url: Option<String>,
    pub collab_bearer_token: Option<String>,
    pub collab_guest_token: Option<String>,
    pub cancel_flag: Arc<AtomicBool>,
    pub replaced_by_newer: Arc<AtomicBool>,
    pub teardown_done: Arc<AtomicBool>,
}

pub struct AppState {
    pub state_dir: PathBuf,
    pub identity: ClientIdentity,
    pub cp: ControlPlaneClient,
    pub hosts: Mutex<Vec<HostRecord>>,
    pub probes: Mutex<HashMap<String, HostProbeSnapshot>>,
    pub probe_misses: Mutex<HashMap<String, HostMissCounters>>,
    pub pending_confirm_reprobes: Mutex<HashSet<String>>,
    pub probing_all: AtomicBool,
    pub activating_full_host: AtomicBool,
    pub account: Mutex<Option<AccountSession>>,
    pub revoking_device_ids: Mutex<HashSet<String>>,
    pub mesh_peers: Mutex<Vec<MeshPeerTransport>>,
    pub port_forwards: Mutex<Vec<PortForwardRule>>,
    pub settings: Mutex<AppSettings>,
    pub forwards_sup: PortForwardSupervisor,
    pub mesh_daemon_pid: Mutex<Option<u32>>,
    pub active_stream_pid: Mutex<Option<u32>>,
    pub stream_session_seq: AtomicU64,
    pub active_stream_session: Mutex<Option<ActiveStreamTeardown>>,
    pub stream_monitor: Mutex<StreamMonitorState>,
    pub local_host_child: Mutex<Option<std::process::Child>>,
    pub last_stream_notice: Mutex<Option<StreamExitNotice>>,
    pub pending_window_show: AtomicBool,
    pub pending_app_quit: AtomicBool,
    pub shutting_down: AtomicBool,
    pub on_window_show: Mutex<Option<Box<dyn Fn() + Send + Sync>>>,
    pub on_app_quit: Mutex<Option<Box<dyn Fn() + Send + Sync>>>,
    pub peer_server: Mutex<Option<crate::peer_fs::PeerFileServerHandle>>,
    pub host_access: Arc<crate::host_access::HostAccessStore>,
    pub remembered_auth: Arc<crate::host_access::RememberedHostAuthStore>,
    pub transfers: Arc<crate::peer_fs::TransferManager>,
    pub lan_discovery: Arc<crate::lan_discovery::LanDiscoveryManager>,
    pub pty: Arc<crate::pty_terminal::PtyManager>,
    pub remote_mic: Arc<crate::remote_mic::RemoteMicManager>,
    pub updater: Arc<crate::updater::UpdateManager>,
    pub pending_deeplink: Mutex<Option<nodedeck_core::ParsedInviteLink>>,
    pub room_voice: crate::room_voice::RoomVoiceEngine,
    pub room_voice_audio: Arc<crate::remote_mic::RoomVoiceAudioRuntime>,
    pub cached_local_host: Mutex<Option<LocalHostStatus>>,
    pub cached_daemon_running: AtomicBool,
    pub mobile_mesh_state: Mutex<Option<(bool, Vec<MeshPeerTransport>, std::time::Instant)>>,
    pub events_tx: tokio::sync::broadcast::Sender<serde_json::Value>,
}

impl AppState {
    pub fn new() -> Result<Arc<Self>> {
        Self::new_with_state_dir(None)
    }

    pub fn new_with_state_dir(override_dir: Option<PathBuf>) -> Result<Arc<Self>> {
        let paths = default_platform_paths();
        let state_dir = override_dir.unwrap_or(paths.state_dir);
        fs::create_dir_all(&state_dir)?;
        let identity = crypto::ensure_client_identity(&state_dir)?;

        let mut settings: AppSettings = fs::read_to_string(state_dir.join("settings.json"))
            .ok()
            .and_then(|s| serde_json::from_str(&s).ok())
            .unwrap_or_default();
        // Always reflect real OS autostart registration state on boot
        settings.launch_at_login = read_os_launch_at_login();

        let mut account: Option<AccountSession> = fs::read_to_string(state_dir.join("account.json"))
            .ok()
            .or_else(|| {
                #[cfg(target_os = "linux")]
                {
                    fs::read_to_string("/etc/nodedeck/account.json").ok()
                }
                #[cfg(not(target_os = "linux"))]
                {
                    None
                }
            })
            .and_then(|s| AccountSession::parse_compat_json(&s).ok());
        // Auto-heal legacy Android/iOS sessions that previously persisted `localhost` as device_name.
        if let Some(ref mut acct) = account {
            if acct.device.device_name.trim().is_empty()
                || acct.device.device_name.eq_ignore_ascii_case("localhost")
            {
                let healed = default_device_name();
                if !healed.is_empty() && !healed.eq_ignore_ascii_case("localhost") {
                    acct.device.device_name = healed;
                }
            }
        }

        let mut hosts: Vec<HostRecord> = fs::read_to_string(state_dir.join("hosts.json"))
            .ok()
            .and_then(|s| serde_json::from_str(&s).ok())
            .unwrap_or_default();

        let port_forwards: Vec<PortForwardRule> = fs::read_to_string(state_dir.join("port_forwards.json"))
            .ok()
            .and_then(|s| serde_json::from_str(&s).ok())
            .unwrap_or_default();

        // Merge cloud-synced account devices FIRST so local ~/.ssh/config entries targeting the same
        // mesh virtual IP enrich the cloud host instead of creating duplicate ssh-* rows.
        if let Some(ref acct) = account {
            merge_account_devices(&mut hosts, acct);
        } else {
            // Never retain previous user's cloud-synced devices when signed out
            let before = hosts.len();
            hosts.retain(|h| h.source != "account");
            if hosts.len() != before {
                if let Ok(json) = serde_json::to_string_pretty(&hosts) {
                    let _ = fs::write(state_dir.join("hosts.json"), json);
                }
            }
        }
        // Merge hosts from ~/.ssh/config and legacy Linux sunshine-hosts.json
        merge_ssh_config_hosts(&mut hosts);
        merge_legacy_sunshine_hosts(&state_dir, &mut hosts);

        let host_access = Arc::new(crate::host_access::HostAccessStore::load_or_create(
            state_dir.join("host_access.json"),
        ));
        let remembered_auth = Arc::new(crate::host_access::RememberedHostAuthStore::load(
            state_dir.join("remembered_host_tokens.json"),
        ));

        let (events_tx, _) = tokio::sync::broadcast::channel(256);
        let transfers = Arc::new(crate::peer_fs::TransferManager::default());
        transfers.set_event_sender(events_tx.clone());
        let lan_peer_token = crate::lan_discovery::load_or_create_lan_peer_token(&state_dir);
        let lan_discovery = Arc::new(crate::lan_discovery::LanDiscoveryManager::new(
            lan_peer_token,
            events_tx.clone(),
        ));
        let pty = Arc::new(crate::pty_terminal::PtyManager::new());
        let remote_mic = Arc::new(crate::remote_mic::RemoteMicManager::new());

        let state = Arc::new(Self {
            state_dir,
            identity,
            cp: ControlPlaneClient::new(),
            hosts: Mutex::new(hosts),
            probes: Mutex::new(HashMap::new()),
            probe_misses: Mutex::new(HashMap::new()),
            pending_confirm_reprobes: Mutex::new(HashSet::new()),
            probing_all: AtomicBool::new(false),
            activating_full_host: AtomicBool::new(false),
            account: Mutex::new(account),
            revoking_device_ids: Mutex::new(HashSet::new()),
            mesh_peers: Mutex::new(Vec::new()),
            port_forwards: Mutex::new(port_forwards),
            settings: Mutex::new(settings),
            forwards_sup: PortForwardSupervisor::default(),
            mesh_daemon_pid: Mutex::new(None),
            active_stream_pid: Mutex::new(None),
            stream_session_seq: AtomicU64::new(0),
            active_stream_session: Mutex::new(None),
            stream_monitor: Mutex::new(StreamMonitorState::default()),
            local_host_child: Mutex::new(None),
            last_stream_notice: Mutex::new(None),
            pending_window_show: AtomicBool::new(false),
            pending_app_quit: AtomicBool::new(false),
            shutting_down: AtomicBool::new(false),
            on_window_show: Mutex::new(None),
            on_app_quit: Mutex::new(None),
            peer_server: Mutex::new(None),
            host_access,
            remembered_auth,
            transfers,
            lan_discovery,
            pty,
            remote_mic,
            updater: crate::updater::UpdateManager::new(),
            pending_deeplink: Mutex::new(None),
            room_voice: crate::room_voice::RoomVoiceEngine::default(),
            room_voice_audio: Arc::new(crate::remote_mic::RoomVoiceAudioRuntime::new()),
            cached_local_host: Mutex::new(None),
            cached_daemon_running: AtomicBool::new(false),
            mobile_mesh_state: Mutex::new(None),
            events_tx,
        });
        state.save_hosts();
        #[cfg(target_os = "windows")]
        {
            // Publish active user state_dir for the MSI-installed SYSTEM MeshDaemon task
            // so Windows users never see a UAC prompt when launching NodeDeck.
            let prog_data = Path::new(r"C:\ProgramData\NodeDeck");
            if prog_data.is_dir() {
                let _ = fs::write(
                    prog_data.join("active-state-dir.txt"),
                    state.state_dir.to_string_lossy().as_bytes(),
                );
            }
        }
        Ok(state)
    }

    pub fn emit_event(&self, event_type: &str, data: serde_json::Value) {
        let ts = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_millis() as u64)
            .unwrap_or(0);
        let _ = self.events_tx.send(serde_json::json!({
            "type": event_type,
            "data": data,
            "ts": ts,
        }));
    }

    pub fn emit_state_changed(&self) {
        self.emit_event("state_changed", serde_json::json!({ "ok": true }));
    }

    pub fn emit_stream_stall(
        &self,
        host_id: &str,
        host_name: &str,
        reason: &str,
        stall_sec: u64,
        recoverable: bool,
    ) {
        let ts = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_millis() as u64)
            .unwrap_or(0);
        let payload = serde_json::json!({
            "host_id": host_id,
            "host_name": host_name,
            "host_alias": host_name,
            "reason": reason,
            "stall_sec": stall_sec,
            "stall_ms": stall_sec.saturating_mul(1000),
            "recoverable": recoverable,
            "ts": ts,
        });
        let _ = self.events_tx.send(serde_json::json!({
            "type": "stream_stall",
            "host_id": host_id,
            "host_name": host_name,
            "host_alias": host_name,
            "reason": reason,
            "stall_sec": stall_sec,
            "stall_ms": stall_sec.saturating_mul(1000),
            "recoverable": recoverable,
            "data": payload,
            "ts": ts,
        }));
    }

    pub fn emit_stream_recovered(&self, host_id: &str, host_name: &str) {
        let ts = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_millis() as u64)
            .unwrap_or(0);
        let _ = self.events_tx.send(serde_json::json!({
            "type": "stream_recovered",
            "host_id": host_id,
            "host_name": host_name,
            "data": {
                "host_id": host_id,
                "host_name": host_name,
            },
            "ts": ts,
        }));
    }

    pub fn current_peer_auth_token(&self) -> String {
        if let Some(ref acct) = *self.account.lock().unwrap() {
            return crate::peer_fs::derive_auth_token(
                &acct.mesh.network_name,
                &acct.mesh.network_secret,
            );
        }
        String::new()
    }

    pub fn local_device_id(&self) -> String {
        if let Some(ref acct) = *self.account.lock().unwrap() {
            if !acct.device.device_id.trim().is_empty() {
                return acct.device.device_id.trim().to_string();
            }
        }
        format!("lan-{}", self.identity.unique_id)
    }

    pub fn local_self_device_ids(&self) -> Vec<String> {
        let mut ids = vec![
            format!("lan-{}", self.identity.unique_id),
            self.identity.unique_id.clone(),
        ];
        if let Some(ref acct) = *self.account.lock().unwrap() {
            if !acct.device.device_id.trim().is_empty() {
                ids.push(acct.device.device_id.trim().to_string());
            }
        }
        ids
    }

    pub fn build_lan_beacon_payload(&self) -> crate::lan_discovery::LanBeaconPayload {
        let sunshine_port = self
            .cached_local_host
            .lock()
            .ok()
            .and_then(|g| g.as_ref().map(|lh| lh.port))
            .filter(|&p| p >= 1024)
            .unwrap_or(47989);
        crate::lan_discovery::LanBeaconPayload {
            magic: crate::lan_discovery::LAN_BEACON_MAGIC.to_string(),
            device_id: self.local_device_id(),
            device_name: self.local_device_name(),
            os: current_platform_name().to_string(),
            peer_fs_port: crate::peer_fs::PEER_FILE_AGENT_PORT,
            sunshine_port,
            version: crate::lan_discovery::LAN_BEACON_VERSION.to_string(),
        }
    }

    pub fn start_peer_file_server(self: &Arc<Self>) {
        let tok = self.current_peer_auth_token();
        let host_name = self.local_device_name();
        let mut g = self.peer_server.lock().unwrap();
        if let Some(ref handle) = *g {
            handle.set_auth_token(tok);
        } else {
            let hn = host_name.clone();
            let st_quit = Arc::clone(self);
            *g = Some(crate::peer_fs::PeerFileServerHandle::start(
                tok,
                Arc::clone(&self.host_access),
                self.state_dir.clone(),
                Arc::clone(&self.lan_discovery),
                Arc::clone(&self.pty),
                Arc::clone(&self.remote_mic),
                Arc::clone(&self.updater),
                Some(Arc::new(move || {
                    st_quit.trigger_app_quit();
                })),
                Arc::new(move || hn.clone()),
            ));
        }
    }

    pub fn host_auth_keys(&self, host_id: &str, addr: &str) -> Vec<String> {
        let mut out = Vec::new();
        if !host_id.trim().is_empty() {
            out.push(host_id.trim().to_string());
        }
        if !addr.trim().is_empty() {
            out.push(addr.trim().to_string());
        }
        if let Ok(hs) = self.hosts.lock() {
            if let Some(h) = hs.iter().find(|x| x.id == host_id) {
                if !h.alias.trim().is_empty() {
                    out.push(h.alias.trim().to_string());
                }
                if !h.virtual_ip.trim().is_empty() {
                    out.push(h.virtual_ip.trim().to_string());
                }
                if !h.hostname.trim().is_empty() {
                    out.push(h.hostname.trim().to_string());
                }
                if !h.lan_ip.trim().is_empty() {
                    out.push(h.lan_ip.trim().to_string());
                }
                if !h.device_id.trim().is_empty() {
                    out.push(h.device_id.trim().to_string());
                }
            }
        }
        out
    }

    pub fn client_token_for_host(&self, host_id: &str, addr: &str) -> String {
        let keys = self.host_auth_keys(host_id, addr);
        let refs: Vec<&str> = keys.iter().map(|s| s.as_str()).collect();
        self.remembered_auth.token_for_keys(&refs).unwrap_or_default()
    }

    /// Resolves the `X-NodeDeck-Mesh-Auth` / LAN `peer_token` to present to `host_id`:
    /// prefers any LAN-paired per-host `peer_token` stored in `RememberedHostAuthStore`,
    /// falling back to the signed-in cloud account's mesh auth token.
    pub fn peer_auth_token_for_host(&self, host_id: &str, addr: &str) -> String {
        let keys = self.host_auth_keys(host_id, addr);
        let prefixed: Vec<String> = keys.iter().map(|k| format!("peer_token:{k}")).collect();
        let refs: Vec<&str> = prefixed.iter().map(|s| s.as_str()).collect();
        if let Some(lan_tok) = self.remembered_auth.token_for_keys(&refs) {
            if !lan_tok.is_empty() {
                return lan_tok;
            }
        }
        self.current_peer_auth_token()
    }

    pub fn save_lan_host_tokens(
        &self,
        host_id: &str,
        lan_ip: &str,
        host_name: &str,
        host_device_id: &str,
        peer_token: &str,
        client_token: &str,
    ) {
        let mut keys = self.host_auth_keys(host_id, lan_ip);
        for extra in [host_name, host_device_id] {
            let t = extra.trim();
            if !t.is_empty() && !keys.iter().any(|k| k.eq_ignore_ascii_case(t)) {
                keys.push(t.to_string());
            }
        }
        let refs: Vec<&str> = keys.iter().map(|s| s.as_str()).collect();
        if !client_token.trim().is_empty() {
            self.remembered_auth.save_remembered(client_token, &refs);
        }
        if !peer_token.trim().is_empty() {
            let prefixed: Vec<String> = keys.iter().map(|k| format!("peer_token:{k}")).collect();
            let pref_refs: Vec<&str> = prefixed.iter().map(|s| s.as_str()).collect();
            self.remembered_auth.save_remembered(peer_token, &pref_refs);
        }
    }

    pub fn upsert_lan_paired_host(
        &self,
        lan_ip: &str,
        host_device_id: &str,
        host_name: &str,
        host_os: &str,
        sunshine_port: u16,
    ) -> HostRecord {
        let clean_ip = lan_ip.trim().to_string();
        let clean_dev = host_device_id.trim().to_string();
        let alias = {
            let t = host_name.trim();
            if t.is_empty() {
                clean_ip.clone()
            } else {
                t.to_string()
            }
        };
        let http_port = if sunshine_port >= 1024 { sunshine_port } else { 47989 };
        let https_port = http_port.saturating_sub(5).max(1);
        let platform = host_os.trim().to_ascii_lowercase();

        let existing = {
            let hs = self.hosts.lock().unwrap();
            hs.iter()
                .find(|h| {
                    (!clean_dev.is_empty() && h.device_id == clean_dev)
                        || (h.source == "lan"
                            && (!clean_ip.is_empty()
                                && (h.lan_ip == clean_ip || h.hostname == clean_ip)))
                })
                .cloned()
        };

        let rec = if let Some(mut ex) = existing {
            ex.alias = alias;
            ex.hostname = clean_ip.clone();
            ex.lan_ip = clean_ip.clone();
            if !ex.lan_ips.iter().any(|x| x == &clean_ip) && !clean_ip.is_empty() {
                ex.lan_ips.push(clean_ip.clone());
            }
            if !clean_dev.is_empty() {
                ex.device_id = clean_dev;
            }
            if !platform.is_empty() {
                ex.platform = platform;
            }
            ex.http_port = http_port;
            ex.https_port = https_port;
            ex.has_custom_port = http_port != 47989;
            if ex.source.is_empty() {
                ex.source = "lan".to_string();
            }
            ex
        } else {
            let id_seed = if !clean_dev.is_empty() {
                clean_dev
                    .chars()
                    .filter(|c| c.is_ascii_alphanumeric() || *c == '-' || *c == '_')
                    .take(36)
                    .collect::<String>()
            } else {
                clean_ip.replace(['.', ':'], "-")
            };
            let id = if id_seed.starts_with("lan-") {
                id_seed
            } else {
                format!("lan-{id_seed}")
            };
            HostRecord {
                id,
                alias,
                hostname: clean_ip.clone(),
                virtual_ip: String::new(),
                lan_ip: clean_ip.clone(),
                lan_ips: if clean_ip.is_empty() { Vec::new() } else { vec![clean_ip] },
                mac_addresses: Vec::new(),
                ssh_user: String::new(),
                ssh_port: 22,
                ssh_password: String::new(),
                identity_file: String::new(),
                proxy_jump: String::new(),
                http_port,
                https_port,
                has_custom_port: http_port != 47989,
                pinned: false,
                source: "lan".to_string(),
                device_id: clean_dev,
                platform,
                resolution: default_res(),
                fps: default_fps(),
                codec: default_codec(),
                hwaccel: default_hwaccel(),
                auto_bitrate: true,
                custom_bitrate_kbps: default_bitrate(),
                clipboard_sync: true,
                privacy_screen: false,
                virtual_display: false,
                match_client_aspect: true,
                extend_placement: default_extend_placement(),
                recent_vscode_paths: Vec::new(),
            }
        };

        self.upsert_host_record(rec, false)
    }

    pub async fn respond_lan_pair_request(&self, request_id: &str, approve: bool) -> Result<bool> {
        if !approve {
            self.lan_discovery
                .complete_request_decision(request_id, crate::lan_discovery::LanPairStatus::Rejected)?;
            self.emit_state_changed();
            return Ok(false);
        }

        let details = self.lan_discovery.get_pending_request_details(request_id)?;
        let client_token = self.host_access.issue_client_token(
            &details.requester_device_id,
            &details.requester_name,
            &details.requester_cert_pem,
            true,
        );
        let peer_token = self.lan_discovery.lan_peer_token().to_string();

        let mut sunshine_paired = false;
        if !details.requester_cert_pem.trim().is_empty()
            && !details.requester_unique_id.trim().is_empty()
        {
            let state_dir = self.state_dir.clone();
            let req_uid = details.requester_unique_id.clone();
            let req_name = details.requester_name.clone();
            let req_pem = details.requester_cert_pem.clone();
            sunshine_paired = tokio::task::spawn_blocking(move || {
                let state_file = crate::peer_fs::default_sunshine_state_path(&state_dir);
                let cert = nodedeck_core::ControlPlaneClientCert {
                    device_id: req_uid.clone(),
                    device_name: req_name,
                    unique_id: req_uid,
                    cert_pem: req_pem,
                };
                match nodedeck_core::sunshine::sync_client_certs_to_state(&state_file, &[cert]) {
                    Ok(changed) => {
                        if changed {
                            crate::peer_fs::reload_local_sunshine_if_idle(&state_dir);
                        }
                        true
                    }
                    Err(_) => false,
                }
            })
            .await
            .unwrap_or(false);
        }

        let lh_port = self
            .cached_local_host
            .lock()
            .ok()
            .and_then(|g| g.as_ref().map(|lh| lh.port))
            .filter(|&p| p >= 1024)
            .unwrap_or_else(|| {
                let p = self.inspect_local_host().port;
                if p >= 1024 { p } else { 47989 }
            });

        let bundle = crate::lan_discovery::ApprovedLanPairBundle {
            peer_token,
            client_token,
            host_device_id: self.local_device_id(),
            host_name: self.local_device_name(),
            host_os: current_platform_name().to_string(),
            sunshine_port: lh_port,
        };
        self.lan_discovery.complete_request_decision(
            request_id,
            crate::lan_discovery::LanPairStatus::Approved(bundle),
        )?;
        self.emit_state_changed();
        Ok(sunshine_paired)
    }

    pub fn refresh_peer_file_server_auth(&self) {
        let tok = self.current_peer_auth_token();
        if let Some(ref handle) = *self.peer_server.lock().unwrap() {
            handle.set_auth_token(tok);
        }
    }

    pub fn resolved_peer_address(&self, host_id: &str) -> Option<String> {
        if let Some(p) = self.probes.lock().unwrap().get(host_id) {
            if !p.active_address.trim().is_empty() {
                return Some(p.active_address.clone());
            }
        }
        let hs = self.hosts.lock().unwrap();
        let h = hs.iter().find(|x| x.id == host_id)?;
        if !h.virtual_ip.trim().is_empty() {
            return Some(h.virtual_ip.clone());
        }
        if !h.hostname.trim().is_empty() {
            return Some(h.hostname.clone());
        }
        if !h.lan_ip.trim().is_empty() {
            return Some(h.lan_ip.clone());
        }
        None
    }

    #[allow(dead_code)]
    pub fn set_window_callbacks(
        &self,
        on_show: Box<dyn Fn() + Send + Sync>,
        on_quit: Box<dyn Fn() + Send + Sync>,
    ) {
        *self.on_window_show.lock().unwrap() = Some(on_show);
        *self.on_app_quit.lock().unwrap() = Some(on_quit);
    }

    pub fn trigger_window_show(&self) {
        self.pending_window_show.store(true, Ordering::SeqCst);
        self.emit_event("window_show", serde_json::json!({ "show": true }));
        if let Some(ref cb) = *self.on_window_show.lock().unwrap() {
            cb();
        }
    }

    pub fn take_window_show(&self) -> bool {
        self.pending_window_show.swap(false, Ordering::SeqCst)
    }

    pub fn trigger_app_quit(&self) {
        self.pending_app_quit.store(true, Ordering::SeqCst);
        self.emit_event("app_quit", serde_json::json!({ "quit": true }));
        if let Some(ref cb) = *self.on_app_quit.lock().unwrap() {
            cb();
        }
    }

    pub fn is_app_quit(&self) -> bool {
        self.pending_app_quit.load(Ordering::SeqCst)
    }

    pub fn apply_startup_settings(
        &self,
        launch_at_login: Option<bool>,
        silent_start: Option<bool>,
    ) -> Result<()> {
        let (target_launch, target_silent, need_os_sync) = {
            let mut s = self.settings.lock().unwrap();
            let mut sync = false;
            if let Some(v) = silent_start {
                if s.silent_start != v {
                    s.silent_start = v;
                    if s.launch_at_login {
                        sync = true;
                    }
                }
            }
            if let Some(v) = launch_at_login {
                s.launch_at_login = v;
                sync = true;
            }
            (s.launch_at_login, s.silent_start, sync)
        };

        if need_os_sync {
            let actual = apply_os_launch_at_login(target_launch, target_silent)?;
            self.settings.lock().unwrap().launch_at_login = actual;
        }
        self.save_settings();
        Ok(())
    }

    pub fn save_hosts(&self) {
        let hosts = self.hosts.lock().unwrap().clone();
        if let Ok(json) = serde_json::to_string_pretty(&hosts) {
            let _ = fs::write(self.state_dir.join("hosts.json"), json);
        }
    }

    pub fn save_settings(&self) {
        let settings = self.settings.lock().unwrap().clone();
        if let Ok(json) = serde_json::to_string_pretty(&settings) {
            let _ = fs::write(self.state_dir.join("settings.json"), json);
        }
        let pref = serde_json::json!({ "routing_mode": settings.mesh_routing_mode });
        let _ = fs::write(
            self.state_dir.join("mesh_prefs.json"),
            serde_json::to_string_pretty(&pref).unwrap_or_default(),
        );
    }

    pub fn save_port_forwards(&self) {
        let rules = self.port_forwards.lock().unwrap().clone();
        if let Ok(json) = serde_json::to_string_pretty(&rules) {
            let _ = fs::write(self.state_dir.join("port_forwards.json"), json);
        }
    }

    pub fn save_account(&self) {
        let acct = self.account.lock().unwrap().clone();
        let path = self.state_dir.join("account.json");
        if let Some(a) = acct {
            if let Ok(json) = serde_json::to_string_pretty(&a) {
                let _ = nodedeck_core::platform::secure_write_file(&path, json.as_bytes());
            }
        } else {
            let _ = fs::remove_file(path);
        }
    }

    /// Refreshes cached `daemon_running` and `LocalHostStatus` off the Tokio async worker pool
    /// (called from background `spawn_blocking` and after explicit local-host start/stop/config mutations).
    pub fn refresh_local_status_cache(&self) -> Option<LocalHostStatus> {
        if self.is_shutting_down() {
            return None;
        }
        let has_peers = !self.mesh_peers.lock().unwrap().is_empty();
        let daemon_running = if has_peers {
            true
        } else {
            self.is_mesh_daemon_running()
        };
        self.cached_daemon_running.store(daemon_running, Ordering::Relaxed);
        let lh = self.inspect_local_host_with_mesh(daemon_running);
        *self.cached_local_host.lock().unwrap() = Some(lh.clone());
        Some(lh)
    }

    /// Pure in-memory state snapshot (< 0.2ms, ZERO subprocess spawns, ZERO blocking TCP connects, ZERO disk reads).
    pub fn snapshot(&self) -> FullStatePayload {
        let hosts = self.hosts.lock().unwrap().clone();
        let probes = self.probes.lock().unwrap().clone();
        let acct = self.account.lock().unwrap().clone();
        let peers = self.mesh_peers.lock().unwrap().clone();
        let port_forwards = self.port_forwards.lock().unwrap().clone();
        let active_forward_ids = self.forwards_sup.active_ids();
        let settings = self.settings.lock().unwrap().clone();
        let daemon_running = !peers.is_empty() || self.cached_daemon_running.load(Ordering::Relaxed);
        let local_host = self
            .cached_local_host
            .lock()
            .unwrap()
            .clone()
            .unwrap_or_else(|| LocalHostStatus {
                port: 47989,
                encoder: "auto".to_string(),
                mesh_running: daemon_running,
                ..LocalHostStatus::default()
            });
        let has_pending_deeplink = self.pending_deeplink.lock().unwrap().is_some();

        let mesh = if let Some(a) = acct {
            MeshOverview {
                logged_in: !a.token.is_empty(),
                username: a.user.username,
                display_name: a.user.display_name,
                avatar: a.user.avatar,
                server_url: a.server_url,
                device_name: a.device.device_name,
                virtual_ip: a.device.virtual_ip,
                virtual_cidr: a.device.virtual_cidr,
                seed_uri: a.mesh.seed_uri,
                routing_mode: settings.mesh_routing_mode.clone(),
                daemon_running,
                peers,
            }
        } else {
            MeshOverview {
                logged_in: false,
                username: String::new(),
                display_name: String::new(),
                avatar: String::new(),
                server_url: DEFAULT_CONTROL_PLANE_URL.to_string(),
                device_name: default_device_name(),
                virtual_ip: String::new(),
                virtual_cidr: String::new(),
                seed_uri: String::new(),
                routing_mode: settings.mesh_routing_mode.clone(),
                daemon_running,
                peers,
            }
        };

        FullStatePayload {
            host_platform: current_platform_name().to_string(),
            hosts,
            probes,
            mesh,
            local_host,
            port_forwards,
            active_forward_ids,
            settings,
            state_dir: self.state_dir.to_string_lossy().into_owned(),
            client_unique_id: self.identity.unique_id.clone(),
            last_stream_notice: self.last_stream_notice.lock().unwrap().clone(),
            update: self.updater.snapshot(),
            has_pending_deeplink,
        }
    }

    // ---- Mesh Daemon Supervision ----

    pub fn ensure_mesh_daemon_running(&self) {
        #[cfg(any(target_os = "android", target_os = "ios"))]
        {
            return;
        }
        #[cfg(not(any(target_os = "android", target_os = "ios")))]
        {
        let logged_in = self
            .account
            .lock()
            .unwrap()
            .as_ref()
            .map(|a| !a.token.is_empty())
            .unwrap_or(false);
        let has_guest_room = self.load_guest_room().is_some();
        if !logged_in && !has_guest_room {
            self.stop_mesh_daemon();
            return;
        }
        if self.is_mesh_daemon_running() {
            return;
        }

        #[cfg(target_os = "linux")]
        {
            if std::process::Command::new("systemctl")
                .args(["--user", "enable", "--now", "nodedeck-mesh.service"])
                .stdin(Stdio::null())
                .stdout(Stdio::null())
                .stderr(Stdio::null())
                .status()
                .map(|s| s.success())
                .unwrap_or(false)
            {
                return;
            }
        }

        let Some(bin) = resolve_mesh_daemon_exe() else {
            return;
        };

        #[cfg(target_os = "windows")]
        {
            let prog_data = Path::new(r"C:\ProgramData\NodeDeck");
            if prog_data.is_dir() {
                let _ = fs::write(
                    prog_data.join("active-state-dir.txt"),
                    self.state_dir.to_string_lossy().as_bytes(),
                );
            }
            if !is_process_elevated() {
                // Request UAC elevation once for background mesh daemon so Wintun virtual NIC can be created.
                let state_arg = self.state_dir.to_string_lossy();
                let params = format!("--state-dir \"{}\" daemon", state_arg.replace('"', "\\\""));
                let work_dir = bin.parent().unwrap_or(Path::new("."));
                if launch_elevated_hidden(&bin, &params, work_dir) {
                    *self.mesh_daemon_pid.lock().unwrap() = Some(u32::MAX);
                }
                return;
            }
        }

        let mut cmd = std::process::Command::new(&bin);
        cmd.args(["--state-dir"])
            .arg(&self.state_dir)
            .arg("daemon")
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null());
        #[cfg(target_os = "windows")]
        {
            use std::os::windows::process::CommandExt;
            cmd.creation_flags(CREATE_NO_WINDOW);
        }
        if let Ok(child) = cmd.spawn() {
            *self.mesh_daemon_pid.lock().unwrap() = Some(child.id());
        }
        }
    }

    fn read_mesh_daemon_pid_file(&self) -> Option<u32> {
        #[allow(unused_mut)]
        let mut candidates = vec![self.state_dir.join("mesh-daemon.pid")];
        #[cfg(target_os = "windows")]
        {
            candidates.push(PathBuf::from(r"C:\ProgramData\NodeDeck\mesh-daemon.pid"));
        }
        for path in candidates {
            if let Ok(raw) = fs::read_to_string(&path) {
                if let Ok(pid) = raw.trim().parse::<u32>() {
                    if pid > 0 && pid != std::process::id() {
                        return Some(pid);
                    }
                }
            }
        }
        None
    }

    /// Called by Android/iOS native Mesh VPN service (polling `EasyTierJNI.collectNetworkInfos`)
    /// so `nodedeck-engine` reflects live mobile tunnel state & peer transports without TCP RPC.
    /// Returns `true` when tunnel just came online or the discovered peer IP set changed.
    pub fn update_mobile_mesh_status(&self, running: bool, peers: Vec<MeshPeerTransport>) -> bool {
        let prev_running = self.cached_daemon_running.load(Ordering::Relaxed);
        let prev_ips: HashSet<String> = self
            .mesh_peers
            .lock()
            .unwrap()
            .iter()
            .map(|p| p.ipv4.clone())
            .collect();
        let next_ips: HashSet<String> = peers.iter().map(|p| p.ipv4.clone()).collect();
        let peers_changed = prev_ips != next_ips;

        *self.mobile_mesh_state.lock().unwrap() = Some((running, peers.clone(), std::time::Instant::now()));
        *self.mesh_peers.lock().unwrap() = if running { peers } else { Vec::new() };
        self.cached_daemon_running.store(running, Ordering::Relaxed);
        if let Ok(mut lh_guard) = self.cached_local_host.lock() {
            if let Some(ref mut lh) = *lh_guard {
                lh.mesh_running = running;
            }
        }
        self.emit_state_changed();
        (running && !prev_running) || (running && peers_changed && !next_ips.is_empty())
    }

    pub fn is_mesh_daemon_running(&self) -> bool {
        if let Some((running, _, ts)) = self.mobile_mesh_state.lock().unwrap().as_ref() {
            if ts.elapsed() < std::time::Duration::from_secs(20) {
                return *running;
            }
        }
        // Direct loopback TCP RPC to easytier-core (127.0.0.1:15888) — zero easytier-cli process spawn.
        if !fetch_live_peer_transports_direct(None).is_empty() {
            return true;
        }
        #[cfg(target_os = "linux")]
        {
            for args in [
                &["--user", "is-active", "--quiet", "nodedeck-mesh.service"][..],
                &["is-active", "--quiet", "nodedeck-mesh.service"][..],
            ] {
                if std::process::Command::new("systemctl")
                    .args(args)
                    .stdin(Stdio::null())
                    .stdout(Stdio::null())
                    .stderr(Stdio::null())
                    .status()
                    .map(|s| s.success())
                    .unwrap_or(false)
                {
                    return true;
                }
            }
        }
        let pid_from_file = self.read_mesh_daemon_pid_file();
        let tracked_pid = *self.mesh_daemon_pid.lock().unwrap();
        let candidate_pid = pid_from_file.or_else(|| tracked_pid.filter(|&p| p != u32::MAX && p != std::process::id()));
        #[allow(unused_variables)]
        if let Some(pid) = candidate_pid {
            #[cfg(target_os = "linux")]
            {
                if Path::new(&format!("/proc/{pid}")).exists() {
                    return true;
                }
            }
            #[cfg(target_os = "macos")]
            {
                if std::process::Command::new("/bin/kill")
                    .args(["-0", &pid.to_string()])
                    .stdin(Stdio::null())
                    .stdout(Stdio::null())
                    .stderr(Stdio::null())
                    .status()
                    .map(|s| s.success())
                    .unwrap_or(false)
                {
                    return true;
                }
            }
            #[cfg(target_os = "windows")]
            {
                use std::os::windows::process::CommandExt;
                let filter = format!("PID eq {pid}");
                if let Ok(out) = std::process::Command::new("tasklist")
                    .args(["/FI", &filter, "/NH"])
                    .creation_flags(CREATE_NO_WINDOW)
                    .stdin(Stdio::null())
                    .output()
                {
                    let s = String::from_utf8_lossy(&out.stdout);
                    if s.contains(&pid.to_string()) {
                        return true;
                    }
                }
            }
        }
        #[cfg(target_os = "windows")]
        {
            use std::os::windows::process::CommandExt;
            for img in ["easytier-core.exe", "nodedeck-mesh-daemon.exe"] {
                let filter = format!("IMAGENAME eq {img}");
                if let Ok(out) = std::process::Command::new("tasklist")
                    .args(["/FI", &filter, "/NH"])
                    .creation_flags(CREATE_NO_WINDOW)
                    .stdin(Stdio::null())
                    .output()
                {
                    let s = String::from_utf8_lossy(&out.stdout).to_ascii_lowercase();
                    if s.contains(&img.to_ascii_lowercase()) {
                        return true;
                    }
                }
            }
        }
        false
    }

    pub fn stop_mesh_daemon(&self) {
        let tracked_pid = self.mesh_daemon_pid.lock().unwrap().take();
        let pid_from_file = self.read_mesh_daemon_pid_file();
        let self_pid = std::process::id();
        #[cfg(target_os = "windows")]
        {
            use std::os::windows::process::CommandExt;
            for pid in [tracked_pid, pid_from_file].into_iter().flatten() {
                if pid != u32::MAX && pid != self_pid {
                    let _ = std::process::Command::new("taskkill")
                        .args(["/F", "/T", "/PID", &pid.to_string()])
                        .creation_flags(CREATE_NO_WINDOW)
                        .stdin(Stdio::null())
                        .stdout(Stdio::null())
                        .stderr(Stdio::null())
                        .status();
                }
            }
            // Clean up easytier-core.exe and any legacy standalone nodedeck-mesh-daemon.exe
            // (never kill nodedeck-engine.exe by image name, since this process IS nodedeck-engine.exe).
            let _ = std::process::Command::new("taskkill")
                .args(["/F", "/IM", "nodedeck-mesh-daemon.exe", "/IM", "easytier-core.exe"])
                .creation_flags(CREATE_NO_WINDOW)
                .stdin(Stdio::null())
                .stdout(Stdio::null())
                .stderr(Stdio::null())
                .status();
            let _ = fs::remove_file(self.state_dir.join("mesh-daemon.pid"));
        }
        #[cfg(not(target_os = "windows"))]
        {
            for pid in [tracked_pid, pid_from_file].into_iter().flatten() {
                if pid != self_pid {
                    let _ = std::process::Command::new("kill")
                        .args(["-TERM", &pid.to_string()])
                        .stdin(Stdio::null())
                        .stdout(Stdio::null())
                        .stderr(Stdio::null())
                        .status();
                }
            }
            #[cfg(target_os = "linux")]
            {
                let _ = std::process::Command::new("systemctl")
                    .args(["--user", "stop", "nodedeck-mesh.service"])
                    .stdin(Stdio::null())
                    .stdout(Stdio::null())
                    .stderr(Stdio::null())
                    .status();
            }
            let _ = fs::remove_file(self.state_dir.join("mesh-daemon.pid"));
        }
    }

    pub fn refresh_mesh_peers(&self) {
        if self.is_shutting_down() {
            return;
        }
        if let Some((running, peers, ts)) = self.mobile_mesh_state.lock().unwrap().as_ref() {
            if ts.elapsed() < std::time::Duration::from_secs(20) {
                *self.mesh_peers.lock().unwrap() = if *running { peers.clone() } else { Vec::new() };
                self.cached_daemon_running.store(*running, Ordering::Relaxed);
                return;
            }
        }
        let peers = fetch_live_peer_transports_direct(None);
        *self.mesh_peers.lock().unwrap() = peers;
    }

    /// Trigger an immediate background probe for any currently offline host matching a freshly
    /// discovered LAN UDP beacon (so same-Wi-Fi hosts flip online within ~1s even without VPN).
    pub fn trigger_probe_for_lan_peer(self: &Arc<Self>, dev_id: &str, dev_name: &str) {
        let dev_id_clean = dev_id.trim();
        let dev_name_clean = dev_name.trim();
        if dev_id_clean.is_empty() && dev_name_clean.is_empty() {
            return;
        }
        let matching_ids: Vec<String> = {
            let hs = self.hosts.lock().unwrap();
            let probes = self.probes.lock().unwrap();
            hs.iter()
                .filter(|h| {
                    let id_hit = !dev_id_clean.is_empty()
                        && !h.device_id.is_empty()
                        && h.device_id.eq_ignore_ascii_case(dev_id_clean);
                    let name_hit = !dev_name_clean.is_empty()
                        && !h.alias.is_empty()
                        && h.alias.eq_ignore_ascii_case(dev_name_clean);
                    if !(id_hit || name_hit) {
                        return false;
                    }
                    let already_online = probes.get(&h.id).map(|p| p.online).unwrap_or(false);
                    !already_online
                })
                .map(|h| h.id.clone())
                .collect()
        };
        for hid in matching_ids {
            let st = Arc::clone(self);
            tokio::spawn(async move {
                let _ = st.probe_host(&hid).await;
            });
        }
    }

    pub fn is_shutting_down(&self) -> bool {
        self.shutting_down.load(Ordering::SeqCst)
    }

    pub fn mark_shutting_down(&self) {
        self.shutting_down.store(true, Ordering::SeqCst);
    }

    // ---- Account & Control Plane ----

    pub async fn account_auth(
        &self,
        is_register: bool,
        server_url: &str,
        username: &str,
        password: &str,
        invite_code: &str,
        device_name: &str,
    ) -> Result<()> {
        let server = if server_url.trim().is_empty() {
            DEFAULT_CONTROL_PLANE_URL
        } else {
            server_url.trim()
        };
        let dname = if device_name.trim().is_empty() {
            default_device_name()
        } else {
            device_name.trim().to_string()
        };
        let dev_id = get_or_create_device_id(&self.state_dir, &dname);
        let ssh_user = std::env::var("USERNAME")
            .or_else(|_| std::env::var("USER"))
            .unwrap_or_else(|_| "user".to_string());
        let lan_ips = discover_lan_ips("");

        let device_role = if matches!(current_platform_name(), "android" | "ios") {
            "client"
        } else {
            "both"
        };
        let resp = if is_register {
            self.cp
                .register(
                    server,
                    username,
                    password,
                    invite_code,
                    &dev_id,
                    &dname,
                    current_platform_name(),
                    device_role,
                    &ssh_user,
                    &lan_ips,
                )
                .await?
        } else {
            self.cp
                .login(
                    server,
                    username,
                    password,
                    &dev_id,
                    &dname,
                    current_platform_name(),
                    device_role,
                    &ssh_user,
                    &lan_ips,
                )
                .await?
        };

        let prev_acct = self.account.lock().unwrap().clone();
        let sess = AccountSession::from_response(server, "", &ssh_user, resp);
        // Register local Moonlight cert with Control Plane for seamless cross-device pairing
        let _ = self
            .cp
            .register_client_cert(
                &sess.server_url,
                &sess.token,
                &sess.device.device_name,
                &self.identity.unique_id,
                &self.identity.cert_pem,
            )
            .await;

        // If switching accounts (or replacing a prior session), revoke old token, stop old mesh,
        // and scrub all previous user's cloud devices, probes, and remembered host tokens.
        let switching_user = match prev_acct.as_ref() {
            Some(prev) => !prev.user.username.eq_ignore_ascii_case(&sess.user.username) || prev.token != sess.token,
            None => true,
        };
        if let Some(prev) = prev_acct {
            if !prev.token.is_empty() && prev.token != sess.token {
                let _ = self.cp.logout(&prev.server_url, &prev.token).await;
            }
            if !prev.user.username.eq_ignore_ascii_case(&sess.user.username) {
                self.remembered_auth.clear_all();
            }
        }
        if switching_user {
            self.stop_mesh_daemon();
            *self.mesh_peers.lock().unwrap() = Vec::new();
            self.probes.lock().unwrap().clear();
            self.probe_misses.lock().unwrap().clear();
            self.pending_confirm_reprobes.lock().unwrap().clear();
        }

        {
            let mut h = self.hosts.lock().unwrap();
            // Purge ALL previous cloud-synced hosts before merging the newly signed-in user's devices
            h.retain(|rec| rec.source != "account");
            for rec in h.iter_mut() {
                rec.device_id.clear();
            }
            merge_account_devices(&mut h, &sess);
        }
        *self.account.lock().unwrap() = Some(sess.clone());
        self.save_account();
        self.save_hosts();
        self.refresh_peer_file_server_auth();
        self.ensure_mesh_daemon_running();
        if self.settings.lock().unwrap().auto_start_host && !self.inspect_local_host().running {
            let _ = self.start_local_host(false);
        }
        Ok(())
    }

    /// Seeds/clears `Cloud`-only online probe snapshots from fresh Control Plane
    /// heartbeats so devices without an active EasyTier VPN (e.g. unsigned iPadOS)
    /// still display online status accurately without clobbering direct P2P probes.
    fn sync_cloud_online_probes(&self, acct: &AccountSession) {
        let now_epoch = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_secs() as i64)
            .unwrap_or(0);
        let mesh_running = self.cached_daemon_running.load(Ordering::Relaxed);
        let hosts = self.hosts.lock().unwrap().clone();
        let acct_opt = Some(acct.clone());
        let mut changed = false;
        {
            let mut probes = self.probes.lock().unwrap();
            for h in &hosts {
                if self.is_self_host(h) {
                    continue;
                }
                let matches_cloud = acct.devices.iter().any(|d| {
                    (!h.device_id.is_empty()
                        && !d.device_id.is_empty()
                        && d.device_id.eq_ignore_ascii_case(&h.device_id))
                        || (!h.virtual_ip.is_empty()
                            && !d.virtual_ip.is_empty()
                            && d.virtual_ip == h.virtual_ip)
                });
                if !matches_cloud {
                    continue;
                }
                let cloud_online = is_cloud_device_online(&acct_opt, h, now_epoch);
                match probes.get(&h.id) {
                    None if cloud_online => {
                        probes.insert(
                            h.id.clone(),
                            HostProbeSnapshot {
                                host_id: h.id.clone(),
                                online: true,
                                is_current_device: false,
                                ssh_reachable: false,
                                mesh_reachable: false,
                                ping_reachable: false,
                                file_agent_reachable: false,
                                agent_version: String::new(),
                                remote_update_supported: false,
                                active_address: h.primary_address(),
                                route_badge: "Cloud".to_string(),
                                is_p2p: false,
                                latency_ms: None,
                                sunshine_reachable: false,
                                sunshine_busy: false,
                                sunshine_paired: false,
                                metrics: None,
                                last_checked_epoch: now_epoch,
                                last_error: if !mesh_running {
                                    "云端在线（当前设备未接入虚拟组网 VPN，仅显示在线状态）".to_string()
                                } else {
                                    String::new()
                                },
                            },
                        );
                        changed = true;
                    }
                    Some(prev) if cloud_online && !prev.online => {
                        let mut next = prev.clone();
                        next.online = true;
                        next.route_badge = "Cloud".to_string();
                        next.is_p2p = false;
                        next.latency_ms = None;
                        next.last_checked_epoch = now_epoch;
                        next.last_error = if !mesh_running {
                            "云端在线（当前设备未接入虚拟组网 VPN，仅显示在线状态）".to_string()
                        } else {
                            String::new()
                        };
                        probes.insert(h.id.clone(), next);
                        changed = true;
                    }
                    Some(prev)
                        if !cloud_online
                            && prev.online
                            && !prev.sunshine_reachable
                            && !prev.ssh_reachable
                            && !prev.mesh_reachable
                            && !prev.file_agent_reachable
                            && !prev.ping_reachable
                            && prev.route_badge == "Cloud" =>
                    {
                        let mut next = prev.clone();
                        next.online = false;
                        next.last_checked_epoch = now_epoch;
                        probes.insert(h.id.clone(), next);
                        changed = true;
                    }
                    _ => {}
                }
            }
        }
        if changed {
            self.emit_state_changed();
        }
    }

    pub async fn sync_account_now(&self) -> Result<()> {
        let cur = self.account.lock().unwrap().clone();
        let Some(acct) = cur else {
            return Ok(());
        };
        if acct.token.is_empty() {
            return Ok(());
        }
        let lan_ips = discover_lan_ips(&acct.device.virtual_cidr);
        let lh = self.inspect_local_host();
        let resp = match self
            .cp
            .heartbeat(
                &acct.server_url,
                &acct.token,
                &acct.device.device_name,
                current_platform_name(),
                if lh.running { "both" } else { &acct.device.role },
                &acct.ssh_user,
                acct.device.ssh_port,
                lh.port,
                lh.port.saturating_sub(5).max(1),
                lh.running,
                &lan_ips,
            )
            .await
        {
            Ok(r) => r,
            Err(e) => {
                if e.is_unauthorized() {
                    // Only clear if the current session is still the rejected token
                    let still_same = self
                        .account
                        .lock()
                        .unwrap()
                        .as_ref()
                        .map(|a| a.token == acct.token)
                        .unwrap_or(false);
                    if still_same {
                        self.logout().await;
                    }
                }
                return Err(e.into());
            }
        };

        // Guard against concurrent logout or account switch while heartbeat HTTP call was in flight:
        // NEVER overwrite a newly logged-in account or resurrect a logged-out account!
        let still_same_session = self
            .account
            .lock()
            .unwrap()
            .as_ref()
            .map(|a| a.token == acct.token)
            .unwrap_or(false);
        if !still_same_session {
            return Ok(());
        }

        let pending_commands = resp.pending_commands.clone();
        let mut updated = AccountSession::from_response(&acct.server_url, &acct.token, &acct.ssh_user, resp);

        // Ensure this device's active Moonlight client certificate is registered with Control Plane
        // so all peer hosts automatically trust it for zero-PIN streaming (including after upgrades).
        let my_cert_norm = self.identity.cert_pem.trim();
        let already_registered = updated.client_certs.iter().any(|c| {
            c.unique_id.eq_ignore_ascii_case(&self.identity.unique_id)
                || c.cert_pem.trim() == my_cert_norm
        });
        if !already_registered && !my_cert_norm.is_empty() {
            let _ = self
                .cp
                .register_client_cert(
                    &updated.server_url,
                    &updated.token,
                    &updated.device.device_name,
                    &self.identity.unique_id,
                    &self.identity.cert_pem,
                )
                .await;
        }

        // Re-verify session token hasn't changed during cert registration before mutating state
        {
            let cur_guard = self.account.lock().unwrap();
            if cur_guard.as_ref().map(|a| a.token.as_str()) != Some(acct.token.as_str()) {
                return Ok(());
            }
        }
        // Filter out any cloud device currently being revoked so an in-flight heartbeat never resurrects it.
        {
            let revoking = self.revoking_device_ids.lock().unwrap();
            if !revoking.is_empty() {
                updated.devices.retain(|d| !revoking.contains(&d.device_id));
            }
        }
        {
            let mut h = self.hosts.lock().unwrap();
            merge_account_devices(&mut h, &updated);
        }
        *self.account.lock().unwrap() = Some(updated.clone());
        self.sync_cloud_online_probes(&updated);
        self.save_account();
        self.save_hosts();
        self.refresh_peer_file_server_auth();
        self.refresh_mesh_peers();

        // Keep local display awake while an active remote stream is running so monitor power-off doesn't stall capture
        // (`main.rs` runs the single 5s `display_privacy::watchdog_tick` loop).
        #[cfg(target_os = "windows")]
        {
            if lh.running && nodedeck_core::platform::windows::has_active_stream_session(lh.port) {
                nodedeck_core::platform::windows::pulse_keep_display_awake();
            }
        }
        #[cfg(target_os = "linux")]
        {
            if lh.running && nodedeck_core::platform::linux::has_active_stream_session(lh.port) {
                nodedeck_core::platform::linux::wake_display_and_prevent_sleep(35);
            }
        }
        #[cfg(target_os = "macos")]
        {
            if lh.running && nodedeck_core::platform::macos::has_active_stream_session(lh.port) {
                nodedeck_core::platform::macos::wake_display_and_prevent_sleep(35);
            }
        }

        // Execute pending remote `activate_host` / `sync_certs` directly in the interactive GUI session
        // so display-wake APIs (`SetThreadExecutionState`, `SendInput`, `xset dpms`, D-Bus, `caffeinate`) work reliably.
        if !pending_commands.is_empty() && !updated.token.is_empty() {
            let sun_http = lh.port;
            let sun_https = lh.port.saturating_sub(5).max(1);
            for cmd in &pending_commands {
                if cmd.action != "activate_host" && cmd.action != "sync_certs" {
                    continue;
                }
                let is_activate = cmd.action == "activate_host";
                let state_dir = self.state_dir.clone();
                let host_ready = if is_activate {
                    tokio::task::spawn_blocking(move || {
                        #[cfg(target_os = "windows")]
                        {
                            nodedeck_core::platform::windows::activate_local_sunshine(&state_dir, sun_http)
                        }
                        #[cfg(target_os = "linux")]
                        {
                            let _ = &state_dir;
                            nodedeck_core::platform::linux::activate_user_sunshine(sun_http)
                        }
                        #[cfg(target_os = "macos")]
                        {
                            nodedeck_core::platform::macos::activate_local_sunshine(&state_dir, sun_http)
                        }
                        #[cfg(not(any(target_os = "windows", target_os = "linux", target_os = "macos")))]
                        {
                            let _ = (&state_dir, sun_http);
                            false
                        }
                    })
                    .await
                    .unwrap_or(false)
                } else {
                    self.inspect_local_host().running
                };

                let _ = self
                    .cp
                    .ack_command(
                        &updated.server_url,
                        &updated.token,
                        cmd.id,
                        if host_ready || !is_activate { "done" } else { "failed" },
                        serde_json::json!({
                            "sunshine_enabled": host_ready,
                            "sunshine_http_port": sun_http,
                            "sunshine_https_port": sun_https,
                            "error": if host_ready || !is_activate { "" } else { "Local host did not listen on streaming port within timeout" },
                        }),
                    )
                    .await;
            }
        }
        Ok(())
    }

    pub async fn logout(&self) {
        // FIRST: tear down any active remote stream (cancel_session -> privacy(false) -> vd(false)
        // -> end_collab -> revoke_self) while EasyTier & account tokens are STILL alive!
        let _ = tokio::time::timeout(Duration::from_millis(3500), self.stop_active_stream()).await;
        self.room_voice.stop();
        self.pty.close_all();
        self.transfers.cancel_all();
        self.forwards_sup.stop_all();
        crate::display_privacy::restore_all_on_exit(&self.state_dir);
        self.clear_guest_room();

        let prev = self.account.lock().unwrap().take();
        *self.mesh_peers.lock().unwrap() = Vec::new();
        {
            let mut h = self.hosts.lock().unwrap();
            h.retain(|rec| rec.source != "account");
            for rec in h.iter_mut() {
                rec.device_id.clear();
            }
        }
        self.probes.lock().unwrap().clear();
        self.probe_misses.lock().unwrap().clear();
        self.pending_confirm_reprobes.lock().unwrap().clear();
        self.remembered_auth.clear_all();
        self.refresh_peer_file_server_auth();
        self.save_account();
        self.save_hosts();
        #[cfg(target_os = "linux")]
        {
            let _ = fs::remove_file("/etc/nodedeck/account.json");
        }
        if let Some(p) = prev {
            if !p.token.is_empty() {
                let _ = self.cp.logout(&p.server_url, &p.token).await;
            }
        }
        // LAST: stop mesh daemon after all remote teardown & cloud logout calls finished.
        self.stop_mesh_daemon();
    }

    pub async fn wake_remote_host(&self, host_id: &str) -> Result<String> {
        let host = self
            .hosts
            .lock()
            .unwrap()
            .iter()
            .find(|h| h.id == host_id)
            .cloned()
            .ok_or_else(|| anyhow!("Host not found"))?;
        let acct_opt = self.account.lock().unwrap().clone();

        // 1. Collect all candidate LAN IPs & MAC addresses (Control Plane + cached host + live OS ARP cache)
        //    and immediately broadcast Wake-on-LAN magic packets to wake S3/Modern-Standby hosts on the same LAN,
        //    even when the user is offline or not signed into a cloud account.
        let mut target_lan_ips: Vec<String> = host.lan_ips.clone();
        if !host.lan_ip.is_empty() && !target_lan_ips.contains(&host.lan_ip) {
            target_lan_ips.push(host.lan_ip.clone());
        }
        let mut raw_macs: Vec<String> = host.mac_addresses.clone();
        if let Some(ref acct) = acct_opt {
            if let Some(dev) = acct.devices.iter().find(|d| {
                (!host.device_id.is_empty() && d.device_id == host.device_id)
                    || (!host.virtual_ip.is_empty() && d.virtual_ip == host.virtual_ip)
                    || d.device_name.eq_ignore_ascii_case(&host.alias)
            }) {
                for ip in &dev.lan_ips {
                    if !ip.is_empty() && !target_lan_ips.contains(ip) {
                        target_lan_ips.push(ip.clone());
                    }
                }
                raw_macs.extend(dev.mac_addresses.iter().cloned());
            }
        }
        if !target_lan_ips.is_empty() {
            let ips_for_arp = target_lan_ips.clone();
            let arp_macs = tokio::task::spawn_blocking(move || lookup_arp_mac_for_ips(&ips_for_arp))
                .await
                .unwrap_or_default();
            raw_macs.extend(arp_macs);
        }
        let macs = normalize_mac_list(&raw_macs);
        let wol_sent = if !macs.is_empty() {
            let m_clone = macs.clone();
            let ips_clone = target_lan_ips.clone();
            tokio::task::spawn_blocking(move || send_wol_magic_packets(&m_clone, &ips_clone))
                .await
                .unwrap_or(0)
        } else {
            0
        };

        if host.device_id.is_empty() || acct_opt.is_none() {
            if wol_sent > 0 {
                return Ok(format!("Wake-on-LAN magic packet broadcast to {wol_sent} MAC(s)."));
            }
            if acct_opt.is_none() {
                bail!("Sign in to your account to wake remote hosts without cached LAN MAC addresses.");
            }
            bail!("Host is not linked to a Control Plane device.");
        }
        let acct = acct_opt.unwrap();

        // 2. Dispatch Control Plane `activate_host` so once the host is awake (or if merely display-off),
        //    it wakes its display, starts/verifies the streaming host on port 47989, and ACKs.
        let act = self
            .cp
            .activate_device(
                &acct.server_url,
                &acct.token,
                &host.device_id,
                &host.alias,
                &host.virtual_ip,
                "activate_host",
            )
            .await?;

        for attempt in 0..30 {
            tokio::time::sleep(Duration::from_millis(1000)).await;
            // Send a second WoL burst at t=3s in case the NIC missed the first broadcast during sleep transition
            if attempt == 2 && !macs.is_empty() {
                let m_clone = macs.clone();
                let ips_clone = target_lan_ips.clone();
                let _ = tokio::task::spawn_blocking(move || send_wol_magic_packets(&m_clone, &ips_clone)).await;
            }
            if let Ok(st) = self
                .cp
                .get_command_status(&acct.server_url, &acct.token, act.command_id)
                .await
            {
                let s = st.status.to_lowercase();
                if s == "done" || s == "completed" || s == "success" {
                    return Ok(if wol_sent > 0 {
                        "Remote host woken (WoL + display wake) & ready.".to_string()
                    } else {
                        "Remote host woken & display activated.".to_string()
                    });
                }
                if s == "failed" || s == "error" {
                    bail!(st.error.unwrap_or_else(|| "Remote activation failed".into()));
                }
            }
        }
        Ok(if wol_sent > 0 {
            format!("WoL ({wol_sent} MAC) & remote wake signal sent (waiting for host to resume).")
        } else {
            "Wake signal sent (waiting for target heartbeat).".to_string()
        })
    }

    // ---- Local Host (`host/sunshine.exe` on Windows, `/opt/nodedeck/host/bin/nodedeck-host` on Linux) ----

    pub fn inspect_local_host(&self) -> LocalHostStatus {
        let has_peers = !self.mesh_peers.lock().unwrap().is_empty();
        let daemon_running = if has_peers {
            true
        } else {
            self.is_mesh_daemon_running()
        };
        self.cached_daemon_running.store(daemon_running, Ordering::Relaxed);
        let lh = self.inspect_local_host_with_mesh(daemon_running);
        *self.cached_local_host.lock().unwrap() = Some(lh.clone());
        lh
    }

    fn inspect_local_host_with_mesh(&self, mesh_running: bool) -> LocalHostStatus {
        let bin = resolve_local_host_exe();
        let is_non_empty_file = |p: &PathBuf| {
            fs::metadata(p).map(|m| m.is_file() && m.len() > 0).unwrap_or(false)
        };
        #[cfg(target_os = "macos")]
        let conf_path = [
            self.state_dir.join("host").join("host.conf"),
            self.state_dir.join("host.conf"),
        ]
        .into_iter()
        .find(&is_non_empty_file)
        .unwrap_or_else(|| self.state_dir.join("host").join("host.conf"));
        #[cfg(not(target_os = "macos"))]
        let conf_path = [
            self.state_dir.join("host.conf"),
            self.state_dir.join("host").join("host.conf"),
        ]
        .into_iter()
        .find(&is_non_empty_file)
        .unwrap_or_else(|| self.state_dir.join("host.conf"));
        let cfg = fs::read_to_string(&conf_path)
            .map(|s| parse_host_conf(&s))
            .unwrap_or_default();
        let port = cfg
            .get("port")
            .and_then(|s| s.parse::<u16>().ok())
            .filter(|&p| p > 0)
            .unwrap_or(47989);
        let encoder = cfg
            .get("encoder")
            .cloned()
            .filter(|s| !s.is_empty())
            .unwrap_or_else(|| "auto".to_string());
        // Reap exited child handle if any, but NEVER claim running=true unless the host TCP port is actually listening!
        {
            let mut guard = self.local_host_child.lock().unwrap();
            if let Some(ch) = guard.as_mut() {
                if !matches!(ch.try_wait(), Ok(None)) {
                    *guard = None;
                }
            }
        }
        let running = TcpStream::connect_timeout(
            &std::net::SocketAddr::from(([127, 0, 0, 1], port)),
            Duration::from_millis(260),
        )
        .is_ok();

        let state_file = resolve_state_file_path(&self.state_dir);
        let paired_clients_count = fs::read_to_string(&state_file)
            .ok()
            .and_then(|s| serde_json::from_str::<serde_json::Value>(&s).ok())
            .and_then(|v| {
                v.get("root")
                    .and_then(|r| r.get("named_devices"))
                    .and_then(|d| d.as_array())
                    .map(|a| a.len())
            })
            .unwrap_or(0);

        #[cfg(target_os = "windows")]
        let ssh_installed = Path::new(r"C:\Windows\System32\OpenSSH\sshd.exe").exists()
            || Path::new(r"C:\Program Files\OpenSSH\sshd.exe").exists()
            || Path::new(r"C:\Program Files\OpenSSH-Win64\sshd.exe").exists();
        #[cfg(not(target_os = "windows"))]
        let ssh_installed = Path::new("/usr/sbin/sshd").exists() || Path::new("/usr/bin/sshd").exists();

        let ssh_running = if ssh_installed {
            TcpStream::connect_timeout(
                &std::net::SocketAddr::from(([127, 0, 0, 1], 22)),
                Duration::from_millis(80),
            )
            .is_ok()
        } else {
            false
        };
        let ssh_user = std::env::var("USERNAME")
            .or_else(|_| std::env::var("USER"))
            .unwrap_or_default();
        let full_ready = running;

        LocalHostStatus {
            available: bin.is_some(),
            binary_path: bin.map(|p| p.to_string_lossy().into_owned()).unwrap_or_default(),
            running,
            conf_path: conf_path.to_string_lossy().into_owned(),
            encoder,
            port,
            paired_clients_count,
            ssh_installed,
            ssh_running,
            mesh_running,
            full_ready,
            ssh_user,
        }
    }

    /// 1-click Fast Offline Remote Desktop & Firewall Activation (ZERO Windows Update downloads!):
    /// - Single-flight guarded so duplicate clicks never spawn overlapping UAC prompts.
    /// - Uses fast `netsh advfirewall` (<1.5s) instead of slow WMI/CIM cmdlets (~15-25s).
    /// - Offloads blocking host/mesh spawns to `spawn_blocking` and runs cloud sync asynchronously.
    pub async fn activate_full_windows_capabilities(
        self: &Arc<Self>,
        include_openssh: bool,
    ) -> Result<serde_json::Value> {
        if self
            .activating_full_host
            .compare_exchange(false, true, Ordering::SeqCst, Ordering::SeqCst)
            .is_err()
        {
            bail!("正在配置本机被控服务，请等待当前操作完成");
        }
        struct ActivateGuard<'a>(&'a AtomicBool);
        impl Drop for ActivateGuard<'_> {
            fn drop(&mut self) {
                self.0.store(false, Ordering::SeqCst);
            }
        }
        let _guard = ActivateGuard(&self.activating_full_host);

        // 1. Ensure local Ed25519 SSH keypair & register with Control Plane if OpenSSH requested
        let local_pub = if include_openssh { ensure_local_windows_ssh_key() } else { None };
        let acct_snap = self.account.lock().unwrap().clone();
        if let Some(acct) = acct_snap {
            if !acct.token.is_empty() {
                if let Some(ref pub_key) = local_pub {
                    let _ = tokio::time::timeout(
                        Duration::from_secs(8),
                        self.cp.register_ssh_public_key(
                            &acct.server_url,
                            &acct.token,
                            &acct.device.device_name,
                            pub_key,
                        ),
                    )
                    .await;
                }
            }
        }

        let mut key_lines: Vec<String> = Vec::new();
        if let Some(ref pub_key) = local_pub {
            let trimmed = pub_key.trim();
            if !trimmed.is_empty() {
                key_lines.push(trimmed.to_string());
            }
        }

        #[cfg(not(target_os = "windows"))]
        {
            let mut steps: Vec<String> = Vec::new();
            let mut errors: Vec<String> = Vec::new();
            if include_openssh {
                if let Some(home) = dirs::home_dir() {
                    let ssh_dir = home.join(".ssh");
                    let _ = fs::create_dir_all(&ssh_dir);
                    #[cfg(unix)]
                    {
                        use std::os::unix::fs::PermissionsExt;
                        let _ = fs::set_permissions(&ssh_dir, fs::Permissions::from_mode(0o700));
                    }
                    let auth_file = ssh_dir.join("authorized_keys");
                    let mut existing: Vec<String> = fs::read_to_string(&auth_file)
                        .unwrap_or_default()
                        .lines()
                        .map(|l| l.trim().to_string())
                        .filter(|l| !l.is_empty())
                        .collect();
                    let mut added = 0usize;
                    for k in &key_lines {
                        if !existing.iter().any(|x| x == k) {
                            existing.push(k.clone());
                            added += 1;
                        }
                    }
                    if !existing.is_empty() {
                        if let Err(e) = nodedeck_core::platform::secure_write_file(
                            &auth_file,
                            (existing.join("\n") + "\n").as_bytes(),
                        ) {
                            errors.push(format!("authorized_keys write failed: {e}"));
                        } else {
                            steps.push(format!("Synced {added} new SSH key(s) ({} total)", existing.len()));
                        }
                    }
                }
            }
            let st_clone = Arc::clone(self);
            let host_err: Option<String> = tokio::task::spawn_blocking(move || {
                let mut err = None;
                if !st_clone.inspect_local_host().running {
                    if let Err(e) = st_clone.start_local_host(false) {
                        err = Some(e.to_string());
                    }
                }
                st_clone.ensure_mesh_daemon_running();
                err
            })
            .await
            .unwrap_or_else(|e| Some(e.to_string()));
            if let Some(ref he) = host_err {
                errors.push(format!("Local host start: {he}"));
            } else {
                steps.push("Started local nodedeck-host Remote Desktop service".into());
            }
            let st_sync = Arc::clone(self);
            tokio::spawn(async move {
                let _ = st_sync.sync_account_now().await;
            });
            let lh = self.inspect_local_host();
            if include_openssh && !lh.ssh_running {
                if cfg!(target_os = "macos") {
                    errors.push("Remote Login (SSH) is not listening on TCP 22 — enable it in System Settings -> General -> Sharing -> Remote Login".into());
                } else {
                    errors.push("OpenSSH server (sshd) is not listening on TCP 22 — run: sudo apt install -y openssh-server && sudo systemctl enable --now ssh".into());
                }
            }
            let summary = if let Some(ref he) = host_err {
                format!("本机被控端启动失败：{he}")
            } else if include_openssh && !lh.ssh_running {
                if cfg!(target_os = "macos") {
                    "远程桌面宿主已就绪；请在系统设置 → 共享中开启「远程登录」以启用 OpenSSH".to_string()
                } else {
                    "远程桌面宿主已就绪；如需 OpenSSH，请安装 openssh-server 并启动 ssh 服务".to_string()
                }
            } else {
                "本机被控服务已同步并就绪".to_string()
            };
            return Ok(serde_json::json!({
                "local_host": lh,
                "script": { "ok": lh.running, "ssh_running": lh.ssh_running, "steps": steps, "errors": errors },
                "host_error": host_err,
                "summary": summary,
            }));
        }

        #[cfg(target_os = "windows")]
        {
        // Pre-download official Microsoft-signed Win32-OpenSSH MSI via China-friendly mirrors
        // BEFORE UAC elevation so installation is 100% silent (msiexec /qn), fast in China,
        // SHA-256 verified, and never hangs on Windows Update (0x800f0954).
        let mut openssh_msi_path = String::new();
        let mut openssh_download_note = String::new();
        if include_openssh && !self.inspect_local_host().ssh_installed {
            match download_windows_openssh_msi(&self.state_dir).await {
                Ok((msi_path, source)) => {
                    openssh_msi_path = msi_path.to_string_lossy().to_string();
                    openssh_download_note = format!("Downloaded verified OpenSSH MSI via {source}");
                }
                Err(e) => {
                    openssh_download_note = format!("Mirror MSI download skipped ({e}); will try Windows Update fallback");
                }
            }
        }

        let keys_stage = self.state_dir.join("authorized_keys_stage.txt");
        let ps1_path = self.state_dir.join("activate-full-host.ps1");
        let res_path = self.state_dir.join("activate-full-result.json");
        let _ = fs::remove_file(&res_path);
        fs::write(&keys_stage, key_lines.join("\n") + if key_lines.is_empty() { "" } else { "\n" })?;

        let user_profile = std::env::var("USERPROFILE").unwrap_or_default();
        let install_dir = std::env::current_exe()
            .ok()
            .and_then(|p| p.parent().map(|d| d.to_string_lossy().to_string()))
            .unwrap_or_else(|| r"C:\Program Files\NodeDeck".to_string());
        let do_ssh_ps = if include_openssh { "$true" } else { "$false" };
        let ps_script = format!(
            r#"$ErrorActionPreference = 'Continue'
$ProgressPreference = 'SilentlyContinue'
$keysStage = '{keys_stage}'
$userProfile = '{user_profile}'
$installDir = '{install_dir}'
$resPath = '{res_path}'
$opensshMsi = '{openssh_msi}'
$includeOpenSsh = {do_ssh_ps}
$steps = @()
$errors = @()

# 1. FIRST (100% OFFLINE, < 1.5s via netsh — avoids 20s WMI/CIM NetSecurity cmdlet overhead!):
$fwRules = @(
    @{{ Name='NodeDeck-OpenSSH'; Proto='TCP'; Ports='22' }},
    @{{ Name='NodeDeck-PeerFile-TCP'; Proto='TCP'; Ports='48025' }},
    @{{ Name='NodeDeck-LANDiscovery-UDP'; Proto='UDP'; Ports='48026' }},
    @{{ Name='NodeDeck-Sunshine-TCP'; Proto='TCP'; Ports='47984,47989,48010' }},
    @{{ Name='NodeDeck-Sunshine-UDP'; Proto='UDP'; Ports='47998-48000,48002,48010' }},
    @{{ Name='NodeDeck-EasyTier-UDP'; Proto='UDP'; Ports='11010,28443-28445' }}
)
foreach ($r in $fwRules) {{
    & netsh advfirewall firewall delete rule name="$($r.Name)" *>$null
    & netsh advfirewall firewall add rule name="$($r.Name)" dir=in action=allow protocol=$($r.Proto) localport=$($r.Ports) profile=any *>$null
}}
$appCandidates = @(
    (Join-Path $installDir 'host\sunshine.exe'),
    (Join-Path $installDir 'NodeDeck.exe'),
    (Join-Path $installDir 'nodedeck-engine.exe'),
    (Join-Path $installDir 'nodedeck-mesh-daemon.exe'),
    (Join-Path $installDir 'easytier-core.exe'),
    (Join-Path $installDir 'nodedeck-stream.exe'),
    'C:\Program Files\NodeDeck\host\sunshine.exe',
    'C:\Program Files\NodeDeck\NodeDeck.exe',
    'C:\Program Files\NodeDeck\nodedeck-engine.exe',
    'C:\Program Files\NodeDeck\nodedeck-mesh-daemon.exe',
    'C:\Program Files\NodeDeck\easytier-core.exe',
    'C:\Program Files\NodeDeck\nodedeck-stream.exe'
) | Where-Object {{ Test-Path $_ }} | Select-Object -Unique
foreach ($exe in $appCandidates) {{
    # Remove any stale Windows Defender Block rule on this binary first
    & netsh advfirewall firewall delete rule name=all program="$exe" dir=in action=block *>$null
    foreach ($proto in @('TCP', 'UDP')) {{
        $rname = "NodeDeck-App-" + ([System.IO.Path]::GetFileNameWithoutExtension($exe)) + "-$proto"
        & netsh advfirewall firewall delete rule name="$rname" *>$null
        & netsh advfirewall firewall add rule name="$rname" dir=in action=allow program="$exe" protocol=$proto profile=any *>$null
    }}
}}
$steps += 'Configured Windows Firewall rules via netsh'

# 2. OPTIONAL: Silently install & start Windows OpenSSH Server if requested
if ($includeOpenSsh) {{
    $sshdSvc = Get-Service -Name sshd -ErrorAction SilentlyContinue
    if (-not $sshdSvc) {{
        foreach ($installScript in @('C:\Program Files\OpenSSH\install-sshd.ps1', 'C:\Program Files\OpenSSH-Win64\install-sshd.ps1')) {{
            if (-not $sshdSvc -and (Test-Path $installScript)) {{
                try {{
                    & $installScript *>$null
                    $sshdSvc = Get-Service -Name sshd -ErrorAction SilentlyContinue
                    if ($sshdSvc) {{ $steps += 'Registered existing OpenSSH Server service' }}
                }} catch {{}}
            }}
        }}
    }}
    if (-not $sshdSvc -and $opensshMsi -ne '' -and (Test-Path $opensshMsi)) {{
        try {{
            $msiArgs = '/i "' + $opensshMsi + '" /qn /norestart ADDLOCAL=Server'
            $mp = Start-Process -FilePath 'msiexec.exe' -WindowStyle Hidden -Wait -PassThru -ArgumentList $msiArgs
            if ($mp -and ($mp.ExitCode -eq 0 -or $mp.ExitCode -eq 3010)) {{
                $steps += 'Installed OpenSSH Server silently via verified MSI'
            }} else {{
                $code = if ($mp) {{ $mp.ExitCode }} else {{ -1 }}
                $errors += ("OpenSSH MSI silent install exited with code " + $code)
            }}
        }} catch {{
            $errors += ("OpenSSH MSI silent install failed: " + $_.Exception.Message)
        }}
        $sshdSvc = Get-Service -Name sshd -ErrorAction SilentlyContinue
    }}
    if (-not $sshdSvc) {{
        try {{
            Add-WindowsCapability -Online -Name OpenSSH.Server~~~~0.0.1.0 -ErrorAction Stop | Out-Null
            $steps += 'Installed OpenSSH.Server capability'
        }} catch {{
            $errors += ("OpenSSH install fallback failed: " + $_.Exception.Message)
        }}
        $sshdSvc = Get-Service -Name sshd -ErrorAction SilentlyContinue
    }}
    if ($sshdSvc) {{
        try {{
            Set-Service -Name sshd -StartupType Automatic -ErrorAction SilentlyContinue
            # Start sshd first if never started so it generates C:\ProgramData\ssh\sshd_config
            if ($sshdSvc.Status -ne 'Running') {{
                Start-Service -Name sshd -ErrorAction Stop
            }}
            $cfgPath = 'C:\ProgramData\ssh\sshd_config'
            $cfgChanged = $false
            if (Test-Path $cfgPath) {{
                $cfg = Get-Content -Raw $cfgPath
                $newCfg = $cfg -replace '(?m)^#\s*PubkeyAuthentication\s+.*', 'PubkeyAuthentication yes'
                if ($newCfg -notmatch '(?m)^PubkeyAuthentication\s+yes') {{
                    $newCfg += "`r`nPubkeyAuthentication yes`r`n"
                }}
                if ($newCfg -ne $cfg) {{
                    [System.IO.File]::WriteAllText($cfgPath, $newCfg, (New-Object System.Text.UTF8Encoding($false)))
                    $cfgChanged = $true
                }}
            }}
            if ($cfgChanged) {{
                Restart-Service -Name sshd -ErrorAction SilentlyContinue
            }}
            $steps += 'Started OpenSSH Server (sshd) on TCP 22'
        }} catch {{
            $errors += ("sshd start: " + $_.Exception.Message)
        }}
    }} else {{
        $errors += 'OpenSSH Server not installed (optional; remote desktop, Zero-SSH PTY & file transfer do not require OpenSSH)'
    }}
    if (Test-Path $keysStage) {{
        $newKeys = @(Get-Content $keysStage | Where-Object {{ $_.Trim() -ne '' }})
        if ($newKeys.Count -gt 0) {{
            $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
            $targets = @('C:\ProgramData\ssh\administrators_authorized_keys')
            if ($userProfile -ne '') {{
                $targets += (Join-Path $userProfile '.ssh\authorized_keys')
            }}
            foreach ($t in $targets) {{
                try {{
                    $dir = Split-Path -Parent $t
                    if (-not (Test-Path $dir)) {{ New-Item -ItemType Directory -Path $dir -Force | Out-Null }}
                    $merged = New-Object System.Collections.Generic.List[string]
                    if (Test-Path $t) {{
                        foreach ($line in (Get-Content $t -ErrorAction SilentlyContinue)) {{
                            $tr = $line.Trim()
                            if ($tr -ne '' -and -not $merged.Contains($tr)) {{ $merged.Add($tr) }}
                        }}
                    }}
                    foreach ($k in $newKeys) {{
                        $tr = $k.Trim()
                        if ($tr -ne '' -and -not $merged.Contains($tr)) {{ $merged.Add($tr) }}
                    }}
                    [System.IO.File]::WriteAllText($t, (($merged -join "`n") + "`n"), $utf8NoBom)
                    if ($t -like '*administrators_authorized_keys') {{
                        # Use locale-independent well-known SIDs (Administrators = S-1-5-32-544, SYSTEM = S-1-5-18)
                        icacls $t /inheritance:r /grant '*S-1-5-32-544:F' /grant '*S-1-5-18:F' | Out-Null
                    }}
                }} catch {{
                    $errors += ("SSH key sync (" + $t + "): " + $_.Exception.Message)
                }}
            }}
            $steps += ("Synced " + $newKeys.Count + " SSH public key(s)")
        }}
    }}
}}

$sshdNow = (Get-Service -Name sshd -ErrorAction SilentlyContinue).Status -eq 'Running'
$out = @{{
    ok = $true
    ssh_running = $sshdNow
    steps = $steps
    errors = $errors
}} | ConvertTo-Json -Depth 4
[System.IO.File]::WriteAllText($resPath, $out, (New-Object System.Text.UTF8Encoding($false)))
"#,
            keys_stage = keys_stage.to_string_lossy().replace('\'', "''"),
            user_profile = user_profile.replace('\'', "''"),
            install_dir = install_dir.replace('\'', "''"),
            res_path = res_path.to_string_lossy().replace('\'', "''"),
            openssh_msi = openssh_msi_path.replace('\'', "''"),
            do_ssh_ps = do_ssh_ps,
        );
        fs::write(&ps1_path, ps_script)?;

        // 3. (Windows) Run elevated PowerShell script 100% SILENTLY (SW_HIDE + -WindowStyle Hidden)
        let ps1_clone = ps1_path.clone();
        let elevated_ok = tokio::task::spawn_blocking(move || -> Result<()> {
            #[cfg(target_os = "windows")]
            {
                use std::os::windows::process::CommandExt;
                if is_process_elevated() {
                    let st = std::process::Command::new("powershell.exe")
                        .args([
                            "-NoProfile",
                            "-NonInteractive",
                            "-WindowStyle",
                            "Hidden",
                            "-ExecutionPolicy",
                            "Bypass",
                            "-File",
                        ])
                        .arg(&ps1_clone)
                        .creation_flags(CREATE_NO_WINDOW)
                        .stdin(Stdio::null())
                        .stdout(Stdio::null())
                        .stderr(Stdio::null())
                        .status()
                        .context("run activate-full-host.ps1")?;
                    if !st.success() {
                        bail!("后台配置脚本执行失败（退出码 {}）", st);
                    }
                } else {
                    let params = format!(
                        "-NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File \"{}\"",
                        ps1_clone.to_string_lossy().replace('"', "\\\"")
                    );
                    let work_dir = ps1_clone.parent().unwrap_or(Path::new("."));
                    let code = run_elevated_hidden_wait(
                        Path::new("powershell.exe"),
                        &params,
                        work_dir,
                        180_000,
                    )?;
                    if code != 0 {
                        bail!("管理员配置脚本执行失败（退出码 {}）", code);
                    }
                }
                Ok(())
            }
            #[cfg(not(target_os = "windows"))]
            {
                let _ = ps1_clone;
                bail!("Windows full activation is only supported on Windows.")
            }
        })
        .await??;
        let _ = elevated_ok;

        // 4. Start local built-in Sunshine Remote Desktop host & Mesh daemon on blocking pool
        let st_clone = Arc::clone(self);
        let host_err: Option<String> = tokio::task::spawn_blocking(move || {
            let mut err = None;
            if !st_clone.inspect_local_host().running {
                if let Err(e) = st_clone.start_local_host(false) {
                    err = Some(e.to_string());
                }
            }
            st_clone.ensure_mesh_daemon_running();
            err
        })
        .await
        .unwrap_or_else(|e| Some(e.to_string()));

        // Sync account metadata asynchronously so slow control-plane responses never cause HTTP timeout
        let st_sync = Arc::clone(self);
        tokio::spawn(async move {
            let _ = st_sync.sync_account_now().await;
        });

        let script_json: serde_json::Value = fs::read_to_string(&res_path)
            .ok()
            .and_then(|s| serde_json::from_str(&s).ok())
            .unwrap_or_else(|| serde_json::json!({}));
        let lh = self.inspect_local_host();
        let summary = if include_openssh {
            if lh.ssh_running {
                "OpenSSH 服务已静默安装并启动（端口 22）".to_string()
            } else {
                let err_hint = script_json["errors"]
                    .as_array()
                    .and_then(|arr| arr.first())
                    .and_then(|v| v.as_str())
                    .unwrap_or("");
                if err_hint.is_empty() {
                    "OpenSSH 安装未完成，但不影响远程桌面与内置终端使用".to_string()
                } else {
                    format!("OpenSSH 安装未完成（{err_hint}），远程桌面与内置终端仍可正常使用")
                }
            }
        } else if let Some(ref he) = host_err {
            format!("防火墙已放行，但被控端启动失败：{he}")
        } else {
            "本机被控服务已就绪，防火墙与网络放行已静默同步".to_string()
        };
        Ok(serde_json::json!({
            "local_host": lh,
            "script": script_json,
            "host_error": host_err,
            "openssh_download_note": openssh_download_note,
            "summary": summary,
        }))
        }
    }

    pub fn save_local_host_config(&self, encoder: &str, port: u16, restart_if_running: bool) -> Result<LocalHostStatus> {
        #[cfg(target_os = "macos")]
        let (conf_dir, conf_path) = (
            self.state_dir.join("host"),
            self.state_dir.join("host").join("host.conf"),
        );
        #[cfg(not(target_os = "macos"))]
        let (conf_dir, conf_path) = (self.state_dir.clone(), self.state_dir.join("host.conf"));

        let patch = HostConfPatch {
            encoder: Some(encoder.to_string()),
            capture: None,
            adapter_name: None,
            port: Some(if port > 0 { port } else { 47989 }),
        };
        write_host_conf(&conf_dir, &conf_path, &patch)?;
        if restart_if_running && self.inspect_local_host().running {
            self.start_local_host(true)?;
        }
        Ok(self.inspect_local_host())
    }

    pub fn start_local_host(&self, restart: bool) -> Result<LocalHostStatus> {
        let Some(bin) = resolve_local_host_exe() else {
            bail!(if cfg!(target_os = "windows") {
                "Bundled Windows host binary (host\\sunshine.exe) not found."
            } else if cfg!(target_os = "macos") {
                "Built-in macOS host binary (nodedeck-host / sunshine) not found."
            } else {
                "Bundled Linux host binary (/opt/nodedeck/host/bin/nodedeck-host) not found."
            });
        };
        #[cfg(target_os = "macos")]
        let (conf_dir, conf_path) = (
            self.state_dir.join("host"),
            self.state_dir.join("host").join("host.conf"),
        );
        #[cfg(not(target_os = "macos"))]
        let (conf_dir, conf_path) = (self.state_dir.clone(), self.state_dir.join("host.conf"));

        write_host_conf(&conf_dir, &conf_path, &HostConfPatch::default())?;

        #[cfg(target_os = "linux")]
        {
            let verb = if restart { "restart" } else { "start" };
            let ok = std::process::Command::new("systemctl")
                .args(["--user", verb, "nodedeck-host.service"])
                .stdin(Stdio::null())
                .stdout(Stdio::null())
                .stderr(Stdio::null())
                .status()
                .map(|s| s.success())
                .unwrap_or(false);
            if ok {
                let _ = std::process::Command::new("systemctl")
                    .args(["--user", "enable", "nodedeck-host.service"])
                    .stdin(Stdio::null())
                    .stdout(Stdio::null())
                    .stderr(Stdio::null())
                    .status();
                std::thread::sleep(Duration::from_millis(700));
                let st = self.inspect_local_host();
                if st.running {
                    self.settings.lock().unwrap().auto_start_host = true;
                    self.save_settings();
                }
                return Ok(st);
            }
        }

        if restart {
            self.stop_local_host();
            std::thread::sleep(Duration::from_millis(400));
        }

        #[cfg(target_os = "macos")]
        let (stdout_cfg, stderr_cfg, log_path_for_err) = {
            let lp = nodedeck_core::platform::macos::host_log_path();
            if let Some(p) = lp.parent() {
                let _ = fs::create_dir_all(p);
            }
            let f = std::fs::OpenOptions::new()
                .create(true)
                .write(true)
                .truncate(true)
                .open(&lp)
                .ok();
            let (so, se) = match f {
                Some(file) => match file.try_clone() {
                    Ok(f2) => (Stdio::from(file), Stdio::from(f2)),
                    Err(_) => (Stdio::from(file), Stdio::null()),
                },
                None => (Stdio::null(), Stdio::null()),
            };
            (so, se, lp)
        };
        #[cfg(not(target_os = "macos"))]
        let (stdout_cfg, stderr_cfg, log_path_for_err) = (
            Stdio::null(),
            Stdio::null(),
            self.state_dir.join("host.log"),
        );

        let mut cmd = std::process::Command::new(&bin);
        cmd.arg(&conf_path)
            .stdin(Stdio::null())
            .stdout(stdout_cfg)
            .stderr(stderr_cfg);
        #[cfg(target_os = "macos")]
        {
            cmd.current_dir(&conf_dir);
        }
        #[cfg(not(target_os = "macos"))]
        if let Some(parent) = bin.parent() {
            let _ = fs::create_dir_all(parent.join("config"));
            cmd.current_dir(parent);
        }
        #[cfg(target_os = "windows")]
        {
            use std::os::windows::process::CommandExt;
            cmd.creation_flags(CREATE_NO_WINDOW);
        }
        let mut child = cmd.spawn().context("start local Sunshine host")?;
        // Wait until the host port is ACTUALLY listening (zero fake success!).
        // On Windows (especially ARM64/VM or without ViGEmBus), Sunshine can take 10-20s to initialize.
        let cfg_port = fs::read_to_string(&conf_path)
            .ok()
            .and_then(|s| parse_host_conf(&s).get("port").and_then(|v| v.parse::<u16>().ok()))
            .filter(|&p| p > 0)
            .unwrap_or(47989);
        let wait_secs = if cfg!(target_os = "windows") { 25 } else { 10 };
        let deadline = std::time::Instant::now() + Duration::from_secs(wait_secs);
        let mut ready = false;
        while std::time::Instant::now() < deadline {
            if let Ok(Some(exit_st)) = child.try_wait() {
                let log_tail = fs::read_to_string(&log_path_for_err)
                    .ok()
                    .map(|s| s.lines().rev().take(6).collect::<Vec<_>>().into_iter().rev().collect::<Vec<_>>().join(" | "))
                    .unwrap_or_default();
                bail!(
                    "本地远程桌面宿主启动后意外退出（{}）{}",
                    exit_st,
                    if log_tail.is_empty() { String::new() } else { format!(": {log_tail}") }
                );
            }
            if TcpStream::connect_timeout(
                &std::net::SocketAddr::from(([127, 0, 0, 1], cfg_port)),
                Duration::from_millis(250),
            )
            .is_ok()
            {
                ready = true;
                break;
            }
            std::thread::sleep(Duration::from_millis(350));
        }
        *self.local_host_child.lock().unwrap() = Some(child);
        if !ready {
            let log_tail = fs::read_to_string(&log_path_for_err)
                .ok()
                .map(|s| s.lines().rev().take(6).collect::<Vec<_>>().into_iter().rev().collect::<Vec<_>>().join(" | "))
                .unwrap_or_default();
            bail!(
                "本地远程桌面宿主在 {} 秒内未监听端口 {}{}",
                wait_secs,
                cfg_port,
                if log_tail.is_empty() { String::new() } else { format!(" ({log_tail})") }
            );
        }
        let st = self.inspect_local_host();
        if st.running {
            self.settings.lock().unwrap().auto_start_host = true;
            self.save_settings();
        }
        Ok(st)
    }

    pub fn stop_local_host(&self) -> LocalHostStatus {
        self.settings.lock().unwrap().auto_start_host = false;
        self.save_settings();
        if let Some(mut ch) = self.local_host_child.lock().unwrap().take() {
            let _ = ch.kill();
            let _ = ch.wait();
        }
        #[cfg(target_os = "windows")]
        {
            let _ = nodedeck_core::platform::windows::stop_local_sunshine();
        }
        #[cfg(target_os = "macos")]
        {
            let _ = nodedeck_core::platform::macos::stop_local_sunshine();
        }
        #[cfg(target_os = "linux")]
        {
            let _ = std::process::Command::new("systemctl")
                .args(["--user", "stop", "nodedeck-host.service"])
                .stdin(Stdio::null())
                .stdout(Stdio::null())
                .stderr(Stdio::null())
                .status();
        }
        std::thread::sleep(Duration::from_millis(250));
        crate::display_privacy::restore_all_on_exit(&self.state_dir);
        self.inspect_local_host()
    }

    // ---- Self-Device Detection & Capability-Aware Host Probe ----

    pub fn is_self_host(&self, host: &HostRecord) -> bool {
        let acct = self.account.lock().unwrap().clone();
        let primary = host.primary_address().trim().to_ascii_lowercase();
        let hn = host.hostname.trim().to_ascii_lowercase();
        if let Some(ref a) = acct {
            if !a.device.device_id.is_empty() && host.device_id == a.device.device_id {
                return true;
            }
            if !a.device.virtual_ip.is_empty() {
                let my_vip = a.device.virtual_ip.trim().to_ascii_lowercase();
                if host.virtual_ip.trim().eq_ignore_ascii_case(&my_vip)
                    || hn == my_vip
                    || primary == my_vip
                {
                    return true;
                }
            }
        }
        if host.proxy_jump.is_empty()
            && (host.ssh_port == 0 || host.ssh_port == 22)
            && (primary == "127.0.0.1" || primary == "localhost" || primary == "::1")
        {
            return true;
        }
        false
    }

    fn commit_probe_snapshot(self: &Arc<Self>, host_id: &str, candidate: HostProbeSnapshot) -> HostProbeSnapshot {
        let (resolved, needs_confirm) = {
            let mut probes = self.probes.lock().unwrap();
            let mut misses = self.probe_misses.lock().unwrap();
            let prev = probes.get(host_id);
            let counters = misses.entry(host_id.to_string()).or_default();
            let (snap, confirm) = apply_probe_hysteresis(prev, candidate, counters);
            probes.insert(host_id.to_string(), snap.clone());
            (snap, confirm)
        };

        if needs_confirm {
            let should_spawn = {
                let mut pending = self.pending_confirm_reprobes.lock().unwrap();
                pending.insert(host_id.to_string())
            };
            if should_spawn {
                let st = Arc::clone(self);
                let hid = host_id.to_string();
                tokio::spawn(async move {
                    tokio::time::sleep(Duration::from_secs(2)).await;
                    st.pending_confirm_reprobes.lock().unwrap().remove(&hid);
                    let _ = st.probe_host(&hid).await;
                });
            }
        }
        self.emit_state_changed();
        resolved
    }

    pub async fn probe_all_hosts(self: &Arc<Self>) {
        if self.is_shutting_down() {
            return;
        }
        if self
            .probing_all
            .compare_exchange(false, true, Ordering::SeqCst, Ordering::SeqCst)
            .is_err()
        {
            return;
        }
        struct ResetFlag<'a>(&'a AtomicBool);
        impl Drop for ResetFlag<'_> {
            fn drop(&mut self) {
                self.0.store(false, Ordering::SeqCst);
            }
        }
        let _guard = ResetFlag(&self.probing_all);

        self.refresh_mesh_peers();
        let ids: Vec<String> = self
            .hosts
            .lock()
            .unwrap()
            .iter()
            .map(|h| h.id.clone())
            .collect();
        let mut handles = Vec::with_capacity(ids.len());
        for id in ids {
            let st = Arc::clone(self);
            handles.push(tokio::spawn(async move {
                let _ = st.probe_host(&id).await;
            }));
        }
        for h in handles {
            let _ = h.await;
        }
    }

    pub async fn probe_host(self: &Arc<Self>, host_id: &str) -> Result<HostProbeSnapshot> {
        let host = self
            .hosts
            .lock()
            .unwrap()
            .iter()
            .find(|h| h.id == host_id)
            .cloned()
            .ok_or_else(|| anyhow!("Host not found"))?;

        let now_epoch = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_secs() as i64)
            .unwrap_or(0);

        if self.is_self_host(&host) {
            let local_st = self.inspect_local_host();
            let local_busy = if local_st.running {
                #[cfg(target_os = "windows")]
                { nodedeck_core::platform::windows::has_active_stream_session(local_st.port) }
                #[cfg(target_os = "linux")]
                { nodedeck_core::platform::linux::has_active_stream_session(local_st.port) }
                #[cfg(target_os = "macos")]
                { nodedeck_core::platform::macos::has_active_stream_session(local_st.port) }
                #[cfg(not(any(target_os = "windows", target_os = "linux", target_os = "macos")))]
                { false }
            } else {
                false
            };
            let snap = HostProbeSnapshot {
                host_id: host_id.to_string(),
                online: true,
                is_current_device: true,
                ssh_reachable: false,
                mesh_reachable: true,
                ping_reachable: true,
                file_agent_reachable: false,
                agent_version: nodedeck_core::updater::normalize_version(nodedeck_core::updater::CURRENT_VERSION),
                remote_update_supported: true,
                active_address: host.primary_address(),
                route_badge: "Local".to_string(),
                is_p2p: true,
                latency_ms: Some(0.1),
                sunshine_reachable: local_st.running,
                sunshine_busy: local_busy,
                sunshine_paired: false,
                metrics: None,
                last_checked_epoch: now_epoch,
                last_error: String::new(),
            };
            self.probes.lock().unwrap().insert(host_id.to_string(), snap.clone());
            self.emit_state_changed();
            return Ok(snap);
        }

        let prev = self.probes.lock().unwrap().get(host_id).cloned();
        let peers = self.mesh_peers.lock().unwrap().clone();
        // Prevent a stale local SSH host (e.g. old 10.99.0.5) from falsely matching a live EasyTier
        // peer whose virtual IP now belongs to a different cloud-synced device (e.g. newly enrolled iPad).
        let ip_owned_by_other_cloud_device = {
            let vip = host.virtual_ip.trim();
            if vip.is_empty() {
                false
            } else {
                let acct = self.account.lock().unwrap();
                acct.as_ref().map(|a| {
                    a.devices.iter().any(|d| {
                        !d.virtual_ip.is_empty()
                            && d.virtual_ip.eq_ignore_ascii_case(vip)
                            && d.device_id != host.device_id
                            && !d.device_name.eq_ignore_ascii_case(&host.alias)
                    })
                }).unwrap_or(false)
            }
        };
        let matched_peer = if ip_owned_by_other_cloud_device {
            None
        } else {
            match_peer_transport(
                &peers,
                &host.virtual_ip,
                Some(host.alias.as_str()),
            )
        };
        let mesh_reachable = matched_peer.is_some();
        let mesh_running = !peers.is_empty() || self.cached_daemon_running.load(Ordering::Relaxed);

        let mut active_addr = host.primary_address();
        let mut route_badge = matched_peer
            .map(|p| p.short_badge())
            .unwrap_or_else(|| "Direct".to_string());
        let mut is_p2p = matched_peer.map(|p| p.is_p2p).unwrap_or(true);
        let mut latency_ms = matched_peer.and_then(|p| p.latency_ms);

        // Fuse live UDP LAN Discovery peers matching this host by device_id or alias so
        // same-Wi-Fi hosts (e.g. Mac with stale/proxy Control Plane lan_ips) are discovered instantly.
        let local_ips = discover_lan_ips("");
        let mut probe_candidates = host.candidate_addresses();
        for lp in self.lan_discovery.list_peers() {
            let id_match = !host.device_id.is_empty()
                && !lp.device_id.is_empty()
                && lp.device_id.eq_ignore_ascii_case(&host.device_id);
            let name_match = !host.alias.is_empty()
                && !lp.device_name.is_empty()
                && lp.device_name.eq_ignore_ascii_case(&host.alias);
            if id_match || name_match {
                let ip = lp.lan_ip.trim().to_string();
                if !ip.is_empty()
                    && !is_unusable_remote_lan_ip(&ip)
                    && !local_ips.iter().any(|lip| lip == &ip)
                    && !probe_candidates.iter().any(|c| c == &ip)
                {
                    probe_candidates.push(ip);
                }
            }
        }
        // When EasyTier Mesh daemon/VPN is NOT running, skip 10.99.x.x / 10.100.x.x probes so we
        // neither stall 4s per host nor hit cellular carrier CGNAT routers (e.g. 10.99.0.1)!
        if !mesh_running {
            probe_candidates.retain(|c| !is_mesh_virtual_ip(c));
        }

        let cloud_online = is_cloud_device_online(&self.account.lock().unwrap(), &host, now_epoch);
        let plat_low = host.platform.trim().to_ascii_lowercase();
        let is_mobile = plat_low == "ios" || plat_low == "android" || plat_low == "ipad";
        if is_mobile {
            let ping_target = if !mesh_running && is_mesh_virtual_ip(&active_addr) {
                probe_candidates.first().cloned().unwrap_or_default()
            } else {
                active_addr.clone()
            };
            let ping_ms = if !mesh_reachable && !ping_target.is_empty() {
                icmp_ping_ms(&ping_target).await
            } else {
                None
            };
            if ping_ms.is_some() && !ping_target.is_empty() && ping_target != active_addr {
                active_addr = ping_target;
                route_badge = "LAN".to_string();
                is_p2p = true;
            }
            let direct_reachable = mesh_reachable || ping_ms.is_some();
            let online = direct_reachable || cloud_online;
            if !direct_reachable && cloud_online {
                route_badge = "Cloud".to_string();
                is_p2p = false;
            }
            if latency_ms.is_none() {
                latency_ms = ping_ms;
            }
            let snap = HostProbeSnapshot {
                host_id: host_id.to_string(),
                online,
                is_current_device: false,
                ssh_reachable: false,
                mesh_reachable,
                ping_reachable: ping_ms.is_some(),
                file_agent_reachable: false,
                agent_version: String::new(),
                remote_update_supported: false,
                active_address: active_addr,
                route_badge,
                is_p2p,
                latency_ms,
                sunshine_reachable: false,
                sunshine_busy: false,
                sunshine_paired: false,
                metrics: None,
                last_checked_epoch: now_epoch,
                last_error: if direct_reachable {
                    String::new()
                } else if cloud_online {
                    "云端在线（当前设备未接入虚拟组网 VPN，仅显示在线状态）".to_string()
                } else {
                    "Mobile device unreachable".to_string()
                },
            };
            return Ok(self.commit_probe_snapshot(host_id, snap));
        }

        // Prefer reachable Mesh or direct LAN address if Sunshine answers fast
        let mut sun_info = None;
        for cand in &probe_candidates {
            let tout = if cand == &host.virtual_ip { 4 } else { 2 };
            if let Ok(info) = sunshine::fetch_server_info(&self.identity, cand, host.http_port, tout, true).await {
                active_addr = cand.clone();
                if cand != &host.virtual_ip {
                    route_badge = "LAN".to_string();
                    is_p2p = true;
                }
                sun_info = Some(info);
                break;
            }
        }
        // If Sunshine didn't respond and Mesh is off, prefer first LAN candidate over unreachable 10.99.x.x
        if sun_info.is_none() && !mesh_running && is_mesh_virtual_ip(&active_addr) {
            if let Some(lan_cand) = probe_candidates.first() {
                active_addr = lan_cand.clone();
            }
        }

        let mut ssh_metrics: Option<FullHostMetrics> = None;
        let mut last_error = String::new();
        let ssh_target = host.ssh_target(Some(&active_addr));
        let skip_unroutable_mesh = !mesh_running && is_mesh_virtual_ip(&ssh_target.host);
        if !ssh_target.host.is_empty() && !skip_unroutable_mesh {
            // Fast TCP preflight on direct connections so Windows targets without sshd don't stall
            let ssh_port_open = if !ssh_target.proxy_jump.is_empty() {
                true
            } else {
                let wait_ms = if plat_low.contains("win") { 1500 } else { 1800 };
                fast_tcp_probe(&ssh_target.host, ssh_target.port, wait_ms).await
            };
            if ssh_port_open {
                match ssh_ops::collect_full_metrics(&ssh_target).await {
                    Ok(m) => {
                        if sun_info.is_none() && m.sunshine_running && m.sunshine_port > 0 && m.sunshine_port != host.http_port {
                            if let Ok(info) = sunshine::fetch_server_info(&self.identity, &active_addr, m.sunshine_port, 4, true).await {
                                sun_info = Some(info);
                                let mut hs = self.hosts.lock().unwrap();
                                if let Some(rec) = hs.iter_mut().find(|x| x.id == host_id) {
                                    rec.http_port = m.sunshine_port;
                                    rec.https_port = m.sunshine_port.saturating_sub(5).max(1);
                                    rec.has_custom_port = true;
                                }
                                drop(hs);
                                self.save_hosts();
                            }
                        }
                        ssh_metrics = Some(m);
                    }
                    Err(e) => {
                        last_error = e.to_string();
                    }
                }
            } else {
                last_error = if plat_low.contains("win") {
                    "Windows SSH not enabled".to_string()
                } else {
                    format!("SSH port {} unreachable", ssh_target.port)
                };
            }
        }

        let sunshine_reachable = sun_info.is_some();
        let ssh_reachable = ssh_metrics.is_some();
        let mut sunshine_paired = if let Some(ref si) = sun_info {
            if si.pair_verified {
                si.pair_status
            } else {
                prev.as_ref().map(|p| p.sunshine_paired).unwrap_or(false)
            }
        } else {
            prev.as_ref().map(|p| p.sunshine_paired).unwrap_or(false)
        };

        let mut peer_auth_tok = self.peer_auth_token_for_host(&host.id, &active_addr);
        let mut client_tok = self.client_token_for_host(&host.id, &active_addr);
        let mut has_peer_creds = !peer_auth_tok.is_empty() || !client_tok.is_empty();
        let mut peer_ping = if !active_addr.is_empty()
            && has_peer_creds
            && (mesh_running || !is_mesh_virtual_ip(&active_addr))
        {
            crate::peer_fs::peer_ping_status(&active_addr, &peer_auth_tok, &client_tok).await
        } else {
            crate::peer_fs::PeerPingStatus::default()
        };
        // If primary active_addr didn't answer PeerFS and Sunshine wasn't found, also try remaining
        // probe candidates (e.g. LAN-discovered IP when host's Sunshine isn't running).
        if !peer_ping.reachable && sun_info.is_none() {
            for cand in &probe_candidates {
                if cand == &active_addr {
                    continue;
                }
                let p_tok = self.peer_auth_token_for_host(&host.id, cand);
                let c_tok = self.client_token_for_host(&host.id, cand);
                if p_tok.is_empty() && c_tok.is_empty() {
                    continue;
                }
                let st = crate::peer_fs::peer_ping_status(cand, &p_tok, &c_tok).await;
                if st.reachable {
                    active_addr = cand.clone();
                    if cand != &host.virtual_ip {
                        route_badge = "LAN".to_string();
                        is_p2p = true;
                    }
                    peer_auth_tok = p_tok;
                    client_tok = c_tok;
                    has_peer_creds = true;
                    peer_ping = st;
                    break;
                }
            }
        }
        let file_agent_reachable = peer_ping.reachable;

        // Same-account zero-password auto-trust: silently pair our Sunshine mTLS cert on probe
        // when the remote host has `auth_required == false`, so the host immediately shows Ready!
        if file_agent_reachable && !peer_ping.auth_required && sunshine_reachable && !sunshine_paired {
            if let Some((_, paired_now)) = self
                .ensure_same_account_auto_auth(&host.id, &active_addr, &peer_auth_tok)
                .await
            {
                if paired_now {
                    sunshine_paired = true;
                }
            }
        }

        // Fetch Zero-SSH telemetry via PeerFS `GET /peer/v1/metrics` whenever SSH metrics are unavailable
        // (e.g. Windows / macOS hosts without sshd, or zero-account LAN hosts) so Overview performance bars populate everywhere!
        let mut host_metrics = ssh_metrics;
        if host_metrics.is_none() && file_agent_reachable && !active_addr.is_empty() && has_peer_creds {
            if let Ok(pm) = crate::peer_fs::peer_get_metrics_with_client(&active_addr, &peer_auth_tok, &client_tok).await {
                host_metrics = Some(pm);
            }
        }

        // ICMP ping fallback if neither Sunshine nor SSH nor Mesh peer nor File Agent confirmed reachability.
        // Never ICMP-ping 10.99.x.x / 10.100.x.x when Mesh daemon/VPN is stopped (prevents cellular CGNAT false online!).
        let can_icmp_ping = !active_addr.is_empty() && (mesh_running || !is_mesh_virtual_ip(&active_addr));
        let ping_ms = if !sunshine_reachable && !ssh_reachable && !mesh_reachable && !file_agent_reachable && can_icmp_ping {
            icmp_ping_ms(&active_addr).await
        } else {
            None
        };
        let ping_reachable = ping_ms.is_some();

        let direct_reachable =
            sunshine_reachable || ssh_reachable || mesh_reachable || file_agent_reachable || ping_reachable;
        let online = direct_reachable || cloud_online;
        if direct_reachable {
            last_error.clear();
            if latency_ms.is_none() {
                latency_ms = ping_ms.or(Some(1.0));
            }
        } else if cloud_online {
            route_badge = "Cloud".to_string();
            is_p2p = false;
            latency_ms = None;
            last_error = if !mesh_running {
                "云端在线（当前设备未接入虚拟组网 VPN，仅显示在线状态）".to_string()
            } else {
                String::new()
            };
        } else if latency_ms.is_none() {
            latency_ms = ping_ms;
        }

        let snap = HostProbeSnapshot {
            host_id: host_id.to_string(),
            online,
            is_current_device: false,
            ssh_reachable,
            mesh_reachable,
            ping_reachable,
            file_agent_reachable,
            agent_version: peer_ping.app_version,
            remote_update_supported: peer_ping.remote_update_supported,
            active_address: active_addr,
            route_badge,
            is_p2p,
            latency_ms,
            sunshine_reachable,
            sunshine_busy: sun_info.as_ref().map(|si| si.current_game != 0).unwrap_or(false),
            sunshine_paired,
            metrics: host_metrics,
            last_checked_epoch: now_epoch,
            last_error,
        };
        Ok(self.commit_probe_snapshot(host_id, snap))
    }

    pub fn current_client_device_identity(&self) -> (String, String) {
        let acct = self.account.lock().unwrap();
        if let Some(ref a) = *acct {
            (a.device.device_id.clone(), a.device.device_name.clone())
        } else {
            let hn = hostname::get()
                .ok()
                .and_then(|s| s.into_string().ok())
                .unwrap_or_else(|| "NodeDeck".into());
            (hn.clone(), hn)
        }
    }

    /// Silently authorizes against a same-account peer whose `GET /peer/v1/ping` reports
    /// `auth_required == false` (empty password, `remember: true`), saving the issued
    /// `client_token` and injecting our Sunshine mTLS certificate in 1 round-trip.
    pub async fn ensure_same_account_auto_auth(
        &self,
        host_id: &str,
        peer_ip: &str,
        peer_tok: &str,
    ) -> Option<(String, bool)> {
        if peer_ip.trim().is_empty() || peer_tok.is_empty() {
            return None;
        }
        let (client_id, device_name) = self.current_client_device_identity();
        let res = crate::peer_fs::peer_authorize(
            peer_ip,
            peer_tok,
            "",
            &client_id,
            &device_name,
            &self.identity.unique_id,
            &self.identity.cert_pem,
            true,
        )
        .await;
        if res.ok && !res.client_token.is_empty() {
            let keys = self.host_auth_keys(host_id, peer_ip);
            let refs: Vec<&str> = keys.iter().map(|s| s.as_str()).collect();
            self.remembered_auth.save_remembered(&res.client_token, &refs);
            return Some((res.client_token, res.sunshine_paired));
        }
        None
    }

    // ---- Stream Launch (Spawns 100% Native Hardware-Accelerated `nodedeck-stream`) ----

    pub async fn start_stream(
        self: &Arc<Self>,
        host_id: &str,
        app_title: Option<&str>,
        force_takeover: bool,
        secondary_display: bool,
        placement_override: Option<&str>,
    ) -> Result<String> {
        let prepared = Box::pin(self.start_stream_internal(
            host_id,
            app_title,
            force_takeover,
            secondary_display,
            placement_override,
            None,
            None,
            None,
        ))
        .await?;
        Ok(prepared.message)
    }

    /// Prepares & launches a stream session for Flutter's unified `StreamSessionView`.
    /// Runs the exact same pre-flight checks as `start_stream` (host lookup, PeerFS auth /
    /// `HOST_AUTH_REQUIRED`, `HOST_STREAM_BUSY` guard, adaptive bitrate/resolution, virtual
    /// display + privacy screen setup) and spawns `nodedeck-stream` with `--texture-port` +
    /// `--texture-token` when supported by the native streamer binary; otherwise cleanly falls
    /// back to `"external_window"` mode.
    #[allow(clippy::too_many_arguments)]
    pub async fn prepare_texture_stream(
        self: &Arc<Self>,
        host_id: &str,
        app_title: Option<&str>,
        force_takeover: bool,
        secondary_display: bool,
        placement_override: Option<&str>,
        display_mode_override: Option<&str>,
        texture_port: Option<u16>,
        texture_token: Option<&str>,
    ) -> Result<PreparedStreamSession> {
        Box::pin(self.start_stream_internal(
            host_id,
            app_title,
            force_takeover,
            secondary_display,
            placement_override,
            display_mode_override,
            texture_port,
            texture_token,
        ))
        .await
    }

    #[allow(clippy::too_many_arguments)]
    async fn start_stream_internal(
        self: &Arc<Self>,
        host_id: &str,
        app_title: Option<&str>,
        force_takeover: bool,
        secondary_display: bool,
        placement_override: Option<&str>,
        display_mode_override: Option<&str>,
        texture_port: Option<u16>,
        texture_token: Option<&str>,
    ) -> Result<PreparedStreamSession> {
        if host_id.trim().is_empty() {
            bail!("host_id is required");
        }
        let host = self
            .hosts
            .lock()
            .unwrap()
            .iter()
            .find(|h| h.id == host_id)
            .cloned()
            .ok_or_else(|| anyhow!("Host not found"))?;

        let launch_args = LastStreamLaunchArgs {
            host_id: host.id.clone(),
            host_name: host.alias.clone(),
            app_title: app_title.map(ToString::to_string),
            secondary_display,
            placement_override: placement_override.map(ToString::to_string),
        };
        {
            let mut mon = self.stream_monitor.lock().unwrap();
            mon.active_stream_host_id = Some(host.id.clone());
            mon.active_stream_args = Some(launch_args.clone());
            mon.last_stream_args = Some(launch_args);
            mon.last_frame_at = Some(std::time::Instant::now());
            mon.stall_emitted = false;
        }

        let is_mobile_native = cfg!(any(target_os = "android", target_os = "ios"));
        let stream_bin_opt: Option<PathBuf> = if is_mobile_native {
            None
        } else {
            Some(resolve_stream_exe().ok_or_else(|| {
                anyhow!(if cfg!(target_os = "windows") {
                    "nodedeck-stream.exe not found next to NodeDeck.exe"
                } else {
                    if cfg!(target_os = "macos") {
                    "nodedeck-stream not found (expected NodeDeck.app/Contents/MacOS/nodedeck-stream)"
                } else {
                    "nodedeck-stream not found (expected /opt/nodedeck/nodedeck-stream)"
                }
                })
            })?)
        };

        let embedded_texture_args: Option<(u16, String)> = if is_mobile_native {
            None
        } else {
            match (
                texture_port.filter(|&p| p > 0),
                texture_token.map(str::trim).filter(|s| !s.is_empty()),
                stream_bin_opt.as_ref(),
            ) {
                (Some(tport), Some(ttok), Some(bin_path)) => {
                    let bin_probe = bin_path.clone();
                    let supported = tokio::task::spawn_blocking(move || {
                        stream_binary_supports_texture_port(&bin_probe)
                    })
                    .await
                    .unwrap_or(false);
                    if supported {
                        Some((tport, ttok.to_string()))
                    } else {
                        None
                    }
                }
                _ => None,
            }
        };
        let stream_mode = if is_mobile_native {
            "native_mobile_texture"
        } else if embedded_texture_args.is_some() {
            "embedded_texture"
        } else {
            "external_window"
        };

        let probe = self.probes.lock().unwrap().get(host_id).cloned();
        let addr = probe
            .as_ref()
            .filter(|p| p.sunshine_reachable && !p.active_address.is_empty())
            .map(|p| p.active_address.clone())
            .unwrap_or_else(|| host.primary_address());
        let route_badge = probe
            .as_ref()
            .filter(|p| !p.route_badge.is_empty())
            .map(|p| p.route_badge.clone())
            .unwrap_or_else(|| "Direct".to_string());

        let (mon_w, mon_h) = crate::display_privacy::detect_primary_monitor_dims();
        let (mut width, mut height) = if secondary_display {
            (mon_w, mon_h)
        } else {
            let (rw, rh) = host.resolution_dims();
            if host.match_client_aspect {
                fit_dims_to_monitor_aspect(rw, rh, mon_w, mon_h)
            } else {
                (rw, rh)
            }
        };
        let remote_os_hint = if !host.platform.trim().is_empty() && !host.platform.eq_ignore_ascii_case("unknown") {
            host.platform.to_ascii_lowercase()
        } else {
            probe
                .as_ref()
                .and_then(|p| p.metrics.as_ref())
                .map(|m| m.os_name.to_ascii_lowercase())
                .unwrap_or_default()
        };
        let remote_is_macos = remote_os_hint.contains("mac") || remote_os_hint.contains("darwin");
        let _ = remote_is_macos;
        let auto_match_mac_vdisplay = should_auto_match_mac_vdisplay(
            secondary_display,
            host.virtual_display,
            host.match_client_aspect,
            remote_is_macos,
        );
        let vd_mode = if secondary_display {
            "extend"
        } else if auto_match_mac_vdisplay {
            "match_client"
        } else {
            "isolated"
        };
        let vd_placement = placement_override
            .filter(|s| !s.trim().is_empty())
            .unwrap_or(if host.extend_placement.is_empty() { "right" } else { &host.extend_placement })
            .to_string();
        let fps = host.fps.max(30);
        let base_bitrate = if host.auto_bitrate {
            recommended_bitrate_kbps(width, height, fps)
        } else {
            host.custom_bitrate_kbps.clamp(2_000, 100_000)
        };
        let mut bitrate = base_bitrate;
        let mut bitrate_cap_note: Option<String> = None;
        if host.auto_bitrate {
            let lower_badge = route_badge.to_lowercase();
            let mesh_match = if addr.starts_with("10.99.") || addr.starts_with("10.100.") {
                let peers = self.mesh_peers.lock().unwrap().clone();
                match_peer_transport(&peers, &addr, Some(&host.alias)).cloned()
            } else {
                None
            };
            if let Some(mp) = mesh_match {
                let lat = mp.latency_ms.unwrap_or(0.0);
                let loss = mp.loss_rate_pct.unwrap_or(0.0);
                if !mp.is_p2p {
                    let cap = if mp.is_tcp_relay() {
                        3_500
                    } else if loss >= 0.5 || lat >= 65.0 {
                        4_500
                    } else {
                        6_000
                    };
                    if bitrate > cap {
                        bitrate = cap;
                        bitrate_cap_note = Some(format!(
                            "{} · 已自动适配 {:.1} Mbps（取消勾选「自动码率」可锁定原画）",
                            if mp.is_tcp_relay() { "TCP Relay" } else { "UDP Relay" },
                            cap as f64 / 1000.0
                        ));
                    }
                } else if loss >= 5.0 || lat >= 80.0 {
                    if bitrate > 6_000 {
                        bitrate = 6_000;
                        bitrate_cap_note = Some(format!(
                            "网络波动 (RTT {:.0}ms / 丢包 {:.1}%) · 已自动适配 6 Mbps",
                            lat, loss
                        ));
                    }
                } else if lat >= 22.0 && bitrate > 12_000 {
                    bitrate = 12_000;
                    bitrate_cap_note = Some(format!(
                        "WAN P2P (RTT {:.0}ms) · 已自动适配 12 Mbps",
                        lat
                    ));
                }
            } else if lower_badge.contains("relay") && bitrate > 5_000 {
                bitrate = 5_000;
                bitrate_cap_note = Some("Relay 中继链路 · 已自动适配 5 Mbps（取消勾选「自动码率」可锁定原画）".to_string());
            }
        }

        let chosen_app = app_title.unwrap_or("Desktop");
        let route_file = self.state_dir.join("stream_route.txt");
        let _ = fs::write(&route_file, &route_badge);
        let exit_file = self.state_dir.join("stream_exit.json");
        let stream_log_path = self.state_dir.join("stream-last.log");

        // Host Access Gate (Same-Account Auto-Trust when `auth_required == false`, Password Gate when `true`):
        let gate_peer_tok = self.peer_auth_token_for_host(&host.id, &addr);
        let mut gate_client_tok = self.client_token_for_host(&host.id, &addr);
        if (!gate_peer_tok.is_empty() || !gate_client_tok.is_empty()) && !addr.is_empty() {
            let st = crate::peer_fs::peer_ping_status(&addr, &gate_peer_tok, &gate_client_tok).await;
            if st.reachable {
                if !st.auth_required {
                    let already_paired = probe.as_ref().map(|p| p.sunshine_paired).unwrap_or(false);
                    if gate_client_tok.is_empty() || !already_paired {
                        if let Some((tok, paired_now)) = self
                            .ensure_same_account_auto_auth(&host.id, &addr, &gate_peer_tok)
                            .await
                        {
                            gate_client_tok = tok;
                            if paired_now {
                                // Wait briefly for remote Sunshine to accept the freshly injected mTLS cert.
                                for _ in 0..8 {
                                    tokio::time::sleep(Duration::from_millis(450)).await;
                                    if let Ok(info) = sunshine::fetch_server_info(
                                        &self.identity,
                                        &addr,
                                        host.http_port,
                                        2,
                                        true,
                                    )
                                    .await
                                    {
                                        if info.pair_status {
                                            break;
                                        }
                                    }
                                }
                            }
                        }
                    }
                } else if !st.authorized {
                    let keys = self.host_auth_keys(&host.id, &addr);
                    let refs: Vec<&str> = keys.iter().map(|s| s.as_str()).collect();
                    self.remembered_auth.remove_all(&refs);
                    bail!("HOST_AUTH_REQUIRED");
                }
            }
        }

        // Single-Controller Guard: check whether target host is already in an active remote session.
        if !force_takeover && !addr.is_empty() {
            if let Ok(info) = sunshine::fetch_server_info(&self.identity, &addr, host.http_port, 2, false).await {
                let busy = info.current_game != 0;
                if let Ok(mut ps) = self.probes.lock() {
                    if let Some(p) = ps.get_mut(&host.id) {
                        p.sunshine_busy = busy;
                    }
                }
                if busy {
                    bail!("HOST_STREAM_BUSY");
                }
            }
        }

        // Register tracked active stream session BEFORE touching remote virtual display / privacy
        // so Cancel during connect, errors, logout, or shutdown ALWAYS tear down remote state cleanly.
        let session_id = self.stream_session_seq.fetch_add(1, Ordering::SeqCst) + 1;
        let cancel_flag = Arc::new(AtomicBool::new(false));
        let replaced_by_newer = Arc::new(AtomicBool::new(false));
        let teardown_done = Arc::new(AtomicBool::new(false));
        let auth_keys = self.host_auth_keys(&host.id, &addr);
        let auth_key_refs: Vec<&str> = auth_keys.iter().map(|s| s.as_str()).collect();
        let is_ephemeral_init = self.remembered_auth.is_ephemeral_only(&auth_key_refs);
        let ssh_target = host.ssh_target(Some(&addr));

        let (prev_session, inherited_vd_mode) = {
            let mut active = self.active_stream_session.lock().unwrap();
            let prev = active.take();
            let mut inh_enabled_vd = false;
            let mut inh_vd_mode = vd_mode.to_string();
            let mut inh_vd_w = width;
            let mut inh_vd_h = height;
            let mut inh_vd_fps = fps;
            let mut inh_privacy = false;
            if let Some(ref old) = prev {
                old.cancel_flag.store(true, Ordering::SeqCst);
                if old.host_id == host.id || (!old.addr.is_empty() && old.addr == addr) {
                    old.replaced_by_newer.store(true, Ordering::SeqCst);
                    if !secondary_display {
                        inh_enabled_vd = old.enabled_vd;
                        if old.enabled_vd && !old.vd_mode.is_empty() {
                            inh_vd_mode = old.vd_mode.clone();
                        }
                        if old.vd_width >= 640 {
                            inh_vd_w = old.vd_width;
                        }
                        if old.vd_height >= 480 {
                            inh_vd_h = old.vd_height;
                        }
                        if old.vd_fps >= 24 {
                            inh_vd_fps = old.vd_fps;
                        }
                        inh_privacy = old.enabled_privacy;
                    }
                }
            }
            let inh_display_mode = if secondary_display {
                "extend".to_string()
            } else if inh_enabled_vd {
                if inh_vd_mode == "extend" {
                    "extend".to_string()
                } else {
                    "virtual_only".to_string()
                }
            } else {
                "primary".to_string()
            };
            *active = Some(ActiveStreamTeardown {
                session_id,
                pid: None,
                host_id: host.id.clone(),
                addr: addr.clone(),
                https_port: host.https_port,
                peer_tok: gate_peer_tok.clone(),
                client_tok: gate_client_tok.clone(),
                ephemeral: is_ephemeral_init,
                enabled_vd: inh_enabled_vd,
                vd_mode: inh_vd_mode,
                vd_placement: vd_placement.clone(),
                vd_width: inh_vd_w,
                vd_height: inh_vd_h,
                vd_fps: inh_vd_fps,
                enabled_privacy: inh_privacy,
                ssh_target: Some(ssh_target.clone()),
                collab_room_id: None,
                collab_server_url: None,
                collab_bearer_token: None,
                collab_guest_token: None,
                cancel_flag: Arc::clone(&cancel_flag),
                replaced_by_newer: Arc::clone(&replaced_by_newer),
                teardown_done: Arc::clone(&teardown_done),
            });
            (prev, inh_display_mode)
        };
        if let Some(old) = prev_session {
            if let Some(old_pid) = old.pid {
                let _ = tokio::task::spawn_blocking(move || terminate_stream_pid_gracefully(old_pid)).await;
            }
        }

        // Virtual display before Sunshine launch:
        // - Wireless Secondary Display (`extend` mode)
        // - Explicit `host.virtual_display` (`isolated` mode)
        // - Auto-Match Client Aspect Ratio on macOS (`match_client` Mirror-Master mode with client's exact
        //   16:9 / monitor aspect resolution so 16:9 Windows/Linux clients get ALL Mac windows full-screen
        //   with ZERO black bars!)
        let force_primary_display = display_mode_override
            .map(|m| m.trim().eq_ignore_ascii_case("primary"))
            .unwrap_or(false);
        let want_virtual_display = !force_primary_display
            && (secondary_display || host.virtual_display || auto_match_mac_vdisplay);
        let mut enabled_remote_virtual_display = false;
        let mut launch_warnings: Vec<String> = Vec::new();
        let mut pre_launch_err: Option<String> = None;

        if cancel_flag.load(Ordering::SeqCst) {
            pre_launch_err = Some("已取消连接".to_string());
        }

        if pre_launch_err.is_none() && want_virtual_display && !gate_peer_tok.is_empty() && !addr.is_empty() {
            match crate::peer_fs::peer_set_virtual_display(
                &addr,
                &gate_peer_tok,
                &gate_client_tok,
                true,
                width,
                height,
                fps,
                vd_mode,
                &vd_placement,
                true,
            )
            .await
            {
                Ok(vd) if vd.virtual_display_active => {
                    enabled_remote_virtual_display = true;
                    if (secondary_display || auto_match_mac_vdisplay)
                        && vd.virtual_display_width >= 800
                        && vd.virtual_display_height >= 600
                    {
                        width = vd.virtual_display_width;
                        height = vd.virtual_display_height;
                    }
                    self.update_active_stream(session_id, |s| {
                        s.enabled_vd = true;
                        s.vd_width = width;
                        s.vd_height = height;
                    });
                    for _ in 0..11 {
                        if cancel_flag.load(Ordering::SeqCst) {
                            pre_launch_err = Some("已取消连接".to_string());
                            break;
                        }
                        tokio::time::sleep(Duration::from_millis(100)).await;
                    }
                }
                Ok(vd) => {
                    let msg = if vd.message.trim().is_empty() {
                        "远端未启用虚拟显示器".to_string()
                    } else {
                        vd.message
                    };
                    if secondary_display {
                        pre_launch_err = Some(format!("无线副屏启动失败：{}", msg));
                    } else if !auto_match_mac_vdisplay {
                        launch_warnings.push(format!("虚拟屏未生效：{}", msg));
                    }
                }
                Err(e) => {
                    if secondary_display {
                        pre_launch_err = Some(format!("无线副屏请求失败：{}", e));
                    } else if !auto_match_mac_vdisplay {
                        launch_warnings.push(format!("虚拟屏请求失败：{}", e));
                    }
                }
            }
        } else if pre_launch_err.is_none()
            && !want_virtual_display
            && !gate_peer_tok.is_empty()
            && !addr.is_empty()
        {
            // Probe remote display state before sending teardown so we only clear genuinely
            // stale virtual displays (e.g. a leftover match_client monitor) without disturbing
            // idle Windows/Linux Sunshine instances.
            let remote_active = crate::peer_fs::peer_get_display_privacy(
                &addr,
                &gate_peer_tok,
                &gate_client_tok,
            )
            .await
            .ok()
            .map(|st| st.virtual_display_active);
            if should_clear_stale_virtual_display(remote_active, remote_is_macos) {
                let _ = crate::peer_fs::peer_set_virtual_display(
                    &addr,
                    &gate_peer_tok,
                    &gate_client_tok,
                    false,
                    width,
                    height,
                    fps,
                    "none",
                    &vd_placement,
                    true,
                )
                .await;
            }
        }

        if pre_launch_err.is_none() && cancel_flag.load(Ordering::SeqCst) {
            pre_launch_err = Some("已取消连接".to_string());
        }

        // Optional real privacy screen before launch (disabled in wireless secondary display extend mode!)
        let mut enabled_remote_privacy = false;
        if pre_launch_err.is_none() && !secondary_display && host.privacy_screen {
            let mut peer_privacy_err: Option<String> = None;
            if !gate_peer_tok.is_empty() && !addr.is_empty() {
                match crate::peer_fs::peer_set_privacy_screen(
                    &addr,
                    &gate_peer_tok,
                    &gate_client_tok,
                    true,
                )
                .await
                {
                    Ok(st) => {
                        enabled_remote_privacy = st.privacy_active;
                        if !st.ok || !st.privacy_active {
                            peer_privacy_err = Some(st.message);
                        }
                    }
                    Err(e) => {
                        peer_privacy_err = Some(e.to_string());
                    }
                }
            }
            if !enabled_remote_privacy && !ssh_target.user.is_empty() {
                enabled_remote_privacy = ssh_ops::set_privacy_screen(&ssh_target, true).await;
            }
            if enabled_remote_privacy {
                self.update_active_stream(session_id, |s| {
                    s.enabled_privacy = true;
                });
            } else {
                let reason = peer_privacy_err
                    .filter(|s| !s.trim().is_empty())
                    .unwrap_or_else(|| "远端被控未支持或未响应隐私屏请求".to_string());
                launch_warnings.push(format!("隐私屏未生效：{}", reason));
            }
        }

        if pre_launch_err.is_none() && cancel_flag.load(Ordering::SeqCst) {
            pre_launch_err = Some("已取消连接".to_string());
        }

        let ui_lang = self.settings.lock().unwrap().language.clone();

        // Real verification guard (ZERO FAKE SUCCESS!):
        // Attempt up to 2 launches: if attempt 1 exits early or receives 0 decoded frames within 8.5s
        // (e.g. remote host had a preemption/ENet race), cleanly cancel & retry once before failing.
        // User cancel (`cancel_flag == true`) aborts immediately and NEVER retries attempt 1!
        let mut verified_child: Option<(std::process::Child, u32)> = None;
        let mut last_attempt_err: Option<String> = pre_launch_err;
        let mut launched_https_port: u16 = host.https_port;
        let mut launched_codec_support: i32 = 0;

        if last_attempt_err.is_none() {
            for attempt in 0..2 {
                if cancel_flag.load(Ordering::SeqCst) {
                    last_attempt_err = Some("已取消连接".to_string());
                    break;
                }
                if attempt > 0 {
                    sunshine::cancel_session(&self.identity, &addr, launched_https_port).await;
                    for _ in 0..9 {
                        if cancel_flag.load(Ordering::SeqCst) {
                            break;
                        }
                        tokio::time::sleep(Duration::from_millis(100)).await;
                    }
                    if cancel_flag.load(Ordering::SeqCst) {
                        last_attempt_err = Some("已取消连接".to_string());
                        break;
                    }
                }
                let launched = match sunshine::launch_stream(
                    &self.identity,
                    &addr,
                    host.http_port,
                    chosen_app,
                    width,
                    height,
                    fps,
                )
                .await
                {
                    Ok(l) => {
                        launched_https_port = l.https_port;
                        launched_codec_support = l.server_codec_mode_support;
                        self.update_active_stream(session_id, |s| {
                            s.https_port = l.https_port;
                        });
                        l
                    }
                    Err(e) => {
                        let raw = e.to_string();
                        let low = raw.to_lowercase();
                        if low.contains("no valid sunshine /serverinfo")
                            || low.contains("timed out")
                            || low.contains("connection refused")
                        {
                            let is_win = host.platform.to_lowercase().contains("win");
                            if is_win {
                                last_attempt_err = Some(format!(
                                    "无法连接 {} ({}:{})：目标 Windows 主机的远程桌面服务未启动，或 Windows 防火墙拦截了 47989/47984 端口。请在目标 Windows 电脑的 NodeDeck 中点击「一键激活 Windows 全功能」。",
                                    host.alias, addr, host.http_port
                                ));
                            } else {
                                last_attempt_err = Some(format!(
                                    "无法连接 {} ({}:{})：目标主机的远程桌面服务（nodedeck-host / Sunshine）未响应或端口被拦截。",
                                    host.alias, addr, host.http_port
                                ));
                            }
                        } else {
                            last_attempt_err = Some(raw);
                        }
                        break;
                    }
                };

                if cancel_flag.load(Ordering::SeqCst) {
                    last_attempt_err = Some("已取消连接".to_string());
                    break;
                }

                let effective_remote_os = if !host.platform.trim().is_empty() && !host.platform.eq_ignore_ascii_case("unknown") {
                    host.platform.clone()
                } else {
                    probe
                        .as_ref()
                        .and_then(|p| p.metrics.as_ref())
                        .map(|m| m.os_name.clone())
                        .unwrap_or_default()
                };

                if is_mobile_native {
                    let host_os = normalize_remote_os(&remote_os_hint);
                    let codec = normalize_stream_codec(&host.codec, launched.server_codec_mode_support);
                    let enable_hevc = !codec.eq_ignore_ascii_case("h264")
                        && ((launched.server_codec_mode_support & 0x0100) != 0
                            || codec.eq_ignore_ascii_case("hevc"));
                    let prompt_remember = self.remembered_auth.is_ephemeral_only(&auth_key_refs);
                    let effective_display_mode = if secondary_display {
                        "extend".to_string()
                    } else if enabled_remote_virtual_display {
                        if vd_mode == "extend" {
                            "extend".to_string()
                        } else {
                            "virtual_only".to_string()
                        }
                    } else {
                        inherited_vd_mode
                    };
                    let mut summary = format!("已准备连接 {}（{}x{} @ {}Hz）", host.alias, width, height, fps);
                    if let Some(note) = bitrate_cap_note {
                        summary.push_str(&format!(" · {}", note));
                    }
                    if !launch_warnings.is_empty() {
                        summary.push_str(&format!(" · 注意：{}", launch_warnings.join("；")));
                    }
                    return Ok(PreparedStreamSession {
                        ok: true,
                        mode: "native_mobile_texture".to_string(),
                        host_id: host.id.clone(),
                        host_name: host.alias.clone(),
                        host_os,
                        active_ip: launched.address.clone(),
                        width,
                        height,
                        fps,
                        bitrate_kbps: bitrate,
                        codec,
                        secondary_display,
                        display_mode: effective_display_mode,
                        privacy_active: enabled_remote_privacy,
                        message: summary,
                        prompt_remember,
                        native_launch: Some(NativeStreamLaunchParams {
                            address: launched.address,
                            app_version: launched.app_version,
                            gfe_version: launched.gfe_version,
                            rtsp_session_url: launched.rtsp_session_url,
                            rikey_hex: launched.rikey_hex,
                            rikey_id: launched.rikey_id,
                            server_codec_mode_support: launched.server_codec_mode_support,
                            width,
                            height,
                            fps,
                            bitrate_kbps: bitrate,
                            enable_hevc,
                            remote_os: effective_remote_os,
                            route_badge,
                        }),
                    });
                }

                let stream_bin = stream_bin_opt.as_ref().expect("desktop stream binary resolved");
                let _ = fs::remove_file(&exit_file);
                let mut cmd = std::process::Command::new(stream_bin);
                cmd.args([
                    "--host", &launched.address,
                    "--alias", &host.alias,
                    "--appver", &launched.app_version,
                    "--gfever", &launched.gfe_version,
                    "--rtsp", &launched.rtsp_session_url,
                    "--rikey", &launched.rikey_hex,
                    "--rikeyid", &launched.rikey_id.to_string(),
                    "--width", &width.to_string(),
                    "--height", &height.to_string(),
                    "--fps", &fps.to_string(),
                    "--bitrate", &bitrate.to_string(),
                    "--codec-support", &launched.server_codec_mode_support.to_string(),
                    "--codec", &host.codec,
                    "--hwaccel", &host.hwaccel,
                    "--remote-os", &effective_remote_os,
                    "--lang", &ui_lang,
                    "--route", &route_badge,
                    "--route-file", &route_file.to_string_lossy(),
                    "--exit-file", &exit_file.to_string_lossy(),
                ]);
                if secondary_display {
                    cmd.args(["--fullscreen", "--secondary-display"]);
                }
                if let Some((tport, ref ttok)) = embedded_texture_args {
                    cmd.args([
                        "--texture-port",
                        &tport.to_string(),
                        "--texture-token",
                        ttok,
                    ]);
                    #[cfg(target_os = "windows")]
                    {
                        use std::os::windows::process::CommandExt;
                        cmd.creation_flags(CREATE_NO_WINDOW);
                    }
                }
                let log_file_out = fs::File::create(&stream_log_path).ok();
                let log_file_err = log_file_out.as_ref().and_then(|f| f.try_clone().ok());
                cmd.stdin(Stdio::null());
                if let Some(f) = log_file_out {
                    cmd.stdout(Stdio::from(f));
                } else {
                    cmd.stdout(Stdio::null());
                }
                if let Some(f) = log_file_err {
                    cmd.stderr(Stdio::from(f));
                } else {
                    cmd.stderr(Stdio::null());
                }
                if let Some(dir) = stream_bin.parent() {
                    cmd.current_dir(dir);
                }
                let mut child = match cmd.spawn() {
                    Ok(c) => c,
                    Err(e) => {
                        last_attempt_err = Some(format!("launch nodedeck-stream: {e}"));
                        break;
                    }
                };
                let pid = child.id();
                *self.active_stream_pid.lock().unwrap() = Some(pid);
                self.update_active_stream(session_id, |s| {
                    s.pid = Some(pid);
                });

                let mut decoded_first_frame = false;
                let mut exited_early: Option<std::process::ExitStatus> = None;
                let deadline = std::time::Instant::now() + Duration::from_millis(8500);
                while std::time::Instant::now() < deadline {
                    if cancel_flag.load(Ordering::SeqCst) {
                        break;
                    }
                    if let Ok(Some(status)) = child.try_wait() {
                        exited_early = Some(status);
                        break;
                    }
                    if let Ok(log_txt) = fs::read_to_string(&stream_log_path) {
                        if log_txt.contains("FIRST_FRAME_DECODED") {
                            decoded_first_frame = true;
                            break;
                        }
                        // If decoder is open but 4+ consecutive 1s ticks received 0 frames (e.g.
                        // Sunshine logged a delayed CLIENT DISCONNECTED right after takeover), fail
                        // fast instead of waiting out ENet's full 10s timeout so attempt 1 can recover.
                        let zero_stats = log_txt
                            .lines()
                            .filter(|l| l.contains("STATS fps=0 ") && l.contains("frames=0"))
                            .count();
                        if zero_stats >= 4 || log_txt.contains("Stream terminated by remote/network") {
                            break;
                        }
                    }
                    tokio::time::sleep(Duration::from_millis(200)).await;
                }

                // When taking over an active session, verify the stream survives the initial ~2.4s window
                // without suffering a delayed Sunshine ENet disconnect (fps=0 stall or early exit) from
                // the preempted peer's teardown before reporting success.
                let mut takeover_stalled = false;
                if decoded_first_frame && force_takeover && !cancel_flag.load(Ordering::SeqCst) {
                    let settle_deadline = std::time::Instant::now() + Duration::from_millis(2400);
                    while std::time::Instant::now() < settle_deadline {
                        if cancel_flag.load(Ordering::SeqCst) {
                            break;
                        }
                        if let Ok(Some(status)) = child.try_wait() {
                            exited_early = Some(status);
                            takeover_stalled = true;
                            break;
                        }
                        if let Ok(log_txt) = fs::read_to_string(&stream_log_path) {
                            let post_first = log_txt
                                .rfind("FIRST_FRAME_DECODED")
                                .map(|idx| &log_txt[idx..])
                                .unwrap_or(&log_txt);
                            let zero_stats = post_first
                                .lines()
                                .filter(|l| l.contains("STATS fps=0 ") && l.contains("frames=0"))
                                .count();
                            if zero_stats >= 2 || post_first.contains("Stream terminated by remote/network") {
                                takeover_stalled = true;
                                break;
                            }
                        }
                        tokio::time::sleep(Duration::from_millis(250)).await;
                    }
                }

                // ZERO FAKE SUCCESS: require a real decoded first frame (and clean post-takeover stability)
                // before accepting the stream. If attempt 0 hit a Sunshine ENet disconnect race during
                // takeover, clean it up and let attempt 1 establish a fresh healthy stream.
                if !cancel_flag.load(Ordering::SeqCst) && decoded_first_frame && !takeover_stalled && exited_early.is_none() {
                    verified_child = Some((child, pid));
                    break;
                }

                // Failed to decode any video frame or user cancelled — clean up this wedged/exited process
                if exited_early.is_none() {
                    let _ = child.kill();
                    let _ = child.wait();
                }
                if *self.active_stream_pid.lock().unwrap() == Some(pid) {
                    *self.active_stream_pid.lock().unwrap() = None;
                }
                self.update_active_stream(session_id, |s| {
                    if s.pid == Some(pid) {
                        s.pid = None;
                    }
                });

                if cancel_flag.load(Ordering::SeqCst) {
                    last_attempt_err = Some("已取消连接".to_string());
                    break;
                }

                if let Ok(raw) = fs::read_to_string(&exit_file) {
                    if let Ok(v) = serde_json::from_str::<serde_json::Value>(&raw) {
                        if v.get("remote_terminated").and_then(|b| b.as_bool()).unwrap_or(false) {
                            let code = v.get("code").and_then(|c| c.as_i64()).unwrap_or(-1) as i32;
                            let (zh, en) = explain_stream_termination(code, &host.alias);
                            last_attempt_err = Some(if ui_lang == "en" { en } else { zh });
                            continue;
                        }
                    }
                }
                let tail = fs::read_to_string(&stream_log_path)
                    .ok()
                    .map(|s| {
                        s.lines()
                            .rev()
                            .take(5)
                            .collect::<Vec<_>>()
                            .into_iter()
                            .rev()
                            .collect::<Vec<_>>()
                            .join(" | ")
                    })
                    .unwrap_or_default();
                if let Some(status) = exited_early {
                    last_attempt_err = Some(format!(
                        "远程桌面启动失败（进程退出 {}）{}",
                        status,
                        if tail.is_empty() { String::new() } else { format!(": {tail}") }
                    ));
                } else {
                    last_attempt_err = Some(format!(
                        "远程桌面（{}）已建立连接但未收到任何视频帧（UDP 47998 受阻或远端会话冲突）{}",
                        host.alias,
                        if tail.is_empty() { String::new() } else { format!(" [{tail}]") }
                    ));
                }
            }
        }

        let Some((mut child, pid)) = verified_child else {
            let td = self.take_active_stream_if(session_id).unwrap_or(ActiveStreamTeardown {
                session_id,
                pid: None,
                host_id: host.id.clone(),
                addr: addr.clone(),
                https_port: launched_https_port,
                peer_tok: gate_peer_tok.clone(),
                client_tok: gate_client_tok.clone(),
                ephemeral: is_ephemeral_init,
                enabled_vd: enabled_remote_virtual_display,
                vd_mode: vd_mode.to_string(),
                vd_placement: vd_placement.clone(),
                vd_width: width,
                vd_height: height,
                vd_fps: fps,
                enabled_privacy: enabled_remote_privacy,
                ssh_target: Some(ssh_target.clone()),
                collab_room_id: None,
                collab_server_url: None,
                collab_bearer_token: None,
                collab_guest_token: None,
                cancel_flag: Arc::clone(&cancel_flag),
                replaced_by_newer: Arc::clone(&replaced_by_newer),
                teardown_done: Arc::clone(&teardown_done),
            });
            let was_replaced = replaced_by_newer.load(Ordering::SeqCst);
            self.teardown_stream_session(&td, was_replaced, was_replaced).await;
            bail!(
                "{}",
                last_attempt_err.unwrap_or_else(|| format!("远程桌面（{}）未能成功出帧", host.alias))
            );
        };

        // Background task: seamless Zero-SSH + SSH-fallback bidirectional clipboard sync while stream runs,
        // real-time stream stall monitoring (>6s without frames/stats or abnormal exit),
        // update route file, surface forced-disconnect reason, and restore privacy/virtual display on exit.
        let initial_log_offset = fs::metadata(&stream_log_path).map(|m| m.len()).unwrap_or(0);
        {
            let mut mon = self.stream_monitor.lock().unwrap();
            mon.last_frame_at = Some(std::time::Instant::now());
            mon.stall_emitted = false;
        }
        let state_arc = Arc::clone(self);
        let host_clone = host.clone();
        let addr_clone = addr.clone();
        let exit_file_clone = exit_file.clone();
        let stream_log_watch = stream_log_path.clone();
        let vd_mode_owned = vd_mode.to_string();
        let vd_placement_clone = vd_placement.clone();
        let gate_peer_tok_clone = gate_peer_tok.clone();
        let gate_client_tok_clone = gate_client_tok.clone();
        let cancel_flag_watch = Arc::clone(&cancel_flag);
        let replaced_watch = Arc::clone(&replaced_by_newer);
        let teardown_done_watch = Arc::clone(&teardown_done);
        tokio::spawn(async move {
            let mut last_local_seq = ssh_ops::clipboard_sequence_number();
            let initial_local = tokio::task::spawn_blocking(ssh_ops::get_windows_clipboard_text)
                .await
                .ok()
                .flatten()
                .unwrap_or_default();
            let mut last_synced_hash = String::new();
            let mut last_remote_hash = String::new();
            let mut initialized_remote = false;
            let mut peer_unavailable_until = std::time::Instant::now();
            let mut exit_status: Option<std::process::ExitStatus> = None;
            let mut tick: u64 = 0;
            let mut log_offset: u64 = initial_log_offset;
            let mut last_frame_at = std::time::Instant::now();
            let mut stall_emitted = false;
            let mut last_stall_reason: Option<String> = None;

            // If user already had text on local clipboard when starting stream, push it once on start
            let initial_peer_tok = state_arc.peer_auth_token_for_host(&host_clone.id, &addr_clone);
            let initial_client_tok = state_arc.client_token_for_host(&host_clone.id, &addr_clone);
            let has_initial_peer = !initial_peer_tok.is_empty() || !initial_client_tok.is_empty();
            let has_ssh = !ssh_target.user.is_empty();
            if host_clone.clipboard_sync
                && !initial_local.is_empty()
                && initial_local.len() <= crate::peer_fs::MAX_CLIPBOARD_BYTES
                && (has_initial_peer || has_ssh)
            {
                let h = crate::peer_fs::clipboard_hash(&initial_local);
                let mut pushed = false;
                if has_initial_peer {
                    if let Ok(rh) = crate::peer_fs::peer_set_clipboard(&addr_clone, &initial_peer_tok, &initial_client_tok, &initial_local).await {
                        last_synced_hash = h.clone();
                        last_remote_hash = if rh.is_empty() { h.clone() } else { rh };
                        initialized_remote = true;
                        pushed = true;
                    } else {
                        peer_unavailable_until = std::time::Instant::now() + Duration::from_secs(30);
                    }
                }
                if !pushed && has_ssh {
                    if ssh_ops::push_remote_clipboard(&ssh_target, &initial_local).await.is_ok() {
                        last_synced_hash = h.clone();
                        last_remote_hash = h;
                        initialized_remote = true;
                    }
                }
            }

            loop {
                match child.try_wait() {
                    Ok(Some(st)) => {
                        exit_status = Some(st);
                        break;
                    }
                    Err(_) => break,
                    Ok(None) => {}
                }

                // Real-time stream stall & recovery monitor (checks incremental stream-last.log output every ~0.9s)
                if tick % 2 == 0 {
                    use std::io::{Read as _, Seek as _, SeekFrom};
                    if let Ok(mut f) = fs::File::open(&stream_log_watch) {
                        let file_len = f.metadata().map(|m| m.len()).unwrap_or(0);
                        if file_len < log_offset {
                            log_offset = 0;
                        }
                        if file_len > log_offset && f.seek(SeekFrom::Start(log_offset)).is_ok() {
                            let mut chunk = String::new();
                            if f.read_to_string(&mut chunk).is_ok() {
                                log_offset = file_len;
                                for line in chunk.lines() {
                                    match classify_stream_log_line(line) {
                                        StreamLogSignal::HealthyFrame => {
                                            last_frame_at = std::time::Instant::now();
                                            last_stall_reason = None;
                                            if let Ok(mut mon) = state_arc.stream_monitor.lock() {
                                                mon.last_frame_at = Some(last_frame_at);
                                                mon.stall_emitted = false;
                                            }
                                            if stall_emitted {
                                                stall_emitted = false;
                                                state_arc.emit_stream_recovered(
                                                    &host_clone.id,
                                                    &host_clone.alias,
                                                );
                                            }
                                        }
                                        StreamLogSignal::StallWarning(reason) => {
                                            last_stall_reason = Some(reason);
                                        }
                                        StreamLogSignal::Neutral => {}
                                    }
                                }
                            }
                        }
                    }

                    let stall_sec = last_frame_at.elapsed().as_secs();
                    if stall_sec > 6 && !stall_emitted && !cancel_flag_watch.load(Ordering::SeqCst) {
                        stall_emitted = true;
                        if let Ok(mut mon) = state_arc.stream_monitor.lock() {
                            mon.stall_emitted = true;
                        }
                        let reason = last_stall_reason.clone().unwrap_or_else(|| {
                            format!("No video frames or stats received for {stall_sec}s")
                        });
                        state_arc.emit_stream_stall(
                            &host_clone.id,
                            &host_clone.alias,
                            &reason,
                            stall_sec,
                            true,
                        );
                    }
                }

                // Update live route file for floating HUD every ~1.8s
                if tick % 4 == 0 {
                    let peers = state_arc.mesh_peers.lock().unwrap().clone();
                    if let Some(p) = match_peer_transport(
                        &peers,
                        &host_clone.virtual_ip,
                        Some(host_clone.alias.as_str()),
                    ) {
                        let badge = if addr_clone != host_clone.virtual_ip {
                            "LAN".to_string()
                        } else {
                            p.short_badge()
                        };
                        let _ = fs::write(&route_file, badge);
                    }
                }

                // Seamless bidirectional clipboard sync (Zero-SSH Peer Agent primary, SSH automatic fallback)
                let sync_enabled = state_arc
                    .hosts
                    .lock()
                    .unwrap()
                    .iter()
                    .find(|h| h.id == host_clone.id)
                    .map(|h| h.clipboard_sync)
                    .unwrap_or(host_clone.clipboard_sync);
                let peer_tok = state_arc.peer_auth_token_for_host(&host_clone.id, &addr_clone);
                let client_tok = state_arc.client_token_for_host(&host_clone.id, &addr_clone);
                let try_peer = (!peer_tok.is_empty() || !client_tok.is_empty()) && std::time::Instant::now() >= peer_unavailable_until;

                if sync_enabled && (try_peer || has_ssh) {
                    // 1. Local -> Remote push (instant sequence-number check on Windows, fast poll on Linux)
                    let cur_seq = ssh_ops::clipboard_sequence_number();
                    let should_read_local = match (cur_seq, last_local_seq) {
                        (Some(a), Some(b)) => a != b,
                        _ => true,
                    };
                    let mut pushed_this_tick = false;
                    if should_read_local {
                        last_local_seq = cur_seq;
                        if let Ok(Some(cur_local)) = tokio::task::spawn_blocking(ssh_ops::get_windows_clipboard_text).await {
                            if !cur_local.is_empty() && cur_local.len() <= crate::peer_fs::MAX_CLIPBOARD_BYTES {
                                let h = crate::peer_fs::clipboard_hash(&cur_local);
                                if h != last_synced_hash {
                                    let mut ok = false;
                                    if try_peer {
                                        match crate::peer_fs::peer_set_clipboard(&addr_clone, &peer_tok, &client_tok, &cur_local).await {
                                            Ok(rh) => {
                                                last_synced_hash = h.clone();
                                                last_remote_hash = if rh.is_empty() { h.clone() } else { rh };
                                                initialized_remote = true;
                                                ok = true;
                                            }
                                            Err(_) => {
                                                peer_unavailable_until = std::time::Instant::now() + Duration::from_secs(30);
                                            }
                                        }
                                    }
                                    if !ok && has_ssh {
                                        if ssh_ops::push_remote_clipboard(&ssh_target, &cur_local).await.is_ok() {
                                            last_synced_hash = h.clone();
                                            last_remote_hash = h;
                                            initialized_remote = true;
                                            ok = true;
                                        }
                                    }
                                    pushed_this_tick = ok;
                                }
                            }
                        }
                    }

                    // 2. Remote -> Local pull (every ~450ms over Zero-SSH Peer Agent, ~1.8s over SSH fallback)
                    if !pushed_this_tick {
                        let try_peer_now = !peer_tok.is_empty() && std::time::Instant::now() >= peer_unavailable_until;
                        if try_peer_now {
                            let since = if initialized_remote && !last_remote_hash.is_empty() {
                                Some(last_remote_hash.as_str())
                            } else {
                                None
                            };
                            match crate::peer_fs::peer_get_clipboard(&addr_clone, &peer_tok, &client_tok, since).await {
                                Ok(snap) => {
                                    if snap.empty {
                                        initialized_remote = true;
                                        last_remote_hash.clear();
                                    } else if !initialized_remote {
                                        initialized_remote = true;
                                        last_remote_hash = snap.hash;
                                    } else if snap.changed {
                                        if let Some(remote_text) = snap.text.filter(|t| !t.is_empty() && t.len() <= crate::peer_fs::MAX_CLIPBOARD_BYTES) {
                                            let h = if snap.hash.is_empty() {
                                                crate::peer_fs::clipboard_hash(&remote_text)
                                            } else {
                                                snap.hash
                                            };
                                            if h != last_remote_hash && h != last_synced_hash {
                                                let text_for_write = remote_text.clone();
                                                if tokio::task::spawn_blocking(move || ssh_ops::set_local_clipboard_text_checked(&text_for_write))
                                                    .await
                                                    .unwrap_or(false)
                                                {
                                                    last_local_seq = ssh_ops::clipboard_sequence_number();
                                                    last_synced_hash = h.clone();
                                                    last_remote_hash = h;
                                                }
                                            } else {
                                                last_remote_hash = h;
                                            }
                                        }
                                    } else if !snap.hash.is_empty() {
                                        last_remote_hash = snap.hash;
                                    }
                                }
                                Err(_) => {
                                    peer_unavailable_until = std::time::Instant::now() + Duration::from_secs(30);
                                }
                            }
                        } else if has_ssh && tick % 4 == 0 {
                            if let Ok(cur_remote) = ssh_ops::pull_remote_clipboard(&ssh_target).await {
                                if cur_remote.is_empty() {
                                    initialized_remote = true;
                                    last_remote_hash.clear();
                                } else if cur_remote.len() <= crate::peer_fs::MAX_CLIPBOARD_BYTES {
                                    let h = crate::peer_fs::clipboard_hash(&cur_remote);
                                    if !initialized_remote {
                                        initialized_remote = true;
                                        last_remote_hash = h;
                                    } else if h != last_remote_hash && h != last_synced_hash {
                                        let text_for_write = cur_remote.clone();
                                        if tokio::task::spawn_blocking(move || ssh_ops::set_local_clipboard_text_checked(&text_for_write))
                                            .await
                                            .unwrap_or(false)
                                        {
                                            last_local_seq = ssh_ops::clipboard_sequence_number();
                                            last_synced_hash = h.clone();
                                            last_remote_hash = h;
                                        }
                                    }
                                }
                            }
                        }
                    }
                }

                tick = tick.wrapping_add(1);
                tokio::time::sleep(Duration::from_millis(450)).await;
            }

            {
                let mut active_pid = state_arc.active_stream_pid.lock().unwrap();
                if *active_pid == Some(pid) {
                    *active_pid = None;
                }
            }
            {
                let mut mon = state_arc.stream_monitor.lock().unwrap();
                if mon.active_stream_host_id.as_deref() == Some(host_clone.id.as_str()) {
                    mon.active_stream_host_id = None;
                    mon.active_stream_args = None;
                }
            }
            let taken_td = state_arc.take_active_stream_if(session_id);
            let was_current_stream = taken_td.is_some();
            let was_replaced = replaced_watch.load(Ordering::SeqCst);
            let was_remote_terminated = fs::read_to_string(&exit_file_clone)
                .ok()
                .and_then(|raw| serde_json::from_str::<serde_json::Value>(&raw).ok())
                .and_then(|v| v.get("remote_terminated").and_then(|b| b.as_bool()))
                .unwrap_or(false);

            let td = taken_td.unwrap_or(ActiveStreamTeardown {
                session_id,
                pid: Some(pid),
                host_id: host_clone.id.clone(),
                addr: addr_clone.clone(),
                https_port: launched_https_port,
                peer_tok: gate_peer_tok_clone,
                client_tok: gate_client_tok_clone,
                ephemeral: is_ephemeral_init,
                enabled_vd: enabled_remote_virtual_display,
                vd_mode: vd_mode_owned,
                vd_placement: vd_placement_clone,
                vd_width: width,
                vd_height: height,
                vd_fps: fps,
                enabled_privacy: enabled_remote_privacy,
                ssh_target: Some(ssh_target),
                collab_room_id: None,
                collab_server_url: None,
                collab_bearer_token: None,
                collab_guest_token: None,
                cancel_flag: cancel_flag_watch,
                replaced_by_newer: replaced_watch,
                teardown_done: teardown_done_watch,
            });

            // P0-7 Preempt Guard: gate Sunshine /cancel, privacy(false), AND virtual_display(false)
            // on `was_current_stream && !was_replaced && !was_remote_terminated` so a preempted client
            // NEVER destroys a newer controller's virtual display or active stream!
            let skip_remote_display_restore = !was_current_stream || was_replaced || was_remote_terminated;
            let skip_ephemeral_revoke = was_replaced;
            state_arc
                .teardown_stream_session(&td, skip_remote_display_restore, skip_ephemeral_revoke)
                .await;

            // Check whether the stream was terminated by remote/network rather than user close
            if let Ok(raw) = fs::read_to_string(&exit_file_clone) {
                if let Ok(v) = serde_json::from_str::<serde_json::Value>(&raw) {
                    if v.get("remote_terminated").and_then(|b| b.as_bool()).unwrap_or(false) {
                        let code = v.get("code").and_then(|c| c.as_i64()).unwrap_or(-1) as i32;
                        let (zh, en) = explain_stream_termination(code, &host_clone.alias);
                        let now_ms = std::time::SystemTime::now()
                            .duration_since(std::time::UNIX_EPOCH)
                            .map(|d| d.as_millis() as u64)
                            .unwrap_or(1);
                        let notice = StreamExitNotice {
                            id: now_ms,
                            host_alias: host_clone.alias.clone(),
                            code,
                            message_zh: zh,
                            message_en: en.clone(),
                        };
                        *state_arc.last_stream_notice.lock().unwrap() = Some(notice.clone());
                        state_arc.emit_event(
                            "stream_notice",
                            serde_json::to_value(&notice).unwrap_or_default(),
                        );
                        if !td.cancel_flag.load(Ordering::SeqCst) && !was_replaced {
                            state_arc.emit_stream_stall(
                                &host_clone.id,
                                &host_clone.alias,
                                &en,
                                last_frame_at.elapsed().as_secs(),
                                true,
                            );
                        }
                    }
                }
            } else if let Some(st) = exit_status {
                if !st.success() && !td.cancel_flag.load(Ordering::SeqCst) && !was_replaced {
                    let code = st.code().unwrap_or(-1);
                    let now_ms = std::time::SystemTime::now()
                        .duration_since(std::time::UNIX_EPOCH)
                        .map(|d| d.as_millis() as u64)
                        .unwrap_or(1);
                    let en_msg = format!(
                        "Remote desktop ({}) exited unexpectedly (exit code {}). Check stream-last.log or reconnect.",
                        host_clone.alias, code
                    );
                    let notice = StreamExitNotice {
                        id: now_ms,
                        host_alias: host_clone.alias.clone(),
                        code,
                        message_zh: format!(
                            "远程桌面（{}）异常退出（进程退出码 {}），请查看 stream-last.log 或重试连接。",
                            host_clone.alias, code
                        ),
                        message_en: en_msg.clone(),
                    };
                    *state_arc.last_stream_notice.lock().unwrap() = Some(notice.clone());
                    state_arc.emit_event(
                        "stream_notice",
                        serde_json::to_value(&notice).unwrap_or_default(),
                    );
                    state_arc.emit_stream_stall(
                        &host_clone.id,
                        &host_clone.alias,
                        &en_msg,
                        last_frame_at.elapsed().as_secs(),
                        true,
                    );
                }
            }
        });

        let mut summary = format!("已连接 {}（{}x{} @ {}Hz · 画面已出帧）", host.alias, width, height, fps);
        if let Some(note) = bitrate_cap_note {
            summary.push_str(&format!(" · {}", note));
        }
        if !launch_warnings.is_empty() {
            summary.push_str(&format!(" · 注意：{}", launch_warnings.join("；")));
        }
        let host_os = normalize_remote_os(&remote_os_hint);
        let codec = normalize_stream_codec(&host.codec, launched_codec_support);
        let prompt_remember = self.remembered_auth.is_ephemeral_only(&auth_key_refs);
        let effective_display_mode = if secondary_display {
            "extend".to_string()
        } else if enabled_remote_virtual_display {
            if vd_mode == "extend" {
                "extend".to_string()
            } else {
                "virtual_only".to_string()
            }
        } else {
            inherited_vd_mode
        };
        Ok(PreparedStreamSession {
            ok: true,
            mode: stream_mode.to_string(),
            host_id: host.id.clone(),
            host_name: host.alias.clone(),
            host_os,
            active_ip: addr,
            width,
            height,
            fps,
            bitrate_kbps: bitrate,
            codec,
            secondary_display,
            display_mode: effective_display_mode,
            privacy_active: enabled_remote_privacy,
            message: summary,
            prompt_remember,
            native_launch: None,
        })
    }

    /// Returns the EasyTier runtime TOML and identity metadata for mobile VPN clients
    /// (`NodeDeckMeshVpnService` on Android / `NEPacketTunnelProvider` on iOS).
    pub fn mesh_runtime_config(&self) -> serde_json::Value {
        #[cfg(target_os = "ios")]
        {
            return serde_json::json!({
                "ok": true,
                "configured": false,
                "supported": false,
            });
        }
        #[cfg(not(target_os = "ios"))]
        {
        let acct = self.account.lock().unwrap().clone();
        let Some(sess) = acct else {
            return serde_json::json!({
                "ok": true,
                "configured": false,
            });
        };
        let ipv4 = if !sess.device.virtual_cidr.trim().is_empty() {
            sess.device.virtual_cidr.trim().to_string()
        } else if !sess.device.virtual_ip.trim().is_empty() {
            format!("{}/24", sess.device.virtual_ip.trim())
        } else {
            String::new()
        };
        if sess.mesh.network_name.trim().is_empty()
            || sess.mesh.network_secret.trim().is_empty()
            || sess.mesh.seed_uri.trim().is_empty()
            || ipv4.is_empty()
        {
            return serde_json::json!({
                "ok": true,
                "configured": false,
            });
        }
        let mode = nodedeck_core::mesh::MeshRoutingMode::from_str_loose(&self.settings.lock().unwrap().mesh_routing_mode);
        let toml = nodedeck_core::mesh::build_easytier_mobile_toml(&sess, mode, "nodedeck-mesh");
        serde_json::json!({
            "ok": true,
            "configured": true,
            "instance_name": "nodedeck-mesh",
            "ipv4": ipv4,
            "hostname": sess.device.device_name,
            "routing_mode": mode.as_str(),
            "toml": toml,
        })
        }
    }

    /// Queries the host's physical & virtual displays (including `active_display_id`).
    pub async fn get_host_displays(
        self: &Arc<Self>,
        host_id: &str,
    ) -> Result<crate::display_privacy::DisplayPrivacyStatus> {
        let trimmed_id = host_id.trim();
        if trimmed_id.is_empty() {
            bail!("host_id is required");
        }
        let host_opt = self
            .hosts
            .lock()
            .unwrap()
            .iter()
            .find(|h| h.id == trimmed_id)
            .cloned();
        let is_self = trimmed_id.eq_ignore_ascii_case("self")
            || host_opt.as_ref().map(|h| self.is_self_host(h)).unwrap_or(false);
        if is_self {
            let sd = self.state_dir.clone();
            return tokio::task::spawn_blocking(move || {
                crate::display_privacy::current_status(&sd, true, "")
            })
            .await
            .map_err(|e| anyhow!("{e}"));
        }
        let peer_ip = self
            .resolved_peer_address(trimmed_id)
            .ok_or_else(|| anyhow!("Host not found or no reachable address: {trimmed_id}"))?;
        let peer_tok = self.peer_auth_token_for_host(trimmed_id, &peer_ip);
        let mut client_tok = self.client_token_for_host(trimmed_id, &peer_ip);
        if !peer_tok.is_empty() && client_tok.is_empty() {
            if let Some((tok, _)) = self
                .ensure_same_account_auto_auth(trimmed_id, &peer_ip, &peer_tok)
                .await
            {
                client_tok = tok;
            }
        }
        crate::peer_fs::peer_get_display_privacy(&peer_ip, &peer_tok, &client_tok).await
    }

    /// Switches or toggles the display layout (`primary` | `extend` | `virtual_only` | `physical`)
    /// for an active or target host session via PeerFS (or local display API).
    pub async fn switch_stream_display(
        self: &Arc<Self>,
        host_id: &str,
        mode: &str,
        display_id_override: Option<&str>,
        width_override: Option<u32>,
        height_override: Option<u32>,
        fps_override: Option<u32>,
    ) -> Result<serde_json::Value> {
        let trimmed_id = host_id.trim();
        if trimmed_id.is_empty() {
            bail!("host_id is required");
        }
        let target_display_id = display_id_override
            .map(|s| s.trim())
            .filter(|s| !s.is_empty())
            .map(|s| s.to_string());
        let normalized_mode = if target_display_id.is_some()
            && (mode.trim().is_empty()
                || matches!(
                    mode.trim().to_ascii_lowercase().as_str(),
                    "physical" | "display" | "monitor"
                ))
        {
            "physical"
        } else {
            match mode.trim().to_ascii_lowercase().as_str() {
                "primary" | "off" | "disabled" => "primary",
                "extend" | "extend_virtual" | "extend-virtual" | "secondary" => "extend",
                "virtual_only" | "virtual-only" | "only_virtual" | "only-virtual" | "isolated" => "virtual_only",
                "physical" | "display" | "monitor" => {
                    if target_display_id.is_none() {
                        bail!("display_id is required when mode is 'physical'");
                    }
                    "physical"
                }
                other => bail!("Invalid display mode '{other}' (expected 'primary', 'extend', 'virtual_only', or 'physical')"),
            }
        };
        let is_physical_select = normalized_mode == "physical";
        let (enabled, vd_mode) = match normalized_mode {
            "primary" | "physical" => (false, "isolated"),
            "extend" => (true, "extend"),
            _ => (true, "isolated"),
        };

        let host_opt = self
            .hosts
            .lock()
            .unwrap()
            .iter()
            .find(|h| h.id == trimmed_id)
            .cloned();
        let is_self = trimmed_id.eq_ignore_ascii_case("self")
            || host_opt.as_ref().map(|h| self.is_self_host(h)).unwrap_or(false);

        let (default_w, default_h, default_fps, placement) = if let Some(ref h) = host_opt {
            let (rw, rh) = h.resolution_dims();
            let place = if h.extend_placement.trim().is_empty() {
                "right".to_string()
            } else {
                h.extend_placement.clone()
            };
            (rw, rh, h.fps.max(30), place)
        } else {
            let (mw, mh) = crate::display_privacy::detect_primary_monitor_dims();
            (mw.max(1280), mh.max(720), 60, "right".to_string())
        };
        let width = width_override.filter(|&v| v >= 640).unwrap_or(default_w);
        let height = height_override.filter(|&v| v >= 480).unwrap_or(default_h);
        let fps = fps_override.filter(|&v| v >= 24).unwrap_or(default_fps);

        // Preempt-guard active stream for this host BEFORE toggling remote virtual display so
        // remote Sunshine restart never triggers an accidental teardown (undoing the new virtual
        // display) or a false stall overlay. Restored cleanly if the switch fails.
        let switching_guard: Option<(u64, u64, Arc<AtomicBool>)> = {
            let mut active = self.active_stream_session.lock().unwrap();
            if let Some(ref mut s) = *active {
                if s.host_id == trimmed_id {
                    let orig_sid = s.session_id;
                    let guard_sid = self.stream_session_seq.fetch_add(1, Ordering::SeqCst) + 1;
                    s.replaced_by_newer.store(true, Ordering::SeqCst);
                    s.session_id = guard_sid;
                    Some((orig_sid, guard_sid, Arc::clone(&s.replaced_by_newer)))
                } else {
                    None
                }
            } else {
                None
            }
        };

        let switch_res: Result<crate::display_privacy::DisplayPrivacyStatus> = if is_self {
            let state_dir = self.state_dir.clone();
            if is_physical_select {
                let did = target_display_id.clone().unwrap_or_default();
                tokio::task::spawn_blocking(move || {
                    crate::display_privacy::select_physical_display(&state_dir, &did)
                })
                .await
                .map_err(|e| anyhow!("{e}"))
            } else {
                let req = crate::display_privacy::VirtualDisplayRequest {
                    enabled,
                    mode: vd_mode.to_string(),
                    placement: placement.clone(),
                    width,
                    height,
                    fps,
                    hidpi: true,
                };
                tokio::task::spawn_blocking(move || {
                    crate::display_privacy::set_virtual_display(&state_dir, req)
                })
                .await
                .map_err(|e| anyhow!("{e}"))
            }
        } else {
            match self.resolved_peer_address(trimmed_id) {
                None => Err(anyhow!("Host not found or no reachable address: {trimmed_id}")),
                Some(peer_ip) => {
                    let peer_tok = self.peer_auth_token_for_host(trimmed_id, &peer_ip);
                    let mut client_tok = self.client_token_for_host(trimmed_id, &peer_ip);
                    if !peer_tok.is_empty() && client_tok.is_empty() {
                        if let Some((tok, _)) = self
                            .ensure_same_account_auto_auth(trimmed_id, &peer_ip, &peer_tok)
                            .await
                        {
                            client_tok = tok;
                        }
                    }
                    if is_physical_select {
                        let did = target_display_id.clone().unwrap_or_default();
                        crate::peer_fs::peer_select_display(&peer_ip, &peer_tok, &client_tok, &did).await
                    } else {
                        crate::peer_fs::peer_set_virtual_display(
                            &peer_ip,
                            &peer_tok,
                            &client_tok,
                            enabled,
                            width,
                            height,
                            fps,
                            vd_mode,
                            &placement,
                            true,
                        )
                        .await
                    }
                }
            }
        };

        let st = match switch_res {
            Ok(st) if st.ok => st,
            Ok(st) => {
                if let Some((orig_sid, guard_sid, flag)) = switching_guard {
                    let mut active = self.active_stream_session.lock().unwrap();
                    if let Some(ref mut s) = *active {
                        if s.session_id == guard_sid {
                            s.session_id = orig_sid;
                            flag.store(false, Ordering::SeqCst);
                        }
                    }
                }
                let eff_w = if st.virtual_display_width > 0 { st.virtual_display_width } else { width };
                let eff_h = if st.virtual_display_height > 0 { st.virtual_display_height } else { height };
                let eff_fps = if st.virtual_display_fps > 0 { st.virtual_display_fps } else { fps };
                return Ok(serde_json::json!({
                    "ok": false,
                    "mode": normalized_mode,
                    "active": st.virtual_display_active,
                    "active_display_id": st.active_display_id,
                    "displays": st.displays,
                    "width": eff_w,
                    "height": eff_h,
                    "fps": eff_fps,
                    "virtual_display_active": st.virtual_display_active,
                    "virtual_display_mode": normalized_mode,
                    "virtual_display_width": eff_w,
                    "virtual_display_height": eff_h,
                    "virtual_display_fps": eff_fps,
                    "message": st.message,
                }));
            }
            Err(e) => {
                if let Some((orig_sid, guard_sid, flag)) = switching_guard {
                    let mut active = self.active_stream_session.lock().unwrap();
                    if let Some(ref mut s) = *active {
                        if s.session_id == guard_sid {
                            s.session_id = orig_sid;
                            flag.store(false, Ordering::SeqCst);
                        }
                    }
                }
                return Err(e);
            }
        };

        // Keep active stream teardown metadata synchronized so disconnect always cleans up accurately,
        // and gracefully stop the pre-switch local stream process so reconnect binds cleanly to the new display.
        let old_pid_to_stop: Option<u32> = {
            let mut active = self.active_stream_session.lock().unwrap();
            if let Some(ref mut s) = *active {
                if s.host_id == trimmed_id {
                    s.enabled_vd = st.virtual_display_active;
                    s.vd_mode = vd_mode.to_string();
                    if st.virtual_display_width >= 640 {
                        s.vd_width = st.virtual_display_width;
                    }
                    if st.virtual_display_height >= 480 {
                        s.vd_height = st.virtual_display_height;
                    }
                    if st.virtual_display_fps >= 24 {
                        s.vd_fps = st.virtual_display_fps;
                    }
                    s.pid.take()
                } else {
                    None
                }
            } else {
                None
            }
        };
        if let Some(old_pid) = old_pid_to_stop {
            let _ = tokio::task::spawn_blocking(move || terminate_stream_pid_gracefully(old_pid)).await;
        }
        self.emit_state_changed();

        let eff_w = if st.virtual_display_width > 0 { st.virtual_display_width } else { width };
        let eff_h = if st.virtual_display_height > 0 { st.virtual_display_height } else { height };
        let eff_fps = if st.virtual_display_fps > 0 { st.virtual_display_fps } else { fps };
        Ok(serde_json::json!({
            "ok": st.ok,
            "mode": normalized_mode,
            "active": st.virtual_display_active,
            "active_display_id": st.active_display_id,
            "displays": st.displays,
            "width": eff_w,
            "height": eff_h,
            "fps": eff_fps,
            "virtual_display_active": st.virtual_display_active,
            "virtual_display_mode": normalized_mode,
            "virtual_display_width": eff_w,
            "virtual_display_height": eff_h,
            "virtual_display_fps": eff_fps,
            "message": st.message,
        }))
    }

    /// Resolves PeerFS connection + auth credentials for remote desktop microphone passthrough.
    pub async fn resolve_remote_mic_target(
        self: &Arc<Self>,
        host_id: &str,
        sample_rate: u32,
        channels: u16,
        port_override: Option<u16>,
    ) -> Result<crate::remote_mic::RemoteMicTarget> {
        let resolved_id = {
            let t = host_id.trim();
            if !t.is_empty() {
                t.to_string()
            } else {
                self.stream_monitor
                    .lock()
                    .unwrap()
                    .active_stream_host_id
                    .clone()
                    .unwrap_or_default()
            }
        };
        if resolved_id.is_empty() {
            bail!("host_id is required");
        }

        let peer_port = port_override
            .filter(|&p| p > 0)
            .unwrap_or(crate::peer_fs::PEER_FILE_AGENT_PORT);
        let is_self = resolved_id.eq_ignore_ascii_case("self")
            || self
                .hosts
                .lock()
                .unwrap()
                .iter()
                .find(|h| h.id == resolved_id)
                .map(|h| self.is_self_host(h))
                .unwrap_or(false);

        if is_self {
            let peer_tok = self.peer_auth_token_for_host(&resolved_id, "127.0.0.1");
            let client_tok = self.client_token_for_host(&resolved_id, "127.0.0.1");
            return Ok(crate::remote_mic::RemoteMicTarget {
                host_id: resolved_id,
                peer_ip: "127.0.0.1".to_string(),
                peer_port,
                peer_token: peer_tok,
                client_token: client_tok,
                sample_rate: crate::remote_mic::clamp_sample_rate(sample_rate),
                channels: crate::remote_mic::clamp_channels(channels),
            });
        }

        let peer_ip = self
            .resolved_peer_address(&resolved_id)
            .ok_or_else(|| anyhow!("Host not found or no reachable address: {resolved_id}"))?;
        let peer_tok = self.peer_auth_token_for_host(&resolved_id, &peer_ip);
        let mut client_tok = self.client_token_for_host(&resolved_id, &peer_ip);
        if !peer_tok.is_empty() && client_tok.is_empty() {
            if let Some((tok, _)) = self
                .ensure_same_account_auto_auth(&resolved_id, &peer_ip, &peer_tok)
                .await
            {
                client_tok = tok;
            }
        }
        Ok(crate::remote_mic::RemoteMicTarget {
            host_id: resolved_id,
            peer_ip,
            peer_port,
            peer_token: peer_tok,
            client_token: client_tok,
            sample_rate: crate::remote_mic::clamp_sample_rate(sample_rate),
            channels: crate::remote_mic::clamp_channels(channels),
        })
    }

    // ---- v3.0.0 Deep Links, Accountless Guest Rooms & Cross-User Remote Collaboration ----

    pub fn enqueue_deeplink(&self, raw: &str) -> Option<nodedeck_core::ParsedInviteLink> {
        let parsed = nodedeck_core::parse_nodedeck_invite(raw)?;
        *self.pending_deeplink.lock().unwrap() = Some(parsed.clone());
        self.emit_event(
            "deeplink",
            serde_json::to_value(&parsed).unwrap_or_else(|_| serde_json::json!({ "raw": raw })),
        );
        self.trigger_window_show();
        Some(parsed)
    }

    pub fn take_pending_deeplink(&self) -> Option<nodedeck_core::ParsedInviteLink> {
        self.pending_deeplink.lock().unwrap().take()
    }

    pub fn guest_room_path(&self) -> PathBuf {
        self.state_dir.join("guest_room.json")
    }

    pub fn load_guest_room(&self) -> Option<nodedeck_core::GuestRoomSession> {
        let raw = fs::read_to_string(self.guest_room_path()).ok()?;
        serde_json::from_str(&raw).ok()
    }

    pub fn save_guest_room(&self, guest: &nodedeck_core::GuestRoomSession) -> Result<()> {
        let _ = fs::create_dir_all(&self.state_dir);
        let path = self.guest_room_path();
        fs::write(&path, serde_json::to_string_pretty(guest)?)?;
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let _ = fs::set_permissions(&path, fs::Permissions::from_mode(0o600));
        }
        self.ensure_mesh_daemon_running();
        Ok(())
    }

    pub fn clear_guest_room(&self) {
        let _ = fs::remove_file(self.guest_room_path());
    }

    pub fn default_control_plane_url(&self) -> String {
        if let Some(ref acct) = *self.account.lock().unwrap() {
            if !acct.server_url.trim().is_empty() {
                return acct.server_url.clone();
            }
        }
        nodedeck_core::DEFAULT_CONTROL_PLANE_URL.to_string()
    }

    pub fn local_device_name(&self) -> String {
        if let Some(ref acct) = *self.account.lock().unwrap() {
            if !acct.device.device_name.trim().is_empty() {
                return acct.device.device_name.clone();
            }
        }
        if let Ok(env_name) = std::env::var("NODEDECK_DEVICE_NAME") {
            let t = env_name.trim();
            if !t.is_empty() {
                return t.to_string();
            }
        }
        hostname::get()
            .ok()
            .and_then(|s| s.into_string().ok())
            .filter(|s| !s.is_empty() && !s.eq_ignore_ascii_case("localhost"))
            .unwrap_or_else(|| "NodeDeck-Device".to_string())
    }

    pub fn ensure_local_host_for_collab(&self) -> u16 {
        let st = self.inspect_local_host();
        if !st.running {
            let _ = self.start_local_host(false);
        }
        let st2 = self.inspect_local_host();
        if st2.port > 0 { st2.port } else { 47989 }
    }

    pub fn has_active_stream_for_host(&self, host_id: &str) -> bool {
        if host_id.trim().is_empty() {
            return false;
        }
        self.active_stream_session
            .lock()
            .map(|g| g.as_ref().map(|s| s.host_id == host_id).unwrap_or(false))
            .unwrap_or(false)
    }

    fn update_active_stream<F>(&self, session_id: u64, f: F)
    where
        F: FnOnce(&mut ActiveStreamTeardown),
    {
        if let Ok(mut g) = self.active_stream_session.lock() {
            if let Some(ref mut s) = *g {
                if s.session_id == session_id {
                    f(s);
                }
            }
        }
    }

    fn take_active_stream_if(&self, session_id: u64) -> Option<ActiveStreamTeardown> {
        let mut g = self.active_stream_session.lock().unwrap();
        if g.as_ref().map(|s| s.session_id) == Some(session_id) {
            g.take()
        } else {
            None
        }
    }

    async fn teardown_stream_session(
        &self,
        td: &ActiveStreamTeardown,
        skip_remote_display_restore: bool,
        skip_ephemeral_revoke: bool,
    ) {
        if td.teardown_done.swap(true, Ordering::SeqCst) {
            return;
        }

        // 0. Stop any active remote microphone passthrough targeting this session host.
        if !skip_remote_display_restore {
            let mic_matches = self
                .remote_mic
                .active_sender_target()
                .map(|t| td.host_id.is_empty() || t.host_id == td.host_id)
                .unwrap_or(false);
            if mic_matches {
                let _ = self.remote_mic.stop().await;
            }
        }

        // 1. Cancel Sunshine session first so host transitions to FREE immediately.
        if !skip_remote_display_restore && !td.addr.is_empty() {
            sunshine::cancel_session(&self.identity, &td.addr, td.https_port).await;
            if !td.host_id.is_empty() {
                if let Ok(mut ps) = self.probes.lock() {
                    if let Some(p) = ps.get_mut(&td.host_id) {
                        p.sunshine_busy = false;
                    }
                }
            }
        }

        // Resolve latest tokens (falling back to captured session tokens for logout/shutdown safety).
        let live_ptok = if !td.host_id.is_empty() {
            self.peer_auth_token_for_host(&td.host_id, &td.addr)
        } else {
            self.current_peer_auth_token()
        };
        let ptok = if !live_ptok.is_empty() {
            live_ptok
        } else {
            td.peer_tok.clone()
        };
        let live_ctok = if !td.host_id.is_empty() {
            self.client_token_for_host(&td.host_id, &td.addr)
        } else {
            String::new()
        };
        let ctok = if !live_ctok.is_empty() {
            live_ctok
        } else {
            td.client_tok.clone()
        };

        // 2. Restore remote privacy screen BEFORE revoking ephemeral auth token.
        if !skip_remote_display_restore && td.enabled_privacy {
            let mut restored = false;
            if !ptok.is_empty() && !td.addr.is_empty() {
                restored = crate::peer_fs::peer_set_privacy_screen(&td.addr, &ptok, &ctok, false)
                    .await
                    .is_ok();
            }
            if !restored {
                if let Some(ref ssh_target) = td.ssh_target {
                    if !ssh_target.user.is_empty() {
                        let _ = ssh_ops::set_privacy_screen(ssh_target, false).await;
                    }
                }
            }
        }

        // 3. Restore remote virtual display with 2 retries (up to 3 total attempts) BEFORE revoking token.
        if !skip_remote_display_restore && td.enabled_vd && !ptok.is_empty() && !td.addr.is_empty() {
            let vd_mode = if td.vd_mode.is_empty() { "isolated" } else { td.vd_mode.as_str() };
            let vd_place = if td.vd_placement.is_empty() { "right" } else { td.vd_placement.as_str() };
            for retry in 0..3 {
                if retry > 0 {
                    tokio::time::sleep(Duration::from_millis(500 * retry as u64)).await;
                }
                if crate::peer_fs::peer_set_virtual_display(
                    &td.addr,
                    &ptok,
                    &ctok,
                    false,
                    td.vd_width,
                    td.vd_height,
                    td.vd_fps,
                    vd_mode,
                    vd_place,
                    true,
                )
                .await
                .is_ok()
                {
                    break;
                }
            }
        }

        // 4. End collab session AFTER Sunshine /cancel while collab EasyTier tunnel is still up.
        if let Some(ref room_id) = td.collab_room_id {
            if let Some(ref srv) = td.collab_server_url {
                let _ = self
                    .cp
                    .end_collab(
                        srv,
                        td.collab_bearer_token.as_deref(),
                        td.collab_guest_token.as_deref(),
                        room_id,
                    )
                    .await;
            }
            self.clear_guest_room();
        }

        // 5. Revoke one-time ("仅本次") ephemeral token last (skip if replaced or active transfer exists).
        if !skip_ephemeral_revoke && !td.host_id.is_empty() {
            let keys = self.host_auth_keys(&td.host_id, &td.addr);
            let key_refs: Vec<&str> = keys.iter().map(|s| s.as_str()).collect();
            let still_ephemeral = td.ephemeral || self.remembered_auth.is_ephemeral_only(&key_refs);
            if still_ephemeral
                && self.remembered_auth.is_ephemeral_only(&key_refs)
                && !self.transfers.has_active_transfers_for_host(&td.host_id)
            {
                self.remembered_auth.remove_all(&key_refs);
                if !ptok.is_empty() && !ctok.is_empty() && !td.addr.is_empty() {
                    let _ = crate::peer_fs::peer_revoke_self(&td.addr, &ptok, &ctok).await;
                }
            }
        }
    }

    /// Gracefully stops any connecting or running stream, terminates `nodedeck-stream`,
    /// and immediately runs unified remote teardown (`cancel_session` -> `privacy(false)`
    /// -> `virtual_display(false)` -> `end_collab` -> `revoke_self`).
    pub async fn stop_active_stream(&self) {
        let (td_opt, pid_opt) = {
            let mut active = self.active_stream_session.lock().unwrap();
            let td = active.take();
            if let Some(ref s) = td {
                s.cancel_flag.store(true, Ordering::SeqCst);
            }
            let pid_from_td = td.as_ref().and_then(|s| s.pid);
            let pid_from_slot = *self.active_stream_pid.lock().unwrap();
            (td, pid_from_td.or(pid_from_slot))
        };

        if let Some(pid) = pid_opt {
            let _ = tokio::task::spawn_blocking(move || terminate_stream_pid_gracefully(pid)).await;
            let mut active_pid = self.active_stream_pid.lock().unwrap();
            if *active_pid == Some(pid) {
                *active_pid = None;
            }
        }

        if let Some(td) = td_opt {
            self.teardown_stream_session(&td, false, false).await;
        }
        // Always ensure remote microphone passthrough stops on stream stop/teardown.
        let _ = self.remote_mic.stop().await;
        {
            let mut mon = self.stream_monitor.lock().unwrap();
            mon.active_stream_host_id = None;
            mon.active_stream_args = None;
            mon.stall_emitted = false;
        }
    }

    /// Cleanly stops any active/wedged stream and relaunches the last stream session
    /// with the same parameters (`host_id`, `app_title`, `secondary_display`, `placement_override`).
    pub async fn reconnect_stream(
        self: &Arc<Self>,
        requested_host_id: Option<&str>,
    ) -> Result<(String, String)> {
        let req_id = requested_host_id
            .map(str::trim)
            .filter(|s| !s.is_empty());

        let saved_args = {
            let mon = self.stream_monitor.lock().unwrap();
            mon.active_stream_args
                .clone()
                .or_else(|| mon.last_stream_args.clone())
        };

        let target_args = match (req_id, saved_args) {
            (Some(hid), Some(prev)) if prev.host_id == hid => prev,
            (Some(hid), _) => {
                let alias = self
                    .hosts
                    .lock()
                    .unwrap()
                    .iter()
                    .find(|h| h.id == hid)
                    .map(|h| h.alias.clone())
                    .ok_or_else(|| anyhow!("Host not found: {hid}"))?;
                LastStreamLaunchArgs {
                    host_id: hid.to_string(),
                    host_name: alias,
                    app_title: None,
                    secondary_display: false,
                    placement_override: None,
                }
            }
            (None, Some(prev)) => prev,
            (None, None) => bail!("No active or previous stream session to reconnect"),
        };

        self.stop_active_stream().await;
        let msg = self
            .start_stream(
                &target_args.host_id,
                target_args.app_title.as_deref(),
                true,
                target_args.secondary_display,
                target_args.placement_override.as_deref(),
            )
            .await?;
        self.emit_stream_recovered(&target_args.host_id, &target_args.host_name);
        Ok((target_args.host_id, msg))
    }

    pub fn kill_active_stream(&self) {
        // Mark cancel_flag without prematurely wiping active_stream_pid/session ownership
        // so the stream watcher still distinguishes user-stop from replaced-by-newer-session
        // and runs Sunshine /cancel + display restore cleanly.
        let pid_opt = {
            let active = self.active_stream_session.lock().unwrap();
            if let Some(ref s) = *active {
                s.cancel_flag.store(true, Ordering::SeqCst);
            }
            let p1 = active.as_ref().and_then(|s| s.pid);
            let p2 = *self.active_stream_pid.lock().unwrap();
            p1.or(p2)
        };
        if let Some(pid) = pid_opt {
            terminate_stream_pid_gracefully(pid);
        }
    }

    /// Launches a temporary, isolated Remote Collaboration desktop stream to the Inviter Host
    /// (`10.100.x.1:<host_sunshine_http_port>`). The moment `nodedeck-stream` exits for any reason,
    /// this watcher immediately calls `POST /api/v1/collab/<id>/end`, tears down the guest session,
    /// and permanently revokes control!
    pub async fn start_collab_stream(
        self: &Arc<Self>,
        room: &nodedeck_core::CoopRoom,
        server_url: String,
        bearer_token: Option<String>,
        guest_token: Option<String>,
    ) -> Result<String> {
        let stream_bin = resolve_stream_exe()
            .ok_or_else(|| anyhow!(if cfg!(target_os = "windows") {
                "nodedeck-stream.exe not found next to NodeDeck.exe"
            } else {
                if cfg!(target_os = "macos") {
                    "nodedeck-stream not found (expected NodeDeck.app/Contents/MacOS/nodedeck-stream)"
                } else {
                    "nodedeck-stream not found (expected /opt/nodedeck/nodedeck-stream)"
                }
            }))?;

        let host_ip = room
            .host
            .as_ref()
            .map(|h| h.virtual_ip.clone())
            .filter(|s| !s.is_empty())
            .unwrap_or_else(|| {
                let prefix = room.mesh.subnet.trim_end_matches(".0/24");
                format!("{prefix}.1")
            });
        let http_port = if room.host_sunshine_http_port > 0 {
            room.host_sunshine_http_port
        } else {
            47989
        };
        let initial_https_port = http_port.saturating_sub(5).max(1);
        let host_alias = room
            .host
            .as_ref()
            .map(|h| format!("{} ({})", h.device_name, room.owner_username))
            .unwrap_or_else(|| format!("Collab {}", room.room_code));
        let host_platform = room
            .host
            .as_ref()
            .map(|h| h.platform.clone())
            .unwrap_or_else(|| "macos".to_string());

        let session_id = self.stream_session_seq.fetch_add(1, Ordering::SeqCst) + 1;
        let cancel_flag = Arc::new(AtomicBool::new(false));
        let replaced_by_newer = Arc::new(AtomicBool::new(false));
        let teardown_done = Arc::new(AtomicBool::new(false));

        let prev_session = {
            let mut active = self.active_stream_session.lock().unwrap();
            let prev = active.take();
            if let Some(ref old) = prev {
                old.cancel_flag.store(true, Ordering::SeqCst);
                if old.addr == host_ip {
                    old.replaced_by_newer.store(true, Ordering::SeqCst);
                }
            }
            *active = Some(ActiveStreamTeardown {
                session_id,
                pid: None,
                host_id: String::new(),
                addr: host_ip.clone(),
                https_port: initial_https_port,
                peer_tok: String::new(),
                client_tok: String::new(),
                ephemeral: false,
                enabled_vd: false,
                vd_mode: "none".to_string(),
                vd_placement: "right".to_string(),
                vd_width: 0,
                vd_height: 0,
                vd_fps: 0,
                enabled_privacy: false,
                ssh_target: None,
                collab_room_id: Some(room.id.clone()),
                collab_server_url: Some(server_url.clone()),
                collab_bearer_token: bearer_token.clone(),
                collab_guest_token: guest_token.clone(),
                cancel_flag: Arc::clone(&cancel_flag),
                replaced_by_newer: Arc::clone(&replaced_by_newer),
                teardown_done: Arc::clone(&teardown_done),
            });
            prev
        };
        if let Some(old) = prev_session {
            if let Some(old_pid) = old.pid {
                let _ = tokio::task::spawn_blocking(move || terminate_stream_pid_gracefully(old_pid)).await;
            }
        }

        let width: u32 = 1920;
        let height: u32 = 1080;
        let fps: u32 = 60;
        let bitrate: u32 = 10_000;
        let ui_lang = self.settings.lock().unwrap().language.clone();
        let route_badge = "Collab P2P (Isolated)".to_string();
        let route_file = self.state_dir.join("stream_route.txt");
        let _ = fs::write(&route_file, &route_badge);
        let exit_file = self.state_dir.join("stream_exit.json");
        let stream_log_path = self.state_dir.join("stream-last.log");

        // Wait for the isolated 10.100.x.1 EasyTier tunnel, perform zero-restart standard Moonlight PIN
        // pairing (approved in ~0.3s by Host's /api/pin), and launch the encrypted desktop stream!
        let my_ip = if !room.my_virtual_ip.trim().is_empty() {
            room.my_virtual_ip.trim().to_string()
        } else {
            let prefix = room.mesh.subnet.trim_end_matches(".0/24");
            format!("{prefix}.2")
        };
        let collab_pin = nodedeck_core::derive_collab_pin(
            &room.id,
            &room.mesh.network_secret,
            &my_ip,
        );
        let mut launched_opt = None;
        let mut last_err = String::new();
        let mut pin_attempts = 0u8;
        for attempt in 0..15 {
            if cancel_flag.load(Ordering::SeqCst) {
                break;
            }
            if attempt > 0 {
                for _ in 0..6 {
                    if cancel_flag.load(Ordering::SeqCst) {
                        break;
                    }
                    tokio::time::sleep(Duration::from_millis(200)).await;
                }
                if cancel_flag.load(Ordering::SeqCst) {
                    break;
                }
            }
            if let Ok(info) = sunshine::fetch_server_info(&self.identity, &host_ip, http_port, 3, true).await {
                if !info.pair_status && pin_attempts < 3 {
                    pin_attempts += 1;
                    let _ = sunshine::pair_with_pin(&self.identity, &host_ip, http_port, &collab_pin).await;
                }
            }
            if cancel_flag.load(Ordering::SeqCst) {
                break;
            }
            match sunshine::launch_stream(
                &self.identity,
                &host_ip,
                http_port,
                "Desktop",
                width,
                height,
                fps,
            )
            .await
            {
                Ok(l) => {
                    self.update_active_stream(session_id, |s| {
                        s.https_port = l.https_port;
                    });
                    launched_opt = Some(l);
                    break;
                }
                Err(e) => {
                    last_err = e.to_string();
                }
            }
        }
        let Some(launched) = launched_opt else {
            let was_cancelled = cancel_flag.load(Ordering::SeqCst);
            if let Some(td) = self.take_active_stream_if(session_id) {
                if was_cancelled {
                    self.teardown_stream_session(&td, true, true).await;
                }
            }
            if was_cancelled {
                bail!("已取消远程协助连接");
            }
            bail!(
                "无法连接临时协作桌面 ({}:{})：临时加密通道或发起人端远程桌面正在就绪中，请稍候重试 ({})",
                host_ip,
                http_port,
                last_err
            );
        };
        let effective_https_port = launched.https_port;

        if cancel_flag.load(Ordering::SeqCst) {
            if let Some(td) = self.take_active_stream_if(session_id) {
                self.teardown_stream_session(&td, false, true).await;
            }
            bail!("已取消远程协助连接");
        }

        let _ = fs::remove_file(&exit_file);
        let mut cmd = std::process::Command::new(&stream_bin);
        cmd.args([
            "--host", &launched.address,
            "--alias", &host_alias,
            "--appver", &launched.app_version,
            "--gfever", &launched.gfe_version,
            "--rtsp", &launched.rtsp_session_url,
            "--rikey", &launched.rikey_hex,
            "--rikeyid", &launched.rikey_id.to_string(),
            "--width", &width.to_string(),
            "--height", &height.to_string(),
            "--fps", &fps.to_string(),
            "--bitrate", &bitrate.to_string(),
            "--codec-support", &launched.server_codec_mode_support.to_string(),
            "--codec", "auto",
            "--hwaccel", "auto",
            "--remote-os", &host_platform,
            "--lang", &ui_lang,
            "--route", &route_badge,
            "--route-file", &route_file.to_string_lossy(),
            "--exit-file", &exit_file.to_string_lossy(),
        ]);
        let log_file_out = fs::File::create(&stream_log_path).ok();
        let log_file_err = log_file_out.as_ref().and_then(|f| f.try_clone().ok());
        cmd.stdin(Stdio::null());
        if let Some(f) = log_file_out {
            cmd.stdout(Stdio::from(f));
        } else {
            cmd.stdout(Stdio::null());
        }
        if let Some(f) = log_file_err {
            cmd.stderr(Stdio::from(f));
        } else {
            cmd.stderr(Stdio::null());
        }
        if let Some(dir) = stream_bin.parent() {
            cmd.current_dir(dir);
        }
        let mut child = match cmd.spawn() {
            Ok(c) => c,
            Err(e) => {
                // Spawn failed after Sunshine /launch succeeded -> cancel Sunshine, end collab, clear guest room!
                if let Some(td) = self.take_active_stream_if(session_id) {
                    self.teardown_stream_session(&td, false, true).await;
                } else {
                    sunshine::cancel_session(&self.identity, &host_ip, effective_https_port).await;
                    let _ = self
                        .cp
                        .end_collab(&server_url, bearer_token.as_deref(), guest_token.as_deref(), &room.id)
                        .await;
                    self.clear_guest_room();
                }
                return Err(e).context("launch collab nodedeck-stream");
            }
        };
        let pid = child.id();
        *self.active_stream_pid.lock().unwrap() = Some(pid);
        self.update_active_stream(session_id, |s| {
            s.pid = Some(pid);
        });

        // Watch child exit: the INSTANT the stream window closes, permanently end collab & lose control!
        let state_arc = Arc::clone(self);
        let room_id = room.id.clone();
        let host_ip_clone = host_ip.clone();
        tokio::spawn(async move {
            loop {
                match child.try_wait() {
                    Ok(Some(_)) | Err(_) => break,
                    Ok(None) => tokio::time::sleep(Duration::from_millis(400)).await,
                }
            }
            {
                let mut active_pid = state_arc.active_stream_pid.lock().unwrap();
                if *active_pid == Some(pid) {
                    *active_pid = None;
                }
            }
            let taken_td = state_arc.take_active_stream_if(session_id);
            let td = taken_td.unwrap_or(ActiveStreamTeardown {
                session_id,
                pid: Some(pid),
                host_id: String::new(),
                addr: host_ip_clone,
                https_port: effective_https_port,
                peer_tok: String::new(),
                client_tok: String::new(),
                ephemeral: false,
                enabled_vd: false,
                vd_mode: "none".to_string(),
                vd_placement: "right".to_string(),
                vd_width: 0,
                vd_height: 0,
                vd_fps: 0,
                enabled_privacy: false,
                ssh_target: None,
                collab_room_id: Some(room_id),
                collab_server_url: Some(server_url),
                collab_bearer_token: bearer_token,
                collab_guest_token: guest_token,
                cancel_flag,
                replaced_by_newer,
                teardown_done,
            });
            state_arc.teardown_stream_session(&td, false, true).await;
            let _ = state_arc.sync_account_now().await;
        });

        Ok(format!("已发起临时协作桌面：{host_alias}（断开窗口后自动失去控制权）"))
    }

    pub fn upsert_host_record(&self, rec: HostRecord, write_to_ssh_config: bool) -> HostRecord {
        let mut hosts = self.hosts.lock().unwrap();
        if let Some(existing) = hosts.iter_mut().find(|h| h.id == rec.id) {
            *existing = rec.clone();
        } else {
            hosts.push(rec.clone());
        }
        drop(hosts);
        self.save_hosts();

        if write_to_ssh_config && !rec.alias.is_empty() && !rec.primary_address().is_empty() {
            if let Some(home) = dirs::home_dir() {
                let cfg_path = home.join(".ssh").join("config");
                let _ = upsert_ssh_host(
                    &cfg_path,
                    &SshHost {
                        alias: rec.alias.clone(),
                        alternate_aliases: Vec::new(),
                        hostname: rec.primary_address(),
                        user: rec.ssh_user.clone(),
                        port: rec.ssh_port,
                        identity_file: rec.identity_file.clone(),
                        proxy_jump: rec.proxy_jump.clone(),
                    },
                );
            }
        }
        rec
    }

    pub fn delete_host_record(&self, host_id: &str) {
        let target = self
            .hosts
            .lock()
            .unwrap()
            .iter()
            .find(|h| h.id == host_id)
            .cloned();

        // Remove matching block(s) directly from ~/.ssh/config BEFORE deleting from self.hosts
        // so neither local SSH hosts nor edited cloud devices resurrect as zombie SSH entries on restart.
        if let Some(ref t) = target {
            if let Some(home) = dirs::home_dir() {
                let cfg_path = home.join(".ssh").join("config");
                if t.source == "account" {
                    let _ = delete_ssh_host(&cfg_path, &t.alias, &t.virtual_ip);
                } else if t.source == "ssh_config" || t.id.starts_with("ssh-") || t.source == "manual" {
                    let _ = delete_ssh_host(&cfg_path, &t.alias, &t.hostname);
                }
            }
        }

        // Stop and prune any SSH port forwards associated with this deleted host.
        let orphan_fwd_ids: Vec<String> = {
            let mut fwds = self.port_forwards.lock().unwrap();
            let ids: Vec<String> = fwds
                .iter()
                .filter(|r| r.host_id == host_id)
                .map(|r| r.id.clone())
                .collect();
            if !ids.is_empty() {
                fwds.retain(|r| r.host_id != host_id);
            }
            ids
        };
        if !orphan_fwd_ids.is_empty() {
            for fid in orphan_fwd_ids {
                self.forwards_sup.stop(&fid);
            }
            self.save_port_forwards();
        }

        self.hosts.lock().unwrap().retain(|h| h.id != host_id);
        self.probes.lock().unwrap().remove(host_id);
        self.save_hosts();
    }

    /// Deletes a host locally AND, if it is a Cloud-synced device (`source == "account"` or has `device_id`),
    /// also revokes/deletes it from the NodeDeck Control Plane so it NEVER resurrects on next sync!
    pub async fn delete_host_with_cloud_sync(&self, host_id: &str) -> Result<bool> {
        struct RevokingGuard<'a> {
            set: &'a Mutex<HashSet<String>>,
            device_id: Option<String>,
        }
        impl Drop for RevokingGuard<'_> {
            fn drop(&mut self) {
                if let Some(ref did) = self.device_id {
                    self.set.lock().unwrap().remove(did);
                }
            }
        }

        let target = self
            .hosts
            .lock()
            .unwrap()
            .iter()
            .find(|h| h.id == host_id)
            .cloned();
        let mut cloud_deleted = false;
        let mut _revoking_guard: Option<RevokingGuard<'_>> = None;

        if let Some(ref h) = target {
            if h.source == "account" || !h.device_id.trim().is_empty() {
                let acct_opt = {
                    let g = self.account.lock().unwrap();
                    g.as_ref()
                        .filter(|a| !a.token.is_empty())
                        .map(|a| (a.server_url.clone(), a.token.clone()))
                };
                if let Some((server_url, token)) = acct_opt {
                    if !h.device_id.trim().is_empty() {
                        let did = h.device_id.clone();
                        self.revoking_device_ids.lock().unwrap().insert(did.clone());
                        _revoking_guard = Some(RevokingGuard {
                            set: &self.revoking_device_ids,
                            device_id: Some(did),
                        });
                    }
                    match self
                        .cp
                        .revoke_device(&server_url, &token, &h.device_id, &h.virtual_ip, &h.alias)
                        .await
                    {
                        Ok(_) => {
                            cloud_deleted = true;
                        }
                        Err(e) if e.is_not_found() => {
                            // Already deleted on cloud (HTTP 404) — proceed to remove locally!
                            cloud_deleted = true;
                        }
                        Err(e) => {
                            return Err(e.into());
                        }
                    }
                    // Also scrub from cached account.devices so immediate snapshots don't flash it back
                    let mut g = self.account.lock().unwrap();
                    if let Some(ref mut a) = *g {
                        a.devices.retain(|d| {
                            (!h.device_id.is_empty() && d.device_id == h.device_id)
                                .then_some(false)
                                .unwrap_or_else(|| {
                                    h.virtual_ip.is_empty() || d.virtual_ip != h.virtual_ip
                                })
                        });
                        if let Ok(json_str) = serde_json::to_string_pretty(a) {
                            let _ = nodedeck_core::platform::secure_write_file(
                                &self.state_dir.join("account.json"),
                                json_str.as_bytes(),
                            );
                        }
                    }
                } else if h.source == "account" {
                    return Err(anyhow!("未登录云端账号，无法同步删除云端设备"));
                }
            }
        }
        self.delete_host_record(host_id);
        Ok(cloud_deleted)
    }

    pub async fn read_remote_encoder(&self, host_id: &str) -> Result<RemoteEncoderStatus> {
        let target = self.resolved_ssh_target(host_id)?;
        ssh_ops::fetch_remote_encoder_status(&target).await
    }

    pub async fn save_remote_encoder(&self, host_id: &str, profile: &RemoteEncoderProfile) -> Result<RemoteEncoderStatus> {
        let target = self.resolved_ssh_target(host_id)?;
        let st = ssh_ops::reconcile_remote_encoder_profile(&target, profile).await?;
        if profile.port > 0 {
            let mut hs = self.hosts.lock().unwrap();
            if let Some(rec) = hs.iter_mut().find(|h| h.id == host_id) {
                rec.http_port = profile.port;
                rec.https_port = profile.port.saturating_sub(5).max(1);
                rec.has_custom_port = profile.port != 47989;
            }
            drop(hs);
            self.save_hosts();
        }
        Ok(st)
    }

    pub fn resolved_ssh_target(&self, host_id: &str) -> Result<SshTarget> {
        let host = self
            .hosts
            .lock()
            .unwrap()
            .iter()
            .find(|h| h.id == host_id)
            .cloned()
            .ok_or_else(|| anyhow!("Host not found"))?;
        let active = self
            .probes
            .lock()
            .unwrap()
            .get(host_id)
            .map(|p| p.active_address.clone())
            .filter(|s| !s.is_empty());
        Ok(host.ssh_target(active.as_deref()))
    }

    pub fn shutdown_all(&self) {
        self.mark_shutting_down();
        // FIRST: stop any active stream and wait (bounded ~3.5s) for remote teardown
        // (cancel_session -> privacy(false) -> virtual_display(false) -> end_collab -> revoke_self)
        // while EasyTier is STILL alive!
        let has_stream = self.active_stream_session.lock().unwrap().is_some()
            || self.active_stream_pid.lock().unwrap().is_some();
        let has_mic = self.remote_mic.sender_status().active;
        if has_stream || has_mic {
            std::thread::scope(|s| {
                s.spawn(|| {
                    if let Ok(rt) = tokio::runtime::Builder::new_current_thread()
                        .enable_all()
                        .build()
                    {
                        let _ = rt.block_on(tokio::time::timeout(
                            Duration::from_millis(3500),
                            self.stop_active_stream(),
                        ));
                    } else {
                        self.kill_active_stream();
                    }
                });
            });
        }
        self.remote_mic.stop_all_sync();
        self.room_voice.stop();
        self.pty.close_all();
        self.transfers.cancel_all();
        self.forwards_sup.stop_all();
        crate::display_privacy::restore_all_on_exit(&self.state_dir);
        self.clear_guest_room();
        // LAST: stop mesh daemon after all remote teardown calls finished.
        self.stop_mesh_daemon();
    }
}

fn terminate_stream_pid_gracefully(pid: u32) {
    #[cfg(target_os = "windows")]
    {
        use std::os::windows::process::CommandExt;
        // First send graceful WM_CLOSE (`taskkill /PID` without `/F`) so nodedeck-stream.exe
        // releases cursor/keys, stops Moonlight connection, and writes exit metadata cleanly.
        let _ = std::process::Command::new("taskkill")
            .args(["/PID", &pid.to_string()])
            .creation_flags(CREATE_NO_WINDOW)
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .status();
        let deadline = std::time::Instant::now() + Duration::from_millis(600);
        while std::time::Instant::now() < deadline {
            let alive = std::process::Command::new("tasklist")
                .args(["/FI", &format!("PID eq {pid}"), "/NH"])
                .creation_flags(CREATE_NO_WINDOW)
                .stdin(Stdio::null())
                .output()
                .map(|o| String::from_utf8_lossy(&o.stdout).contains(&pid.to_string()))
                .unwrap_or(false);
            if !alive {
                return;
            }
            std::thread::sleep(Duration::from_millis(120));
        }
        let _ = std::process::Command::new("taskkill")
            .args(["/F", "/PID", &pid.to_string()])
            .creation_flags(CREATE_NO_WINDOW)
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .status();
    }
    #[cfg(not(target_os = "windows"))]
    {
        let _ = std::process::Command::new("kill")
            .args(["-TERM", &pid.to_string()])
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .status();
        let deadline = std::time::Instant::now() + Duration::from_millis(600);
        while std::time::Instant::now() < deadline {
            let alive = std::process::Command::new("kill")
                .args(["-0", &pid.to_string()])
                .stdin(Stdio::null())
                .stdout(Stdio::null())
                .stderr(Stdio::null())
                .status()
                .map(|s| s.success())
                .unwrap_or(false);
            if !alive {
                return;
            }
            std::thread::sleep(Duration::from_millis(100));
        }
        let _ = std::process::Command::new("kill")
            .args(["-KILL", &pid.to_string()])
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .status();
    }
}

fn explain_stream_termination(error_code: i32, alias: &str) -> (String, String) {
    match error_code {
        0 => (
            format!("远程桌面（{alias}）已被远端结束：可能被其他设备接管连接，或远端桌面服务已停止/重启。"),
            format!("Remote desktop ({alias}) ended by host: another device may have taken over the session, or the remote host stopped/restarted."),
        ),
        -1 => (
            format!("远程桌面（{alias}）控制通道已断开：可能是网络波动、组网重连，或会话被其他设备抢占。"),
            format!("Remote desktop ({alias}) lost control connection: network drop, mesh reconnect, or session taken over by another device."),
        ),
        -100 => (
            format!("远程桌面（{alias}）未收到视频流数据（UDP 47998 可能被防火墙拦截或丢包严重，错误码 -100）。"),
            format!("Remote desktop ({alias}) received no video traffic (UDP 47998 blocked or severe packet loss, error -100)."),
        ),
        -101 => (
            format!("远程桌面（{alias}）未能解出完整视频帧（中继拥塞或远端无可用显示器/编码器异常，错误码 -101），建议降低分辨率或帧率。"),
            format!("Remote desktop ({alias}) received no decodable video frame (relay congestion or remote display/encoder issue, error -101). Try lowering resolution or FPS."),
        ),
        -102 => (
            format!("远程桌面（{alias}）在建立画面后意外中止（编码器异常、无可用屏幕或会话被抢占，错误码 -102）。"),
            format!("Remote desktop ({alias}) terminated right after start (encoder error, no display, or preempted, error -102)."),
        ),
        -103 => (
            format!("远程桌面（{alias}）已退出：远端正在播放受 DRM 版权保护内容，系统禁止捕获（错误码 -103）。"),
            format!("Remote desktop ({alias}) stopped: host is displaying DRM-protected content (error -103)."),
        ),
        -104 => (
            format!("远程桌面（{alias}）视频帧格式转换失败（建议在远端切换编码器或关闭 HDR，错误码 -104）。"),
            format!("Remote desktop ({alias}) frame conversion failed (try switching encoder or disabling HDR on host, error -104)."),
        ),
        _ => (
            format!("远程桌面（{alias}）意外中断（错误码 {error_code}），请检查网络或远端主机状态后重连。"),
            format!("Remote desktop ({alias}) terminated unexpectedly (error {error_code}). Check network or host status and reconnect."),
        ),
    }
}

fn resolve_sibling_exe(name: &str) -> Option<PathBuf> {
    let exe_dir = std::env::current_exe().ok()?.parent()?.to_path_buf();
    for cand in [exe_dir.join(name), exe_dir.join("bin").join(name)] {
        if cand.is_file() {
            return Some(cand);
        }
    }
    None
}

fn normalize_remote_os(raw: &str) -> String {
    let low = raw.trim().to_ascii_lowercase();
    if low.contains("mac") || low.contains("darwin") {
        "macos".to_string()
    } else if low.contains("win") {
        "windows".to_string()
    } else if low.contains("linux")
        || low.contains("ubuntu")
        || low.contains("debian")
        || low.contains("fedora")
        || low.contains("arch")
    {
        "linux".to_string()
    } else if low.is_empty() {
        "linux".to_string()
    } else {
        low
    }
}

fn normalize_stream_codec(pref: &str, server_codec_mode_support: i32) -> String {
    match pref.trim().to_ascii_lowercase().as_str() {
        "hevc" | "h265" | "h.265" => "hevc".to_string(),
        "h264" | "h.264" | "avc" => "h264".to_string(),
        "av1" => "av1".to_string(),
        _ => {
            if (server_codec_mode_support & 0x0100) != 0 || server_codec_mode_support == 0 {
                "hevc".to_string()
            } else {
                "h264".to_string()
            }
        }
    }
}

fn stream_binary_supports_texture_port(bin: &Path) -> bool {
    #[cfg(any(target_os = "macos", target_os = "windows", target_os = "linux"))]
    {
        let mut cmd = std::process::Command::new(bin);
        cmd.arg("--help")
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped());
        if let Some(dir) = bin.parent() {
            cmd.current_dir(dir);
        }
        #[cfg(target_os = "windows")]
        {
            use std::os::windows::process::CommandExt;
            cmd.creation_flags(CREATE_NO_WINDOW);
        }
        if let Ok(out) = cmd.output() {
            let stdout = String::from_utf8_lossy(&out.stdout);
            let stderr = String::from_utf8_lossy(&out.stderr);
            return stdout.contains("--texture-port") || stderr.contains("--texture-port");
        }
        false
    }
    #[cfg(not(any(target_os = "macos", target_os = "windows", target_os = "linux")))]
    {
        let _ = bin;
        false
    }
}

fn resolve_stream_exe() -> Option<PathBuf> {
    #[cfg(target_os = "windows")]
    {
        resolve_sibling_exe("nodedeck-stream.exe")
    }
    #[cfg(target_os = "macos")]
    {
        if let Some(p) = resolve_sibling_exe("nodedeck-stream") {
            return Some(p);
        }
        let mut cands = Vec::new();
        if let Some(exe_dir) = std::env::current_exe()
            .ok()
            .and_then(|p| p.parent().map(Path::to_path_buf))
        {
            if let Some(contents) = exe_dir.parent() {
                cands.push(contents.join("MacOS").join("nodedeck-stream"));
                cands.push(contents.join("Helpers").join("nodedeck-stream"));
            }
        }
        if let Ok(cwd) = std::env::current_dir() {
            cands.push(cwd.join(".build").join("release").join("nodedeck-stream"));
            cands.push(cwd.join(".build").join("debug").join("nodedeck-stream"));
        }
        cands.push(PathBuf::from("/Applications/NodeDeck.app/Contents/MacOS/nodedeck-stream"));
        cands.push(PathBuf::from("/Applications/NodeDeck.app/Contents/Helpers/nodedeck-stream"));
        cands.push(PathBuf::from("/opt/nodedeck/nodedeck-stream"));
        cands.push(PathBuf::from("/usr/local/bin/nodedeck-stream"));
        cands.into_iter().find(|p| p.is_file())
    }
    #[cfg(all(not(target_os = "windows"), not(target_os = "macos")))]
    {
        resolve_sibling_exe("nodedeck-stream").or_else(|| {
            for p in [
                PathBuf::from("/opt/nodedeck/nodedeck-stream"),
                PathBuf::from("/usr/local/bin/nodedeck-stream"),
            ] {
                if p.is_file() {
                    return Some(p);
                }
            }
            None
        })
    }
}

fn resolve_mesh_daemon_exe() -> Option<PathBuf> {
    // Prefer self-invocation via the unified multi-mode `nodedeck-engine` binary
    // (`nodedeck-engine --state-dir <dir> daemon`), eliminating a separate mesh-daemon binary.
    if let Ok(exe) = std::env::current_exe() {
        let is_nodedeck_engine = exe
            .file_stem()
            .and_then(|s| s.to_str())
            .map(|s| s.eq_ignore_ascii_case("nodedeck-engine"))
            .unwrap_or(false);
        if is_nodedeck_engine && exe.is_file() {
            return Some(exe);
        }
    }
    #[cfg(target_os = "windows")]
    {
        resolve_sibling_exe("nodedeck-engine.exe")
            .or_else(|| resolve_sibling_exe("nodedeck-mesh-daemon.exe"))
    }
    #[cfg(target_os = "macos")]
    {
        if let Some(p) = resolve_sibling_exe("nodedeck-engine")
            .or_else(|| resolve_sibling_exe("nodedeck-mesh-daemon"))
        {
            return Some(p);
        }
        let mut cands = Vec::new();
        if let Some(exe_dir) = std::env::current_exe()
            .ok()
            .and_then(|p| p.parent().map(Path::to_path_buf))
        {
            if let Some(contents) = exe_dir.parent() {
                cands.push(contents.join("MacOS").join("nodedeck-engine"));
                cands.push(contents.join("MacOS").join("nodedeck-mesh-daemon"));
                cands.push(contents.join("Helpers").join("nodedeck-mesh-daemon"));
            }
        }
        cands.push(PathBuf::from("/Applications/NodeDeck.app/Contents/Helpers/nodedeck-mesh-daemon"));
        cands.push(PathBuf::from("/Applications/NodeDeck.app/Contents/MacOS/nodedeck-mesh-daemon"));
        cands.push(PathBuf::from("/opt/nodedeck/nodedeck-mesh-daemon"));
        cands.push(PathBuf::from("/usr/local/bin/nodedeck-mesh-daemon"));
        cands.into_iter().find(|p| p.is_file())
    }
    #[cfg(all(not(target_os = "windows"), not(target_os = "macos")))]
    {
        resolve_sibling_exe("nodedeck-mesh-daemon").or_else(|| {
            for p in [
                PathBuf::from("/opt/nodedeck/nodedeck-mesh-daemon"),
                PathBuf::from("/usr/local/bin/nodedeck-mesh-daemon"),
            ] {
                if p.is_file() {
                    return Some(p);
                }
            }
            None
        })
    }
}

fn resolve_local_host_exe() -> Option<PathBuf> {
    #[cfg(target_os = "windows")]
    {
        nodedeck_core::platform::windows::resolve_host_executable()
    }
    #[cfg(target_os = "macos")]
    {
        nodedeck_core::platform::macos::find_sunshine_bin()
    }
    #[cfg(all(not(target_os = "windows"), not(target_os = "macos")))]
    {
        let mut cands = Vec::new();
        if let Some(exe_dir) = std::env::current_exe().ok().and_then(|p| p.parent().map(Path::to_path_buf)) {
            cands.push(exe_dir.join("host").join("bin").join("nodedeck-host"));
            cands.push(exe_dir.join("nodedeck-host"));
        }
        cands.push(PathBuf::from("/opt/nodedeck/host/bin/nodedeck-host"));
        cands.push(PathBuf::from("/usr/local/bin/nodedeck-host"));
        cands.push(PathBuf::from("/usr/bin/sunshine"));
        cands.push(PathBuf::from("/usr/local/bin/sunshine"));
        cands.into_iter().find(|p| p.is_file())
    }
}

fn default_device_name() -> String {
    if let Ok(env_name) = std::env::var("NODEDECK_DEVICE_NAME") {
        let trimmed = env_name.trim();
        if !trimmed.is_empty() {
            return trimmed.to_string();
        }
    }
    hostname::get()
        .ok()
        .and_then(|s| s.into_string().ok())
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty() && !s.eq_ignore_ascii_case("localhost"))
        .unwrap_or_else(|| match current_platform_name() {
            "windows" => "Windows-PC".to_string(),
            "macos" => "Mac".to_string(),
            "android" => "Android".to_string(),
            "ios" => "iOS".to_string(),
            _ => "Linux-Host".to_string(),
        })
}

fn get_or_create_device_id(state_dir: &Path, device_name: &str) -> String {
    let id_file = state_dir.join("device_id");
    if let Ok(existing) = fs::read_to_string(&id_file) {
        let trimmed = existing.trim();
        if !trimmed.is_empty() {
            return trimmed.to_string();
        }
    }
    let clean: String = device_name
        .chars()
        .map(|c| if c.is_ascii_alphanumeric() || c == '-' { c.to_ascii_lowercase() } else { '-' })
        .collect();
    let suffix: u32 = rand::random();
    let prefix = current_platform_name();
    let id = format!("{prefix}-{clean}-{suffix:08x}");
    let _ = fs::write(id_file, &id);
    id
}

fn merge_legacy_sunshine_hosts(state_dir: &Path, hosts: &mut Vec<HostRecord>) {
    let legacy_path = state_dir.join("sunshine-hosts.json");
    let Ok(raw) = fs::read_to_string(&legacy_path) else { return };
    let Ok(val) = serde_json::from_str::<serde_json::Value>(&raw) else { return };
    let entries: Vec<serde_json::Value> = if let Some(obj) = val.as_object() {
        obj.values().cloned().collect()
    } else if let Some(arr) = val.as_array() {
        arr.clone()
    } else {
        return;
    };
    for item in entries {
        let alias = item.get("hostAlias").or_else(|| item.get("serverName")).and_then(|v| v.as_str()).unwrap_or("").trim();
        let addr = item.get("address").and_then(|v| v.as_str()).unwrap_or("").trim();
        if alias.is_empty() && addr.is_empty() {
            continue;
        }
        let http_port = item.get("httpPort").and_then(|v| v.as_u64()).unwrap_or(47989) as u16;
        let https_port = item.get("httpsPort").and_then(|v| v.as_u64()).unwrap_or(http_port.saturating_sub(5).max(1) as u64) as u16;
        if let Some(existing) = hosts.iter_mut().find(|h| {
            (!alias.is_empty() && h.alias.eq_ignore_ascii_case(alias))
                || (!addr.is_empty() && (h.hostname == addr || h.virtual_ip == addr))
        }) {
            if http_port != 47989 && !existing.has_custom_port {
                existing.http_port = http_port;
                existing.https_port = https_port;
                existing.has_custom_port = true;
            }
        }
    }
}

fn merge_ssh_config_hosts(hosts: &mut Vec<HostRecord>) {
    let Some(home) = dirs::home_dir() else { return };
    let cfg_path = home.join(".ssh").join("config");
    let Ok(raw) = fs::read_to_string(&cfg_path) else { return };
    merge_ssh_config_hosts_from_str(&raw, hosts);
}

fn merge_ssh_config_hosts_from_str(raw: &str, hosts: &mut Vec<HostRecord>) {
    for sh in parse_ssh_config(raw) {
        if let Some(existing) = hosts.iter_mut().find(|h| {
            h.alias.eq_ignore_ascii_case(&sh.alias)
                || (!sh.hostname.is_empty()
                    && (h.hostname == sh.hostname || h.virtual_ip == sh.hostname))
        }) {
            if existing.ssh_user.is_empty() && !sh.user.is_empty() {
                existing.ssh_user = sh.user;
            }
            if (existing.ssh_port == 0 || existing.ssh_port == 22) && sh.port > 0 && sh.port != 22 {
                existing.ssh_port = sh.port;
            }
            if existing.identity_file.is_empty() && !sh.identity_file.is_empty() {
                existing.identity_file = sh.identity_file;
            }
            if existing.proxy_jump.is_empty() && !sh.proxy_jump.is_empty() {
                existing.proxy_jump = sh.proxy_jump;
            }
        } else {
            hosts.push(HostRecord {
                id: format!("ssh-{}", sh.alias.to_lowercase()),
                alias: sh.alias,
                hostname: sh.hostname,
                virtual_ip: String::new(),
                lan_ip: String::new(),
                lan_ips: Vec::new(),
                mac_addresses: Vec::new(),
                ssh_user: sh.user,
                ssh_port: sh.port,
                ssh_password: String::new(),
                identity_file: sh.identity_file,
                proxy_jump: sh.proxy_jump,
                http_port: 47989,
                https_port: 47984,
                has_custom_port: false,
                pinned: false,
                source: "ssh_config".into(),
                device_id: String::new(),
                platform: "linux".into(),
                resolution: default_res(),
                fps: default_fps(),
                codec: default_codec(),
                hwaccel: default_hwaccel(),
                auto_bitrate: true,
                custom_bitrate_kbps: default_bitrate(),
                clipboard_sync: true,
                privacy_screen: false,
                virtual_display: false,
                match_client_aspect: true,
                extend_placement: "right".into(),
                recent_vscode_paths: Vec::new(),
            });
        }
    }
}

fn merge_account_devices(hosts: &mut Vec<HostRecord>, acct: &AccountSession) {
    let my_id = &acct.device.device_id;
    let my_ip = &acct.device.virtual_ip;

    // 1. Strictly reconcile cloud-synced hosts (`source == "account"`):
    //    Remove any stale account host that no longer belongs to the current account's device list
    //    (e.g. after switching accounts or deleting a device from another client), AND never keep
    //    a stale record that collides with this device's own ID or virtual IP.
    let valid_peer_ids: HashSet<&str> = acct
        .devices
        .iter()
        .filter(|d| {
            !d.device_id.is_empty()
                && d.device_id != *my_id
                && (my_ip.is_empty() || d.virtual_ip != *my_ip)
        })
        .map(|d| d.device_id.as_str())
        .collect();
    hosts.retain(|h| {
        if h.source != "account" {
            return true;
        }
        if h.device_id.is_empty() || h.device_id == *my_id {
            return false;
        }
        if !my_ip.is_empty() && h.virtual_ip == *my_ip {
            return false;
        }
        valid_peer_ids.contains(h.device_id.as_str())
    });

    // 2. Upsert each peer device belonging to the current account.
    for dev in &acct.devices {
        if dev.device_id == *my_id || (!my_ip.is_empty() && dev.virtual_ip == *my_ip) {
            continue;
        }
        // Match cloud-synced records STRICTLY by device_id so a reused 10.99.0.x IP in a
        // different account can never inherit another user's hostname/alias.
        // Non-account (non-ssh_config) entries match by device_id or exact virtual_ip/hostname —
        // NEVER solely by alias (prevents deleting a local host from accidentally revoking a cloud device).
        // Duplicate `source == "ssh_config"` entries targeting the same mesh virtual_ip are folded in Step 3.
        let matched_idx = hosts
            .iter()
            .position(|h| h.source == "account" && !dev.device_id.is_empty() && h.device_id == dev.device_id)
            .or_else(|| {
                hosts.iter().position(|h| {
                    h.source != "account"
                        && h.source != "ssh_config"
                        && ((!dev.device_id.is_empty() && h.device_id == dev.device_id)
                            || (!dev.virtual_ip.is_empty()
                                && (h.virtual_ip == dev.virtual_ip || h.hostname == dev.virtual_ip)))
                })
            });
        if let Some(idx) = matched_idx {
            let existing = &mut hosts[idx];
            existing.device_id = dev.device_id.clone();
            if existing.source == "account" && !dev.device_name.is_empty() {
                existing.alias = dev.device_name.clone();
            }
            existing.virtual_ip = dev.virtual_ip.clone();
            if existing.hostname.is_empty() || existing.source == "account" {
                existing.hostname = dev.virtual_ip.clone();
            }
            if existing.ssh_user.is_empty() && !dev.ssh_user.is_empty() {
                existing.ssh_user = dev.ssh_user.clone();
            }
            if !existing.has_custom_port && dev.sunshine_http_port > 0 {
                existing.http_port = dev.sunshine_http_port;
                existing.https_port = dev.sunshine_https_port;
            }
            let clean_lan_ips: Vec<String> = dev
                .lan_ips
                .iter()
                .map(|s| s.trim().to_string())
                .filter(|s| !s.is_empty() && !is_unusable_remote_lan_ip(s))
                .collect();
            if !clean_lan_ips.is_empty() {
                existing.lan_ips = clean_lan_ips.clone();
                if existing.lan_ip.is_empty()
                    || is_unusable_remote_lan_ip(&existing.lan_ip)
                    || (existing.source == "account"
                        && !clean_lan_ips.iter().any(|ip| ip == &existing.lan_ip))
                {
                    existing.lan_ip = clean_lan_ips[0].clone();
                }
            } else if is_unusable_remote_lan_ip(&existing.lan_ip) {
                existing.lan_ip.clear();
                existing.lan_ips.retain(|ip| !is_unusable_remote_lan_ip(ip));
            }
            let mut merged_macs = existing.mac_addresses.clone();
            merged_macs.extend(dev.mac_addresses.iter().cloned());
            if !existing.lan_ips.is_empty() {
                merged_macs.extend(lookup_arp_mac_for_ips(&existing.lan_ips));
            }
            existing.mac_addresses = normalize_mac_list(&merged_macs);
            existing.platform = dev.platform.clone();
        } else {
            let mut initial_macs = dev.mac_addresses.clone();
            if !dev.lan_ips.is_empty() {
                initial_macs.extend(lookup_arp_mac_for_ips(&dev.lan_ips));
            }
            let initial_macs = normalize_mac_list(&initial_macs);
            hosts.push(HostRecord {
                id: if dev.device_id.is_empty() {
                    format!("dev-{}", dev.device_name.to_lowercase())
                } else {
                    dev.device_id.clone()
                },
                alias: dev.device_name.clone(),
                hostname: dev.virtual_ip.clone(),
                virtual_ip: dev.virtual_ip.clone(),
                lan_ip: dev.lan_ips.first().cloned().unwrap_or_default(),
                lan_ips: dev.lan_ips.clone(),
                mac_addresses: initial_macs,
                ssh_user: dev.ssh_user.clone(),
                ssh_port: if dev.ssh_port > 0 { dev.ssh_port } else { 22 },
                ssh_password: String::new(),
                identity_file: String::new(),
                proxy_jump: String::new(),
                http_port: if dev.sunshine_http_port > 0 { dev.sunshine_http_port } else { 47989 },
                https_port: if dev.sunshine_https_port > 0 { dev.sunshine_https_port } else { 47984 },
                has_custom_port: false,
                pinned: false,
                source: "account".into(),
                device_id: dev.device_id.clone(),
                platform: dev.platform.clone(),
                resolution: default_res(),
                fps: default_fps(),
                codec: default_codec(),
                hwaccel: default_hwaccel(),
                auto_bitrate: true,
                custom_bitrate_kbps: default_bitrate(),
                clipboard_sync: true,
                privacy_screen: false,
                virtual_display: false,
                match_client_aspect: true,
                extend_placement: "right".into(),
                recent_vscode_paths: Vec::new(),
            });
        }
    }

    // 3. Fold & remove any duplicate `source == "ssh_config"` host whose hostname matches
    //    an active `source == "account"` host's `virtual_ip` (e.g. `ssh-mac (10.99.0.10)` folded
    //    into `mac-primary (10.99.0.10, Dev-MacBook)`), preserving SSH credentials/options.
    let mut dup_indices: Vec<usize> = Vec::new();
    let ssh_dups: Vec<(usize, String, String, u16, String, String)> = hosts
        .iter()
        .enumerate()
        .filter(|(_, h)| h.source == "ssh_config" && !h.hostname.trim().is_empty())
        .map(|(i, h)| {
            (
                i,
                h.hostname.trim().to_string(),
                h.ssh_user.clone(),
                h.ssh_port,
                h.identity_file.clone(),
                h.proxy_jump.clone(),
            )
        })
        .collect();
    for (idx, ssh_host, ssh_user, ssh_port, identity_file, proxy_jump) in ssh_dups {
        if let Some(acct_host) = hosts.iter_mut().find(|h| {
            h.source == "account" && !h.virtual_ip.is_empty() && h.virtual_ip == ssh_host
        }) {
            if acct_host.ssh_user.is_empty() && !ssh_user.is_empty() {
                acct_host.ssh_user = ssh_user;
            }
            if (acct_host.ssh_port == 0 || acct_host.ssh_port == 22) && ssh_port > 0 && ssh_port != 22 {
                acct_host.ssh_port = ssh_port;
            }
            if acct_host.identity_file.is_empty() && !identity_file.is_empty() {
                acct_host.identity_file = identity_file;
            }
            if acct_host.proxy_jump.is_empty() && !proxy_jump.is_empty() {
                acct_host.proxy_jump = proxy_jump;
            }
            dup_indices.push(idx);
        }
    }
    if !dup_indices.is_empty() {
        dup_indices.sort_unstable();
        for idx in dup_indices.into_iter().rev() {
            hosts.remove(idx);
        }
    }
}

#[cfg(target_os = "windows")]
fn to_wide_null(s: &str) -> Vec<u16> {
    use std::os::windows::ffi::OsStrExt;
    std::ffi::OsStr::new(s)
        .encode_wide()
        .chain(std::iter::once(0))
        .collect()
}

#[cfg(target_os = "windows")]
fn is_process_elevated() -> bool {
    unsafe { windows_sys::Win32::UI::Shell::IsUserAnAdmin() != 0 }
}

#[cfg(target_os = "windows")]
fn launch_elevated_hidden(exe: &Path, params: &str, work_dir: &Path) -> bool {
    use windows_sys::Win32::UI::Shell::ShellExecuteW;
    use windows_sys::Win32::UI::WindowsAndMessaging::SW_HIDE;
    let verb = to_wide_null("runas");
    let file = to_wide_null(&exe.to_string_lossy());
    let args = to_wide_null(params);
    let dir = to_wide_null(&work_dir.to_string_lossy());
    let ret = unsafe {
        ShellExecuteW(
            std::ptr::null_mut(),
            verb.as_ptr(),
            file.as_ptr(),
            args.as_ptr(),
            dir.as_ptr(),
            SW_HIDE,
        )
    };
    (ret as isize) > 32
}

/// Elevates `exe` with UAC (`runas`) completely hidden (`SW_HIDE`, zero blue PowerShell window)
/// and waits up to `timeout_ms` for completion, returning its exit code.
#[cfg(target_os = "windows")]
fn run_elevated_hidden_wait(
    exe: &Path,
    params: &str,
    work_dir: &Path,
    timeout_ms: u32,
) -> Result<u32> {
    use windows_sys::Win32::Foundation::{CloseHandle, WAIT_OBJECT_0, WAIT_TIMEOUT};
    use windows_sys::Win32::System::Threading::{GetExitCodeProcess, WaitForSingleObject};
    use windows_sys::Win32::UI::Shell::{ShellExecuteExW, SEE_MASK_NOCLOSEPROCESS, SHELLEXECUTEINFOW};
    use windows_sys::Win32::UI::WindowsAndMessaging::SW_HIDE;

    let verb = to_wide_null("runas");
    let file = to_wide_null(&exe.to_string_lossy());
    let args = to_wide_null(params);
    let dir = to_wide_null(&work_dir.to_string_lossy());

    let mut sei: SHELLEXECUTEINFOW = unsafe { std::mem::zeroed() };
    sei.cbSize = std::mem::size_of::<SHELLEXECUTEINFOW>() as u32;
    sei.fMask = SEE_MASK_NOCLOSEPROCESS;
    sei.lpVerb = verb.as_ptr();
    sei.lpFile = file.as_ptr();
    sei.lpParameters = args.as_ptr();
    sei.lpDirectory = dir.as_ptr();
    sei.nShow = SW_HIDE;

    let ok = unsafe { ShellExecuteExW(&mut sei) };
    if ok == 0 {
        bail!("UAC 管理员授权被取消或启动失败");
    }
    if sei.hProcess.is_null() {
        return Ok(0);
    }
    let wait_rc = unsafe { WaitForSingleObject(sei.hProcess, timeout_ms) };
    let mut exit_code: u32 = 0;
    if wait_rc == WAIT_OBJECT_0 {
        unsafe { GetExitCodeProcess(sei.hProcess, &mut exit_code) };
    }
    unsafe { CloseHandle(sei.hProcess) };
    if wait_rc == WAIT_TIMEOUT {
        bail!("管理员配置脚本执行超时");
    }
    Ok(exit_code)
}

/// China-friendly silent downloader for official Microsoft-signed Win32-OpenSSH MSI.
/// Tries domestic CDN mirrors first (EdgeOne / HK / gh-proxy), then direct GitHub,
/// verifying exact pinned SHA-256 before ever passing the MSI to `msiexec /qn`.
#[cfg(target_os = "windows")]
async fn download_windows_openssh_msi(state_dir: &Path) -> Result<(PathBuf, String)> {
    use sha2::{Digest, Sha256};
    use std::io::Write;

    let arch_env = std::env::var("PROCESSOR_ARCHITEW6432")
        .or_else(|_| std::env::var("PROCESSOR_ARCHITECTURE"))
        .unwrap_or_default()
        .to_ascii_uppercase();
    let (file_name, expected_sha) = if arch_env.contains("ARM64") {
        (
            "OpenSSH-ARM64-v10.4.0.0.msi",
            "75fa139d8975eedb706d9180f454e2148af09d417692825f383fe00610b00e21",
        )
    } else {
        (
            "OpenSSH-Win64-v10.4.0.0.msi",
            "788d8643464a01eb63640a2fd746f9ed23d106b5a901a35f88dc8cd40e446ac9",
        )
    };
    let origin_url = format!(
        "https://github.com/PowerShell/Win32-OpenSSH/releases/download/10.4.0.0p1-Preview/{file_name}"
    );

    let cache_dir = state_dir.join("openssh-cache");
    fs::create_dir_all(&cache_dir).context("create openssh-cache directory")?;
    let dest_path = cache_dir.join(file_name);

    // Reuse cached MSI if SHA-256 already matches
    if let Ok(bytes) = fs::read(&dest_path) {
        let actual = hex::encode(Sha256::digest(&bytes));
        if actual.eq_ignore_ascii_case(expected_sha) {
            return Ok((dest_path, "local-cache".to_string()));
        }
        let _ = fs::remove_file(&dest_path);
    }

    let client = reqwest::Client::builder()
        .connect_timeout(Duration::from_secs(8))
        .timeout(Duration::from_secs(45))
        .user_agent("NodeDeck/4.0")
        .build()
        .context("build reqwest client for OpenSSH MSI")?;

    let mirrors: &[(&str, &str)] = &[
        ("edgeone-cn", "https://edgeone.gh-proxy.com/"),
        ("hk-mirror", "https://hk.gh-proxy.com/"),
        ("gh-proxy", "https://gh-proxy.org/"),
        ("ghproxy-net", "https://ghproxy.net/"),
        ("github-direct", ""),
    ];

    let tmp_path = cache_dir.join(format!("{file_name}.part"));
    let mut last_err = String::from("all mirrors failed");
    for (label, prefix) in mirrors {
        let url = format!("{prefix}{origin_url}");
        let resp = match client.get(&url).send().await {
            Ok(r) if r.status().is_success() => r,
            Ok(r) => {
                last_err = format!("{label}: HTTP {}", r.status().as_u16());
                continue;
            }
            Err(e) => {
                last_err = format!("{label}: {e}");
                continue;
            }
        };
        let mut resp = resp;
        let mut file = match fs::File::create(&tmp_path) {
            Ok(f) => f,
            Err(e) => {
                last_err = format!("create temp msi: {e}");
                continue;
            }
        };
        let mut hasher = Sha256::new();
        let mut ok_dl = true;
        while let Ok(Some(chunk)) = resp.chunk().await {
            if let Err(e) = file.write_all(&chunk) {
                last_err = format!("{label} write: {e}");
                ok_dl = false;
                break;
            }
            hasher.update(&chunk);
        }
        let _ = file.flush();
        drop(file);
        if !ok_dl {
            let _ = fs::remove_file(&tmp_path);
            continue;
        }
        let actual = hex::encode(hasher.finalize());
        if !actual.eq_ignore_ascii_case(expected_sha) {
            last_err = format!("{label}: SHA-256 mismatch");
            let _ = fs::remove_file(&tmp_path);
            continue;
        }
        fs::rename(&tmp_path, &dest_path).context("finalize OpenSSH MSI cache file")?;
        return Ok((dest_path, (*label).to_string()));
    }
    bail!("{last_err}")
}

async fn fast_tcp_probe(host: &str, port: u16, timeout_ms: u64) -> bool {
    let target = format!("{}:{}", host.trim(), if port > 0 { port } else { 22 });
    tokio::time::timeout(
        std::time::Duration::from_millis(timeout_ms),
        tokio::net::TcpStream::connect(&target),
    )
    .await
    .map(|r| r.is_ok())
    .unwrap_or(false)
}

async fn icmp_ping_ms(addr: &str) -> Option<f64> {
    let target = addr.trim().to_string();
    if target.is_empty() {
        return None;
    }
    tokio::task::spawn_blocking(move || {
        let mut cmd = std::process::Command::new("ping");
        #[cfg(target_os = "windows")]
        {
            use std::os::windows::process::CommandExt;
            cmd.args(["-n", "1", "-w", "1000", &target]);
            cmd.creation_flags(0x08000000); // CREATE_NO_WINDOW
        }
        #[cfg(target_os = "macos")]
        {
            // macOS ping `-W` takes milliseconds (1000ms = 1s)
            cmd.args(["-c", "1", "-W", "1000", &target]);
        }
        #[cfg(all(not(target_os = "windows"), not(target_os = "macos")))]
        {
            cmd.args(["-c", "1", "-W", "1", &target]);
        }
        let started = std::time::Instant::now();
        let out = cmd.output().ok()?;
        if !out.status.success() {
            return None;
        }
        let elapsed = started.elapsed().as_secs_f64() * 1000.0;
        let text = String::from_utf8_lossy(&out.stdout);
        for tok in text.split_whitespace() {
            let low = tok.to_ascii_lowercase();
            if let Some(rest) = low.strip_prefix("time=").or_else(|| low.strip_prefix("time<")) {
                let num = rest.trim_end_matches("ms");
                if let Ok(v) = num.parse::<f64>() {
                    return Some(v.max(0.5));
                }
            }
            if let Some(rest) = tok.strip_prefix("时间=").or_else(|| tok.strip_prefix("时间<")) {
                let num = rest.trim_end_matches("ms");
                if let Ok(v) = num.parse::<f64>() {
                    return Some(v.max(0.5));
                }
            }
        }
        Some(elapsed.clamp(0.5, 999.0))
    })
    .await
    .ok()
    .flatten()
}

fn ensure_local_windows_ssh_key() -> Option<String> {
    let home = std::env::var("USERPROFILE").or_else(|_| std::env::var("HOME")).ok()?;
    let ssh_dir = PathBuf::from(&home).join(".ssh");
    let _ = fs::create_dir_all(&ssh_dir);
    let priv_key = ssh_dir.join("id_ed25519");
    let pub_key = ssh_dir.join("id_ed25519.pub");
    if !pub_key.exists() {
        let mut cmd = std::process::Command::new("ssh-keygen");
        cmd.args(["-t", "ed25519", "-N", "", "-f"])
            .arg(&priv_key)
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null());
        #[cfg(target_os = "windows")]
        {
            use std::os::windows::process::CommandExt;
            cmd.creation_flags(CREATE_NO_WINDOW);
        }
        let _ = cmd.status();
    }
    fs::read_to_string(&pub_key)
        .ok()
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
}

#[cfg(target_os = "windows")]
const WINDOWS_RUN_REG_KEY: &str = r"HKCU\Software\Microsoft\Windows\CurrentVersion\Run";
#[cfg(target_os = "windows")]
const WINDOWS_RUN_REG_VALUE: &str = "NodeDeck";

#[cfg(target_os = "macos")]
fn macos_launch_agent_plist_path() -> Option<PathBuf> {
    dirs::home_dir().map(|h| {
        h.join("Library")
            .join("LaunchAgents")
            .join("io.nodedeck.app.plist")
    })
}

#[cfg(target_os = "macos")]
fn macos_resolved_app_executable() -> String {
    let installed = PathBuf::from("/Applications/NodeDeck.app/Contents/MacOS/NodeDeck");
    if installed.is_file() {
        return installed.to_string_lossy().into_owned();
    }
    if let Some(home) = dirs::home_dir() {
        let user_app = home.join("Applications/NodeDeck.app/Contents/MacOS/NodeDeck");
        if user_app.is_file() {
            return user_app.to_string_lossy().into_owned();
        }
    }
    if let Ok(cur) = std::env::current_exe() {
        if let Some(sibling) = cur.parent().map(|d| d.join("NodeDeck")) {
            if sibling.is_file() {
                return sibling.to_string_lossy().into_owned();
            }
        }
        return cur.to_string_lossy().into_owned();
    }
    "/Applications/NodeDeck.app/Contents/MacOS/NodeDeck".to_string()
}

#[cfg(all(not(target_os = "windows"), not(target_os = "macos")))]
fn linux_autostart_desktop_path() -> Option<PathBuf> {
    if let Ok(xdg) = std::env::var("XDG_CONFIG_HOME") {
        let tr = xdg.trim();
        if !tr.is_empty() {
            return Some(PathBuf::from(tr).join("autostart").join("nodedeck.desktop"));
        }
    }
    dirs::home_dir().map(|h| h.join(".config").join("autostart").join("nodedeck.desktop"))
}

pub fn read_os_launch_at_login() -> bool {
    #[cfg(target_os = "windows")]
    {
        use std::os::windows::process::CommandExt;
        let out = std::process::Command::new("reg.exe")
            .args(["query", WINDOWS_RUN_REG_KEY, "/v", WINDOWS_RUN_REG_VALUE])
            .creation_flags(CREATE_NO_WINDOW)
            .stdin(Stdio::null())
            .output();
        match out {
            Ok(o) if o.status.success() => {
                let text = String::from_utf8_lossy(&o.stdout);
                text.contains(WINDOWS_RUN_REG_VALUE)
            }
            _ => false,
        }
    }
    #[cfg(target_os = "macos")]
    {
        let Some(path) = macos_launch_agent_plist_path() else {
            return false;
        };
        let Ok(raw) = fs::read_to_string(&path) else {
            return false;
        };
        raw.contains("<key>RunAtLoad</key>") && raw.contains("<true/>")
    }
    #[cfg(target_os = "linux")]
    {
        let Some(path) = linux_autostart_desktop_path() else {
            return false;
        };
        let Ok(raw) = fs::read_to_string(&path) else {
            return false;
        };
        for line in raw.lines() {
            let l = line.trim();
            if l.eq_ignore_ascii_case("Hidden=true")
                || l.eq_ignore_ascii_case("X-GNOME-Autostart-enabled=false")
            {
                return false;
            }
        }
        raw.lines().any(|l| l.trim().starts_with("Exec="))
    }
    #[cfg(any(target_os = "android", target_os = "ios"))]
    {
        false
    }
}

pub fn apply_os_launch_at_login(enabled: bool, silent: bool) -> Result<bool> {
    #[cfg(target_os = "windows")]
    {
        use std::os::windows::process::CommandExt;
        if enabled {
            let cur = std::env::current_exe().context("resolve NodeDeck.exe path")?;
            let exe = cur
                .parent()
                .map(|d| d.join("NodeDeck.exe"))
                .filter(|p| p.is_file())
                .or_else(|| {
                    let pf = PathBuf::from(r"C:\Program Files\NodeDeck\NodeDeck.exe");
                    pf.is_file().then_some(pf)
                })
                .unwrap_or(cur);
            let val = if silent {
                format!("\"{}\" --silent", exe.display())
            } else {
                format!("\"{}\"", exe.display())
            };
            let out = std::process::Command::new("reg.exe")
                .args([
                    "add",
                    WINDOWS_RUN_REG_KEY,
                    "/v",
                    WINDOWS_RUN_REG_VALUE,
                    "/t",
                    "REG_SZ",
                    "/d",
                    &val,
                    "/f",
                ])
                .creation_flags(CREATE_NO_WINDOW)
                .stdin(Stdio::null())
                .output()
                .context("run reg.exe add for Launch at Login")?;
            if !out.status.success() {
                let err = String::from_utf8_lossy(&out.stderr).trim().to_string();
                bail!("注册表写入开机自启失败: {err}");
            }
        } else {
            let _ = std::process::Command::new("reg.exe")
                .args(["delete", WINDOWS_RUN_REG_KEY, "/v", WINDOWS_RUN_REG_VALUE, "/f"])
                .creation_flags(CREATE_NO_WINDOW)
                .stdin(Stdio::null())
                .output();
        }
        Ok(read_os_launch_at_login())
    }
    #[cfg(target_os = "macos")]
    {
        let path = macos_launch_agent_plist_path()
            .ok_or_else(|| anyhow!("无法定位 ~/Library/LaunchAgents 目录"))?;
        if enabled {
            if let Some(parent) = path.parent() {
                fs::create_dir_all(parent).context("create ~/Library/LaunchAgents")?;
            }
            let exec = macos_resolved_app_executable();
            let log_path = dirs::home_dir()
                .unwrap_or_else(|| PathBuf::from("/tmp"))
                .join("Library/Logs/nodedeck-autostart.log");
            let silent_arg = if silent {
                "        <string>--background</string>\n"
            } else {
                ""
            };
            let xml_esc = |s: &str| {
                s.replace('&', "&amp;")
                    .replace('<', "&lt;")
                    .replace('>', "&gt;")
            };
            let plist = format!(
                "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n\
                 <!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">\n\
                 <plist version=\"1.0\">\n\
                 <dict>\n\
                     <key>Label</key>\n\
                     <string>io.nodedeck.app</string>\n\
                     <key>ProgramArguments</key>\n\
                     <array>\n\
                         <string>{exec}</string>\n\
                 {silent_arg}\
                     </array>\n\
                     <key>RunAtLoad</key>\n\
                     <true/>\n\
                     <key>KeepAlive</key>\n\
                     <false/>\n\
                     <key>ProcessType</key>\n\
                     <string>Interactive</string>\n\
                     <key>StandardOutPath</key>\n\
                     <string>{log}</string>\n\
                     <key>StandardErrorPath</key>\n\
                     <string>{log}</string>\n\
                 </dict>\n\
                 </plist>\n",
                exec = xml_esc(&exec),
                log = xml_esc(&log_path.to_string_lossy()),
            );
            fs::write(&path, plist).context("write ~/Library/LaunchAgents/io.nodedeck.app.plist")?;
        } else if path.exists() {
            fs::remove_file(&path).context("remove ~/Library/LaunchAgents/io.nodedeck.app.plist")?;
        }
        Ok(read_os_launch_at_login())
    }
    #[cfg(target_os = "linux")]
    {
        let path = linux_autostart_desktop_path()
            .ok_or_else(|| anyhow!("无法定位 ~/.config/autostart 目录"))?;
        if enabled {
            if let Some(parent) = path.parent() {
                fs::create_dir_all(parent).context("create ~/.config/autostart")?;
            }
            let launcher = if Path::new("/usr/local/bin/nodedeck").exists() {
                "/usr/local/bin/nodedeck"
            } else if Path::new("/usr/bin/nodedeck").exists() {
                "/usr/bin/nodedeck"
            } else {
                "nodedeck"
            };
            let exec_line = if silent {
                format!("{launcher} --silent")
            } else {
                launcher.to_string()
            };
            let content = format!(
                "[Desktop Entry]\n\
                 Type=Application\n\
                 Name=NodeDeck\n\
                 Comment=All-in-One SSH Workstation Manager, Built-in Remote Desktop Client & Host\n\
                 Exec={exec_line}\n\
                 Icon=nodedeck\n\
                 Terminal=false\n\
                 Hidden=false\n\
                 X-GNOME-Autostart-enabled=true\n\
                 StartupNotify=false\n"
            );
            fs::write(&path, content).context("write nodedeck.desktop autostart entry")?;
        } else if path.exists() {
            fs::remove_file(&path).context("remove nodedeck.desktop autostart entry")?;
        }
        Ok(read_os_launch_at_login())
    }
    #[cfg(any(target_os = "android", target_os = "ios"))]
    {
        let _ = (enabled, silent);
        Ok(false)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn mk_snap(online: bool, ssh: bool, fa: bool, sun: bool, epoch: i64) -> HostProbeSnapshot {
        HostProbeSnapshot {
            host_id: "h1".into(),
            online,
            ssh_reachable: ssh,
            file_agent_reachable: fa,
            sunshine_reachable: sun,
            active_address: "10.99.0.7".into(),
            route_badge: "P2P".into(),
            is_p2p: true,
            latency_ms: if online { Some(12.0) } else { None },
            last_checked_epoch: epoch,
            ..Default::default()
        }
    }

    #[test]
    fn online_host_stays_online_on_first_miss_and_flips_on_second() {
        let mut c = HostMissCounters::default();
        let prev = mk_snap(true, true, true, true, 100);

        // First transient miss must NOT flip online -> offline, and must request confirmation reprobe
        let (r1, confirm1) = apply_probe_hysteresis(Some(&prev), mk_snap(false, false, false, false, 112), &mut c);
        assert!(r1.online, "must preserve online state on single transient miss");
        assert!(r1.ssh_reachable && r1.file_agent_reachable && r1.sunshine_reachable);
        assert!(confirm1, "must request silent confirmation re-probe");
        assert_eq!(c.offline, 1);

        // Second consecutive miss confirms genuinely offline and flips cleanly online -> offline
        let (r2, confirm2) = apply_probe_hysteresis(Some(&r1), mk_snap(false, false, false, false, 114), &mut c);
        assert!(!r2.online, "must flip cleanly to offline after 2 consecutive misses");
        assert!(!confirm2);
    }

    #[test]
    fn online_host_recovers_immediately_after_single_miss() {
        let mut c = HostMissCounters::default();
        let prev = mk_snap(true, true, true, false, 100);
        let (r1, confirm1) = apply_probe_hysteresis(Some(&prev), mk_snap(false, false, false, false, 112), &mut c);
        assert!(r1.online && confirm1);

        let (r2, confirm2) = apply_probe_hysteresis(Some(&r1), mk_snap(true, true, true, false, 114), &mut c);
        assert!(r2.online && !confirm2);
        assert_eq!(c.offline, 0);
    }

    #[test]
    fn capability_jitter_shielded_for_one_tick_while_online() {
        let mut c = HostMissCounters::default();
        let prev = mk_snap(true, true, true, true, 100);
        let (r1, confirm1) = apply_probe_hysteresis(Some(&prev), mk_snap(true, false, false, false, 112), &mut c);
        assert!(r1.online && !confirm1);
        assert!(r1.ssh_reachable, "ssh capability should not flicker off on 1 miss");
        assert!(r1.file_agent_reachable, "file agent capability should not flicker off on 1 miss");
        assert!(r1.sunshine_reachable, "sunshine capability should not flicker off on 1 miss");

        let (r2, _) = apply_probe_hysteresis(Some(&r1), mk_snap(true, false, false, false, 124), &mut c);
        assert!(r2.online);
        assert!(!r2.ssh_reachable && !r2.file_agent_reachable && !r2.sunshine_reachable);
    }

    #[test]
    fn brand_new_offline_host_marks_offline_immediately() {
        let mut c = HostMissCounters::default();
        let (r1, confirm1) = apply_probe_hysteresis(None, mk_snap(false, false, false, false, 100), &mut c);
        assert!(!r1.online);
        assert!(!confirm1);
    }

    #[test]
    fn app_settings_terms_version_defaults_empty_and_roundtrips() {
        // Legacy settings.json without accepted_terms_version or auto_lock_on_disconnect must deserialize cleanly
        let legacy: AppSettings = serde_json::from_str(r#"{"launch_at_login":true}"#).expect("legacy json");
        assert!(legacy.accepted_terms_version.is_empty());
        assert!(!legacy.auto_lock_on_disconnect);

        let mut updated = AppSettings::default();
        assert!(updated.accepted_terms_version.is_empty());
        assert!(!updated.auto_lock_on_disconnect);
        updated.accepted_terms_version = "2026-12-v1".to_string();
        updated.auto_lock_on_disconnect = true;
        let raw = serde_json::to_string(&updated).expect("serialize");
        let parsed: AppSettings = serde_json::from_str(&raw).expect("deserialize");
        assert_eq!(parsed.accepted_terms_version, "2026-12-v1");
        assert!(parsed.auto_lock_on_disconnect);
    }

    #[test]
    fn classify_stream_log_line_detects_healthy_frames_and_stalls() {
        assert_eq!(
            classify_stream_log_line("FIRST_FRAME_DECODED width=1920 height=1080 backend=VideoToolbox"),
            StreamLogSignal::HealthyFrame
        );
        assert_eq!(
            classify_stream_log_line("STATS fps=60 mbps=12.4 rtt=3 backend=VideoToolbox frames=60 submitted=60"),
            StreamLogSignal::HealthyFrame
        );
        assert!(matches!(
            classify_stream_log_line("STATS fps=0 mbps=0.0 rtt=42 backend=VideoToolbox frames=0 submitted=0"),
            StreamLogSignal::StallWarning(_)
        ));
        assert!(matches!(
            classify_stream_log_line("[nodedeck-stream] Stream terminated by remote/network (code -100)"),
            StreamLogSignal::StallWarning(_)
        ));
        assert_eq!(
            classify_stream_log_line("[nodedeck-stream] window resized to 1440x900"),
            StreamLogSignal::Neutral
        );
    }

    #[test]
    fn snapshot_is_pure_in_memory_and_fast() {
        let state = AppState::new().expect("AppState::new");
        let start = std::time::Instant::now();
        let snap = state.snapshot();
        let elapsed = start.elapsed();
        assert!(elapsed < Duration::from_millis(80), "snapshot() must be pure in-memory (<80ms), took {elapsed:?}");
        assert!(!snap.has_pending_deeplink);
    }

    #[test]
    fn merge_account_devices_prunes_previous_account_hosts_and_prevents_ip_alias_hijack() {
        use nodedeck_core::{ControlPlaneDevice, ControlPlaneMeshInfo, ControlPlaneUser};
        // Simulate leftover hosts.json from User A (including 10.99.0.1 named "workstation-gpu" and another peer + a local SSH host)
        let mut hosts = vec![
            HostRecord {
                id: "dev-userA-1".into(),
                alias: "workstation-gpu".into(),
                hostname: "10.99.0.1".into(),
                virtual_ip: "10.99.0.1".into(),
                lan_ip: String::new(),
                lan_ips: vec![],
                mac_addresses: vec![],
                ssh_user: "userA".into(),
                ssh_port: 22,
                ssh_password: String::new(),
                identity_file: String::new(),
                proxy_jump: String::new(),
                http_port: 47989,
                https_port: 47984,
                has_custom_port: false,
                resolution: "1080p".into(),
                fps: 60,
                codec: "auto".into(),
                hwaccel: "auto".into(),
                auto_bitrate: true,
                custom_bitrate_kbps: 25000,
                clipboard_sync: true,
                privacy_screen: false,
                virtual_display: false,
                match_client_aspect: true,
                extend_placement: "right".into(),
                pinned: false,
                platform: "linux".into(),
                source: "account".into(),
                device_id: "dev-userA-1".into(),
                recent_vscode_paths: vec![],
            },
            HostRecord {
                id: "dev-userA-2".into(),
                alias: "userA-mac".into(),
                hostname: "10.99.0.2".into(),
                virtual_ip: "10.99.0.2".into(),
                lan_ip: String::new(),
                lan_ips: vec![],
                mac_addresses: vec![],
                ssh_user: "userA".into(),
                ssh_port: 22,
                ssh_password: String::new(),
                identity_file: String::new(),
                proxy_jump: String::new(),
                http_port: 47989,
                https_port: 47984,
                has_custom_port: false,
                resolution: "1080p".into(),
                fps: 60,
                codec: "auto".into(),
                hwaccel: "auto".into(),
                auto_bitrate: true,
                custom_bitrate_kbps: 25000,
                clipboard_sync: true,
                privacy_screen: false,
                virtual_display: false,
                match_client_aspect: true,
                extend_placement: "right".into(),
                pinned: false,
                platform: "macos".into(),
                source: "account".into(),
                device_id: "dev-userA-2".into(),
                recent_vscode_paths: vec![],
            },
            HostRecord {
                id: "ssh-local".into(),
                alias: "my-local-ssh".into(),
                hostname: "192.168.1.50".into(),
                virtual_ip: String::new(),
                lan_ip: String::new(),
                lan_ips: vec![],
                mac_addresses: vec![],
                ssh_user: "admin".into(),
                ssh_port: 22,
                ssh_password: String::new(),
                identity_file: String::new(),
                proxy_jump: String::new(),
                http_port: 47989,
                https_port: 47984,
                has_custom_port: false,
                resolution: "1080p".into(),
                fps: 60,
                codec: "auto".into(),
                hwaccel: "auto".into(),
                auto_bitrate: true,
                custom_bitrate_kbps: 25000,
                clipboard_sync: true,
                privacy_screen: false,
                virtual_display: false,
                match_client_aspect: true,
                extend_placement: "right".into(),
                pinned: false,
                platform: "linux".into(),
                source: "ssh".into(),
                device_id: String::new(),
                recent_vscode_paths: vec![],
            },
        ];

        // Now User B signs in, whose OWN device is 10.99.0.1 and has one peer device at 10.99.0.2 named "userB-laptop"
        let user_b_self = ControlPlaneDevice {
            device_id: "dev-userB-self".into(),
            device_name: "userB-pc".into(),
            platform: "windows".into(),
            role: "both".into(),
            virtual_ip: "10.99.0.1".into(),
            virtual_cidr: "10.99.0.1/24".into(),
            ssh_user: "userB".into(),
            ssh_port: 22,
            sunshine_http_port: 47989,
            sunshine_https_port: 47984,
            sunshine_enabled: true,
            lan_ips: vec![],
            mac_addresses: vec![],
            online: true,
            last_seen: 0,
        };
        let user_b_peer = ControlPlaneDevice {
            device_id: "dev-userB-2".into(),
            device_name: "userB-laptop".into(),
            platform: "windows".into(),
            role: "both".into(),
            virtual_ip: "10.99.0.2".into(),
            virtual_cidr: "10.99.0.2/24".into(),
            ssh_user: "userB".into(),
            ssh_port: 22,
            sunshine_http_port: 47989,
            sunshine_https_port: 47984,
            sunshine_enabled: true,
            lan_ips: vec![],
            mac_addresses: vec![],
            online: true,
            last_seen: 0,
        };
        let sess_b = AccountSession {
            server_url: "https://example.invalid".into(),
            token: "tok-b".into(),
            ssh_user: "userB".into(),
            user: ControlPlaneUser {
                id: 2,
                username: "userB".into(),
                display_name: "User B".into(),
                avatar: String::new(),
            },
            device: user_b_self.clone(),
            mesh: ControlPlaneMeshInfo {
                network_name: "net-b".into(),
                network_secret: "sec-b".into(),
                seed_uri: String::new(),
                subnet: "10.99.0.0/24".into(),
                listen_port: 11010,
            },
            devices: vec![user_b_self, user_b_peer],
            client_certs: vec![],
            ssh_public_keys: vec![],
            active_room: None,
        };

        merge_account_devices(&mut hosts, &sess_b);
        // User A's "workstation-gpu" and "userA-mac" MUST be gone; local SSH host preserved; only "userB-laptop" added!
        let aliases: Vec<&str> = hosts.iter().map(|h| h.alias.as_str()).collect();
        assert!(!aliases.contains(&"workstation-gpu"), "previous user's 10.99.0.1 host must be pruned: {aliases:?}");
        assert!(!aliases.contains(&"userA-mac"), "previous user's 10.99.0.2 host must be pruned: {aliases:?}");
        assert!(aliases.contains(&"my-local-ssh"), "local SSH host must be preserved: {aliases:?}");
        assert!(aliases.contains(&"userB-laptop"), "new user's peer must be present with its own alias: {aliases:?}");
        assert_eq!(hosts.len(), 2);
    }

    #[test]
    fn host_candidate_addresses_prioritizes_mesh_and_skips_local_lan_collision() {
        let mut h = HostRecord {
            id: "h1".into(),
            alias: "peer".into(),
            hostname: "10.99.0.8".into(),
            virtual_ip: "10.99.0.8".into(),
            lan_ip: "192.168.1.99".into(),
            lan_ips: vec!["192.168.1.99".into()],
            mac_addresses: vec![],
            ssh_user: "u".into(),
            ssh_port: 22,
            ssh_password: String::new(),
            identity_file: String::new(),
            proxy_jump: String::new(),
            http_port: 47989,
            https_port: 47984,
            has_custom_port: false,
            resolution: "1080p".into(),
            fps: 60,
            codec: "auto".into(),
            hwaccel: "auto".into(),
            auto_bitrate: true,
            custom_bitrate_kbps: 25000,
            clipboard_sync: true,
            privacy_screen: false,
            virtual_display: false,
            match_client_aspect: true,
            extend_placement: "right".into(),
            pinned: false,
            platform: "windows".into(),
            source: "account".into(),
            device_id: "d1".into(),
            recent_vscode_paths: vec![],
        };
        let cands = h.candidate_addresses();
        assert_eq!(cands.first().map(|s| s.as_str()), Some("10.99.0.8"));
        // If remote lan_ip collides with any of our own local LAN IPs, it must be excluded
        if let Some(own_ip) = discover_lan_ips("").first().cloned() {
            h.lan_ip = own_ip.clone();
            let cands2 = h.candidate_addresses();
            assert!(!cands2.contains(&own_ip), "must exclude colliding local LAN IP {own_ip}");
        }
    }

    #[test]
    fn merge_account_devices_folds_duplicate_mesh_ssh_config_entry() {
        use nodedeck_core::{ControlPlaneDevice, ControlPlaneMeshInfo, ControlPlaneUser};
        let mut hosts = vec![
            HostRecord {
                id: "ssh-mac".into(),
                alias: "mac".into(),
                hostname: "10.99.0.10".into(),
                virtual_ip: String::new(),
                lan_ip: String::new(),
                lan_ips: vec![],
                mac_addresses: vec![],
                ssh_user: "macuser".into(),
                ssh_port: 2222,
                ssh_password: String::new(),
                identity_file: "~/.ssh/id_mac".into(),
                proxy_jump: "bastion".into(),
                http_port: 47989,
                https_port: 47984,
                has_custom_port: false,
                resolution: "1080p".into(),
                fps: 60,
                codec: "auto".into(),
                hwaccel: "auto".into(),
                auto_bitrate: true,
                custom_bitrate_kbps: 25000,
                clipboard_sync: true,
                privacy_screen: false,
                virtual_display: false,
                match_client_aspect: true,
                extend_placement: "right".into(),
                pinned: false,
                platform: "linux".into(),
                source: "ssh_config".into(),
                device_id: String::new(),
                recent_vscode_paths: vec![],
            },
            HostRecord {
                id: "ssh-lan".into(),
                alias: "lan-server".into(),
                hostname: "192.168.1.50".into(),
                virtual_ip: String::new(),
                lan_ip: String::new(),
                lan_ips: vec![],
                mac_addresses: vec![],
                ssh_user: "admin".into(),
                ssh_port: 22,
                ssh_password: String::new(),
                identity_file: String::new(),
                proxy_jump: String::new(),
                http_port: 47989,
                https_port: 47984,
                has_custom_port: false,
                resolution: "1080p".into(),
                fps: 60,
                codec: "auto".into(),
                hwaccel: "auto".into(),
                auto_bitrate: true,
                custom_bitrate_kbps: 25000,
                clipboard_sync: true,
                privacy_screen: false,
                virtual_display: false,
                match_client_aspect: true,
                extend_placement: "right".into(),
                pinned: false,
                platform: "linux".into(),
                source: "ssh_config".into(),
                device_id: String::new(),
                recent_vscode_paths: vec![],
            },
        ];

        let self_dev = ControlPlaneDevice {
            device_id: "win-self".into(),
            device_name: "WinPC".into(),
            platform: "windows".into(),
            role: "both".into(),
            virtual_ip: "10.99.0.1".into(),
            virtual_cidr: "10.99.0.1/24".into(),
            ssh_user: "win".into(),
            ssh_port: 22,
            sunshine_http_port: 47989,
            sunshine_https_port: 47984,
            sunshine_enabled: true,
            lan_ips: vec![],
            mac_addresses: vec![],
            online: true,
            last_seen: 0,
        };
        let mac_dev = ControlPlaneDevice {
            device_id: "mac-primary".into(),
            device_name: "Dev-MacBook".into(),
            platform: "macos".into(),
            role: "both".into(),
            virtual_ip: "10.99.0.10".into(),
            virtual_cidr: "10.99.0.10/24".into(),
            ssh_user: String::new(),
            ssh_port: 22,
            sunshine_http_port: 47989,
            sunshine_https_port: 47984,
            sunshine_enabled: true,
            lan_ips: vec![],
            mac_addresses: vec![],
            online: true,
            last_seen: 0,
        };
        let sess = AccountSession {
            server_url: "https://example.invalid".into(),
            token: "tok".into(),
            ssh_user: "win".into(),
            user: ControlPlaneUser {
                id: 1,
                username: "owner".into(),
                display_name: "Owner".into(),
                avatar: String::new(),
            },
            device: self_dev.clone(),
            mesh: ControlPlaneMeshInfo {
                network_name: "nd-owner".into(),
                network_secret: "sec".into(),
                seed_uri: String::new(),
                subnet: "10.99.0.0/24".into(),
                listen_port: 28443,
            },
            devices: vec![self_dev, mac_dev],
            client_certs: vec![],
            ssh_public_keys: vec![],
            active_room: None,
        };

        merge_account_devices(&mut hosts, &sess);
        assert_eq!(hosts.len(), 2, "ssh-mac must fold into mac-primary while lan-server stays");
        let cloud_mac = hosts.iter().find(|h| h.id == "mac-primary").expect("cloud mac host");
        assert_eq!(cloud_mac.source, "account");
        assert_eq!(cloud_mac.alias, "Dev-MacBook");
        assert_eq!(cloud_mac.virtual_ip, "10.99.0.10");
        assert_eq!(cloud_mac.ssh_user, "macuser");
        assert_eq!(cloud_mac.ssh_port, 2222);
        assert_eq!(cloud_mac.identity_file, "~/.ssh/id_mac");
        assert_eq!(cloud_mac.proxy_jump, "bastion");

        let lan = hosts.iter().find(|h| h.id == "ssh-lan").expect("non-mesh local ssh host");
        assert_eq!(lan.hostname, "192.168.1.50");
        assert_eq!(lan.source, "ssh_config");
        assert!(lan.device_id.is_empty());
    }

    #[test]
    fn direct_ssh_config_deletion_and_mesh_dedup_prevents_resurrection() {
        let tmp = std::env::temp_dir().join(format!("nd-direct-del-{}.cfg", rand::random::<u64>()));
        let ssh_cfg = "\
Host *
  ServerAliveInterval 30

Host 203.0.113.42
  HostName 203.0.113.42
  User testuser
  Port 6051

Host gpu-node
  HostName 203.0.113.42
  Port 6031
  User devuser

Host mac
  HostName 10.99.0.10
  User macuser
  IdentityFile ~/.ssh/id_mac

Host lab-box
  HostName 192.168.10.20
  User dev
";
        fs::write(&tmp, ssh_cfg).unwrap();
        assert!(delete_ssh_host(&tmp, "203.0.113.42", "203.0.113.42").unwrap());
        let after = fs::read_to_string(&tmp).unwrap();
        let _ = fs::remove_file(&tmp);

        // Existing cloud host for 10.99.0.10 should absorb `Host mac` instead of duplicating it
        let mut hosts = vec![HostRecord {
            id: "mac-primary".into(),
            alias: "Dev-MacBook".into(),
            hostname: "10.99.0.10".into(),
            virtual_ip: "10.99.0.10".into(),
            lan_ip: String::new(),
            lan_ips: vec![],
            mac_addresses: vec![],
            ssh_user: String::new(),
            ssh_port: 22,
            ssh_password: String::new(),
            identity_file: String::new(),
            proxy_jump: String::new(),
            http_port: 47989,
            https_port: 47984,
            has_custom_port: false,
            resolution: "1080p".into(),
            fps: 60,
            codec: "auto".into(),
            hwaccel: "auto".into(),
            auto_bitrate: true,
            custom_bitrate_kbps: 25000,
            clipboard_sync: true,
            privacy_screen: false,
            virtual_display: false,
            match_client_aspect: true,
            extend_placement: "right".into(),
            pinned: false,
            platform: "macos".into(),
            source: "account".into(),
            device_id: "mac-primary".into(),
            recent_vscode_paths: vec![],
        }];
        merge_ssh_config_hosts_from_str(&after, &mut hosts);
        let aliases: Vec<&str> = hosts.iter().map(|h| h.alias.as_str()).collect();
        assert!(!aliases.contains(&"203.0.113.42"), "deleted SSH host must never resurrect: {aliases:?}");
        assert!(!aliases.contains(&"gpu-node"), "same deleted IP alias must not resurrect: {aliases:?}");
        assert!(!aliases.contains(&"mac"), "mesh SSH config alias must deduplicate into cloud host: {aliases:?}");
        assert!(aliases.contains(&"Dev-MacBook"));
        assert!(aliases.contains(&"lab-box"));
        let mac_cloud = hosts.iter().find(|h| h.id == "mac-primary").unwrap();
        assert_eq!(mac_cloud.ssh_user, "macuser");
        assert_eq!(mac_cloud.identity_file, "~/.ssh/id_mac");
    }

    #[cfg(unix)]
    #[test]
    fn stream_binary_supports_texture_port_detects_help_flag() {
        use std::os::unix::fs::PermissionsExt;

        let dir = std::env::temp_dir().join(format!(
            "nodedeck_texport_probe_{}",
            std::process::id()
        ));
        let _ = fs::create_dir_all(&dir);

        let supported_bin = dir.join("stream-supported.sh");
        fs::write(
            &supported_bin,
            "#!/bin/sh\necho 'Usage: nodedeck-stream [--texture-port PORT --texture-token TOKEN]'\n",
        )
        .unwrap();
        fs::set_permissions(&supported_bin, fs::Permissions::from_mode(0o755)).unwrap();

        let legacy_bin = dir.join("stream-legacy.sh");
        fs::write(
            &legacy_bin,
            "#!/bin/sh\necho 'Usage: nodedeck-stream --host IP'\n",
        )
        .unwrap();
        fs::set_permissions(&legacy_bin, fs::Permissions::from_mode(0o755)).unwrap();

        assert!(stream_binary_supports_texture_port(&supported_bin));
        assert!(!stream_binary_supports_texture_port(&legacy_bin));

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn normal_mac_connect_does_not_auto_spawn_virtual_display() {
        assert!(!should_auto_match_mac_vdisplay(false, false, true, true));
        assert!(!should_auto_match_mac_vdisplay(false, true, true, true));
        assert!(!should_auto_match_mac_vdisplay(true, false, true, true));
        assert!(!should_auto_match_mac_vdisplay(false, false, false, false));
    }

    #[test]
    fn stale_vd_cleanup_avoids_restarting_idle_windows_or_linux_hosts() {
        assert!(should_clear_stale_virtual_display(Some(true), true));
        assert!(should_clear_stale_virtual_display(Some(true), false));
        assert!(!should_clear_stale_virtual_display(Some(false), true));
        assert!(!should_clear_stale_virtual_display(Some(false), false));
        assert!(should_clear_stale_virtual_display(None, true));
        assert!(!should_clear_stale_virtual_display(None, false));
    }

    #[test]
    fn cloud_heartbeat_marks_unreachable_mesh_host_online_without_vpn() {
        let now = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_secs() as i64)
            .unwrap_or(0);
        let tmp = std::env::temp_dir().join(format!("nd-cloud-online-{}", std::process::id()));
        let _ = fs::remove_dir_all(&tmp);
        let state = AppState::new_with_state_dir(Some(tmp.clone())).expect("AppState");

        let gpu_host = HostRecord {
            id: "linux-5090".into(),
            alias: "5090".into(),
            hostname: "10.99.0.1".into(),
            virtual_ip: "10.99.0.1".into(),
            lan_ip: "10.119.44.66".into(),
            lan_ips: vec!["10.119.44.66".into()],
            mac_addresses: vec![],
            ssh_user: "sunnypea".into(),
            ssh_port: 22,
            ssh_password: String::new(),
            identity_file: "~/.ssh/id_ed25519".into(),
            proxy_jump: String::new(),
            http_port: 47989,
            https_port: 47984,
            has_custom_port: false,
            resolution: "1080p".into(),
            fps: 60,
            codec: "auto".into(),
            hwaccel: "auto".into(),
            auto_bitrate: true,
            custom_bitrate_kbps: 25000,
            clipboard_sync: true,
            privacy_screen: false,
            virtual_display: false,
            match_client_aspect: true,
            extend_placement: "right".into(),
            pinned: false,
            platform: "linux".into(),
            source: "account".into(),
            device_id: "linux-5090".into(),
            recent_vscode_paths: vec![],
        };
        let fresh_dev = nodedeck_core::models::ControlPlaneDevice {
            device_id: "linux-5090".into(),
            device_name: "5090".into(),
            platform: "linux".into(),
            role: "both".into(),
            virtual_ip: "10.99.0.1".into(),
            virtual_cidr: "10.99.0.1/24".into(),
            ssh_user: "sunnypea".into(),
            ssh_port: 22,
            sunshine_http_port: 47989,
            sunshine_https_port: 47984,
            sunshine_enabled: true,
            lan_ips: vec!["10.119.44.66".into()],
            mac_addresses: vec![],
            online: true,
            last_seen: now - 5,
        };
        let stale_dev = nodedeck_core::models::ControlPlaneDevice {
            last_seen: now - 300,
            ..fresh_dev.clone()
        };
        let mk_acct = |dev: nodedeck_core::models::ControlPlaneDevice| AccountSession {
            server_url: "https://example.invalid".into(),
            token: "tok".into(),
            ssh_user: "ipad".into(),
            user: nodedeck_core::models::ControlPlaneUser {
                id: 1,
                username: "u".into(),
                display_name: "U".into(),
                avatar: String::new(),
            },
            device: nodedeck_core::models::ControlPlaneDevice {
                device_id: "ios-test".into(),
                device_name: "iPad".into(),
                platform: "ios".into(),
                ..dev.clone()
            },
            mesh: nodedeck_core::models::ControlPlaneMeshInfo {
                network_name: "nd-test".into(),
                network_secret: "sec".into(),
                seed_uri: String::new(),
                subnet: "10.99.0.0/24".into(),
                listen_port: 28443,
            },
            devices: vec![dev],
            client_certs: vec![],
            ssh_public_keys: vec![],
            active_room: None,
        };

        // Fresh heartbeat -> online; stale >180s -> offline
        assert!(is_cloud_device_online(&Some(mk_acct(fresh_dev.clone())), &gpu_host, now));
        assert!(!is_cloud_device_online(&Some(mk_acct(stale_dev.clone())), &gpu_host, now));

        // Seed Cloud online probe when no VPN is running
        *state.hosts.lock().unwrap() = vec![gpu_host.clone()];
        state.sync_cloud_online_probes(&mk_acct(fresh_dev));
        {
            let p = state.probes.lock().unwrap();
            let s = p.get("linux-5090").expect("seeded probe");
            assert!(s.online);
            assert_eq!(s.route_badge, "Cloud");
            assert!(s.latency_ms.is_none());
        }

        // Flip Cloud-only probe offline when heartbeat goes stale
        state.sync_cloud_online_probes(&mk_acct(stale_dev.clone()));
        assert!(!state.probes.lock().unwrap().get("linux-5090").unwrap().online);

        // Do NOT clobber an active direct P2P probe
        state.probes.lock().unwrap().insert(
            "linux-5090".into(),
            HostProbeSnapshot {
                host_id: "linux-5090".into(),
                online: true,
                is_current_device: false,
                ssh_reachable: true,
                mesh_reachable: true,
                ping_reachable: false,
                file_agent_reachable: true,
                agent_version: String::new(),
                remote_update_supported: false,
                active_address: "10.99.0.1".into(),
                route_badge: "P2P · UDP".into(),
                is_p2p: true,
                latency_ms: Some(18.0),
                sunshine_reachable: true,
                sunshine_busy: false,
                sunshine_paired: true,
                metrics: None,
                last_checked_epoch: now,
                last_error: String::new(),
            },
        );
        state.sync_cloud_online_probes(&mk_acct(stale_dev));
        let p2p = state.probes.lock().unwrap().get("linux-5090").cloned().unwrap();
        assert!(p2p.online);
        assert_eq!(p2p.route_badge, "P2P · UDP");

        let _ = fs::remove_dir_all(&tmp);
    }

    #[test]
    fn hysteresis_preserves_agent_version_on_transient_file_agent_miss() {
        let mut counters = HostMissCounters::default();
        let mut prev = mk_snap(true, true, true, true, 100);
        prev.agent_version = "4.0.18".to_string();
        prev.remote_update_supported = true;

        let candidate = mk_snap(true, true, false, true, 110);
        let (out, confirm) = apply_probe_hysteresis(Some(&prev), candidate, &mut counters);
        assert!(!confirm);
        assert!(out.file_agent_reachable);
        assert_eq!(out.agent_version, "4.0.18");
        assert!(out.remote_update_supported);
    }
}
