//! `nodedeck-mesh-daemon` — Pure-Rust drop-in replacement for `linux/nodedeck_mesh_agent.py`.
//!
//! Zero Python, zero system OpenSSL (`rustls` static TLS), compatible with existing
//! `~/.config/nodedeck/account.json` sessions, automatic reload on `seed_uri` or LAN IP
//! changes, SSH pubkey & Moonlight cert sync, and live EasyTier P2P/Relay transport inspection.

mod headless_peer_auth;
mod headless_pty_fs;

use anyhow::{Context, Result};
use clap::{Parser, Subcommand};
use std::sync::Arc;
use nodedeck_core::platform::{current_platform_name, default_platform_paths, resolve_first_executable};
use nodedeck_core::{
    approve_collab_pin_if_pending, build_easytier_runtime_toml_with_mode,
    build_room_easytier_runtime_toml, derive_collab_pin, discover_lan_ips,
    ensure_sunshine_api_creds, fetch_live_peer_transports_direct, load_routing_mode,
    parse_host_conf, revoke_collab_clients_live, AccountSession, ControlPlaneClient, CoopRoom,
    GuestRoomSession, MeshRoutingMode, DEFAULT_CONTROL_PLANE_URL, ROOM_EASYTIER_RPC_PORTAL,
};
#[cfg(not(target_os = "macos"))]
use nodedeck_core::{
    remove_client_cert_from_state, resolve_state_file_path, sync_client_certs_to_state,
    ControlPlaneClientCert, StaleSessionReaper,
};
#[cfg(not(target_os = "macos"))]
use serde_json::json;
use std::fs;
use std::path::{Path, PathBuf};
#[cfg(not(target_os = "macos"))]
use std::process::Command as StdCommand;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::OnceLock;
use std::time::Duration;
use tokio::process::Command;
use tokio::sync::Notify;

static SHUTDOWN_REQUESTED: AtomicBool = AtomicBool::new(false);
static SHUTDOWN_NOTIFY: OnceLock<Notify> = OnceLock::new();

fn shutdown_notify() -> &'static Notify {
    SHUTDOWN_NOTIFY.get_or_init(Notify::new)
}

fn is_shutdown_requested() -> bool {
    SHUTDOWN_REQUESTED.load(Ordering::SeqCst)
}

#[allow(dead_code)]
fn trigger_shutdown() {
    SHUTDOWN_REQUESTED.store(true, Ordering::SeqCst);
    shutdown_notify().notify_waiters();
}

#[cfg(target_os = "windows")]
fn install_windows_shutdown_guards() {
    const SEM_FAILCRITICALERRORS: u32 = 0x0001;
    const SEM_NOGPFAULTERRORBOX: u32 = 0x0002;
    extern "system" {
        fn SetErrorMode(uMode: u32) -> u32;
        fn SetConsoleCtrlHandler(
            handler_routine: Option<unsafe extern "system" fn(u32) -> i32>,
            add: i32,
        ) -> i32;
    }
    unsafe extern "system" fn ctrl_handler(ctrl_type: u32) -> i32 {
        // CTRL_C(0), CTRL_BREAK(1), CTRL_CLOSE(2), CTRL_LOGOFF(5), CTRL_SHUTDOWN(6)
        match ctrl_type {
            0 | 1 | 2 | 5 | 6 => {
                trigger_shutdown();
                1
            }
            _ => 0,
        }
    }
    unsafe {
        // Inherited by child easytier-core.exe / easytier-cli.exe so OS shutdown NEVER pops up 0xc0000142 dialogs.
        SetErrorMode(SEM_FAILCRITICALERRORS | SEM_NOGPFAULTERRORBOX);
        SetConsoleCtrlHandler(Some(ctrl_handler), 1);
    }
}

#[cfg(target_os = "windows")]
fn is_windows_shutdown_exit_code(status: &std::process::ExitStatus) -> bool {
    // 0xC0000142 (STATUS_DLL_INIT_FAILED during desktop shutdown), 0x40010004 (DBG_TERMINATE_PROCESS),
    // 0xC000013A (STATUS_CONTROL_C_EXIT), 0xC000004B (STATUS_THREAD_IS_TERMINATING)
    matches!(
        status.code().map(|c| c as u32),
        Some(0xC000_0142 | 0x4001_0004 | 0xC000_013A | 0xC000_004B)
    )
}

#[derive(Parser)]
#[command(name = "nodedeck-mesh", version, about = "NodeDeck Pure-Rust Mesh Agent & CLI")]
struct Cli {
    #[arg(long)]
    state_dir: Option<PathBuf>,

    /// Optional pointer file containing the active interactive user's state_dir path
    /// (used by Windows MSI SYSTEM scheduled task so users never see UAC prompts on launch).
    #[arg(long)]
    state_dir_file: Option<PathBuf>,

    #[command(subcommand)]
    command: Commands,
}

#[derive(Subcommand)]
enum Commands {
    /// Register a new NodeDeck account with an invite code and join the private mesh
    Register {
        #[arg(long, default_value = DEFAULT_CONTROL_PLANE_URL)]
        server: String,
        #[arg(long)]
        username: String,
        #[arg(long)]
        password: String,
        #[arg(long)]
        invite: String,
        #[arg(long)]
        device_name: Option<String>,
        #[arg(long, default_value = "both")]
        role: String,
    },
    /// Sign in to an existing NodeDeck account and join the private mesh
    Login {
        #[arg(long, default_value = DEFAULT_CONTROL_PLANE_URL)]
        server: String,
        #[arg(long)]
        username: String,
        #[arg(long)]
        password: String,
        #[arg(long)]
        device_name: Option<String>,
        #[arg(long, default_value = "both")]
        role: String,
    },
    /// Sign out and clear the saved account token
    Logout,
    /// Print current session and live EasyTier peer transports (P2P UDP / UDP Relay / TCP Relay)
    Status,
    /// Print this host's local Pairing Code (Access Password) for headless Linux servers
    AccessPassword,
    /// Run persistent mesh daemon supervising easytier-core + control plane heartbeats
    Daemon,
}

fn session_file(state_dir: &Path) -> PathBuf {
    state_dir.join("account.json")
}

fn guest_room_file(state_dir: &Path) -> PathBuf {
    state_dir.join("guest_room.json")
}

fn collab_cert_marker_file(state_dir: &Path) -> PathBuf {
    state_dir.join("collab-ephemeral-cert.pem")
}

fn runtime_toml_file(state_dir: &Path) -> PathBuf {
    state_dir.join("easytier-runtime.toml")
}

fn load_guest_room(state_dir: &Path) -> Option<GuestRoomSession> {
    let raw = fs::read_to_string(guest_room_file(state_dir)).ok()?;
    serde_json::from_str::<GuestRoomSession>(&raw).ok()
}

fn save_guest_room(state_dir: &Path, guest: &GuestRoomSession) {
    let path = guest_room_file(state_dir);
    if let Ok(data) = serde_json::to_string_pretty(guest) {
        let _ = nodedeck_core::platform::secure_write_file(&path, data.as_bytes());
        preserve_dir_owner(&path);
    }
}

fn clear_guest_room(state_dir: &Path) {
    let _ = fs::remove_file(guest_room_file(state_dir));
}

pub(crate) fn load_session(state_dir: &Path) -> Option<AccountSession> {
    let path = session_file(state_dir);
    let raw = fs::read_to_string(&path).ok()?;
    match AccountSession::parse_compat_json(&raw) {
        Ok(s) => Some(s),
        Err(err) => {
            eprintln!(
                "[nodedeck-mesh-daemon] failed to parse {}: {err}",
                path.display()
            );
            None
        }
    }
}

fn platform_dev_name() -> Option<&'static str> {
    #[cfg(target_os = "linux")]
    {
        Some("et-nodedeck")
    }
    #[cfg(target_os = "windows")]
    {
        Some("NodeDeck-Mesh")
    }
    #[cfg(not(any(target_os = "linux", target_os = "windows")))]
    {
        None
    }
}

fn platform_room_dev_name() -> Option<&'static str> {
    #[cfg(target_os = "linux")]
    {
        Some("et-ndroom")
    }
    #[cfg(target_os = "windows")]
    {
        Some("NodeDeck-Room")
    }
    #[cfg(not(any(target_os = "linux", target_os = "windows")))]
    {
        None
    }
}

type RoomTunnelKey = (String, String, String, String, String, i64, Vec<(u16, String)>);

struct RoomTunnelSupervisor {
    child: Option<tokio::process::Child>,
    active_key: Option<RoomTunnelKey>,
}

impl RoomTunnelSupervisor {
    fn new() -> Self {
        Self {
            child: None,
            active_key: None,
        }
    }

    async fn stop(&mut self, state_dir: &Path) {
        if let Some(mut c) = self.child.take() {
            let _ = c.kill().await;
            let _ = c.wait().await;
            println!("[nodedeck-mesh-daemon] stopped co-op room easytier-core");
        }
        self.active_key = None;
        let _ = fs::remove_file(state_dir.join("room-easytier.toml"));
    }

    async fn reconcile(
        &mut self,
        et_bin: &Path,
        state_dir: &Path,
        sess: &AccountSession,
        mode: MeshRoutingMode,
    ) {
        self.reconcile_room(
            et_bin,
            state_dir,
            sess.active_room.as_ref(),
            &sess.device.device_name,
            mode,
        )
        .await;
    }

    async fn reconcile_room(
        &mut self,
        et_bin: &Path,
        state_dir: &Path,
        room_opt: Option<&CoopRoom>,
        device_name: &str,
        mode: MeshRoutingMode,
    ) {
        let Some(room) = room_opt else {
            if self.child.is_some() || self.active_key.is_some() {
                self.stop(state_dir).await;
            }
            return;
        };
        if !room.is_active_on_this_device
            || room.my_virtual_cidr.is_empty()
            || (!room.status.is_empty() && room.status != "active")
        {
            if self.child.is_some() || self.active_key.is_some() {
                self.stop(state_dir).await;
            }
            return;
        }
        let want_key: RoomTunnelKey = room.tunnel_identity_key();
        let still_running = if let Some(ref mut c) = self.child {
            matches!(c.try_wait(), Ok(None))
        } else {
            false
        };
        if still_running && self.active_key.as_ref() == Some(&want_key) {
            return;
        }
        if let Some(mut old) = self.child.take() {
            let _ = old.kill().await;
            let _ = old.wait().await;
        }
        let room_toml_path = state_dir.join("room-easytier.toml");
        let toml = build_room_easytier_runtime_toml(
            room,
            device_name,
            platform_room_dev_name(),
            mode,
        );
        if nodedeck_core::platform::secure_write_file(&room_toml_path, toml.as_bytes()).is_err() {
            return;
        }
        preserve_dir_owner(&room_toml_path);
        println!(
            "[nodedeck-mesh-daemon] starting {} easytier-core room={} ({}) role={} ip={} acl_rev={}",
            if room.is_collab() { "collab" } else { "co-op room" },
            room.room_code,
            room.name,
            room.my_role,
            room.my_virtual_cidr,
            room.acl_revision
        );
        let mut cmd = Command::new(et_bin);
        if let Some(et_dir) = et_bin.parent() {
            cmd.current_dir(et_dir);
        }
        cmd.args([
            "-c",
            &room_toml_path.to_string_lossy(),
            "--rpc-portal",
            ROOM_EASYTIER_RPC_PORTAL,
        ]);
        #[cfg(target_os = "windows")]
        {
            cmd.creation_flags(0x0800_0000);
        }
        match cmd.spawn() {
            Ok(c) => {
                self.child = Some(c);
                self.active_key = Some(want_key);
            }
            Err(err) => {
                eprintln!("[nodedeck-mesh-daemon] failed to spawn room easytier-core: {err}");
                self.active_key = None;
            }
        }
    }
}

/// Manages ephemeral cross-user Remote Collaboration pairing & instant revocation on the Host.
///
/// Primary path (macOS, Windows, Linux — ZERO Sunshine restart, ~200ms handshake):
/// - Uses Sunshine's official localhost Web API (`https://127.0.0.1:<http_port+1>`):
///   - `POST /api/password` (first-boot auto-init of local-only credentials)
///   - `GET/POST /api/pin` (live in-memory approval of standard Moonlight PIN pairing strictly from
///     the verified collaborator's `10.100.x.2` IP with the room-secret-derived PIN)
///   - `POST /api/apps/close` + `POST /api/clients/unpair` (instant in-memory revocation on disconnect)
///
/// Fallback path (only if the user set a custom password on their own Sunshine `credentials.json`):
/// - Injects/removes the ephemeral cert in `host_state.json` and delegates reload via the interactive UI API.
struct CollabCertGuard {
    active_session_key: Option<String>,
    active_api_port: u16,
    pin_task: Option<tokio::task::JoinHandle<()>>,
    fallback_cert_pem: Option<String>,
}

impl CollabCertGuard {
    fn new() -> Self {
        Self {
            active_session_key: None,
            active_api_port: 47990,
            pin_task: None,
            fallback_cert_pem: None,
        }
    }

    fn resolve_api_port(state_dir: &Path, active_room: Option<&CoopRoom>) -> u16 {
        if let Some(p) = active_room
            .map(|r| r.host_sunshine_http_port)
            .filter(|&p| p >= 1024)
        {
            return p.saturating_add(1);
        }
        let (_, sun_http, _) = detect_local_sunshine(state_dir);
        if sun_http >= 1024 {
            sun_http.saturating_add(1)
        } else {
            47990
        }
    }

    async fn scrub_stale_on_startup(&mut self, state_dir: &Path) {
        let api_port = Self::resolve_api_port(state_dir, None);
        if let Some(removed) = revoke_collab_clients_live(state_dir, api_port).await {
            if removed > 0 {
                println!("[nodedeck-mesh-daemon] scrubbed {removed} stale collab client(s) via live Sunshine API");
            }
        }
        let marker = collab_cert_marker_file(state_dir);
        if let Ok(stale_pem) = fs::read_to_string(&marker) {
            if !stale_pem.trim().is_empty() {
                Self::remove_from_sunshine_fallback(state_dir, stale_pem.trim());
            }
            let _ = fs::remove_file(&marker);
        }
    }

    async fn clear(&mut self, state_dir: &Path) {
        if let Some(handle) = self.pin_task.take() {
            handle.abort();
        }
        let had_active = self.active_session_key.take().is_some();
        let api_port = self.active_api_port;
        if had_active {
            if let Some(removed) = revoke_collab_clients_live(state_dir, api_port).await {
                println!("[nodedeck-mesh-daemon] live-revoked {removed} ephemeral collab client(s) via Sunshine API (zero restart)");
            }
        }
        if let Some(old_pem) = self.fallback_cert_pem.take() {
            Self::remove_from_sunshine_fallback(state_dir, &old_pem);
        }
        let _ = fs::remove_file(collab_cert_marker_file(state_dir));
    }

    async fn reconcile(&mut self, state_dir: &Path, active_room: Option<&CoopRoom>) {
        let desired_room = active_room
            .filter(|r| r.is_collab() && r.my_role == "host" && r.is_active_on_this_device && r.status != "ended");

        let desired_peer = desired_room.and_then(|r| {
            let peer = r.collab_peer.as_ref()?;
            let peer_ip = r
                .members
                .iter()
                .find(|m| m.role != "host" && !m.virtual_ip.trim().is_empty())
                .map(|m| m.virtual_ip.trim().to_string())
                .unwrap_or_else(|| {
                    let prefix = r.mesh.subnet.trim_end_matches(".0/24");
                    format!("{prefix}.2")
                });
            Some((r, peer, peer_ip))
        });

        match desired_peer {
            Some((room, peer, peer_ip)) => {
                let api_port = Self::resolve_api_port(state_dir, Some(room));
                let session_key = format!("{}:{}:{}", room.id, peer_ip, peer.device_name);
                if self.active_session_key.as_deref() == Some(session_key.as_str()) {
                    return;
                }
                self.clear(state_dir).await;
                self.active_api_port = api_port;

                // Primary path: Sunshine official zero-restart /api/pin approval!
                if ensure_sunshine_api_creds(state_dir, api_port).await.is_some() {
                    let expected_pin = derive_collab_pin(&room.id, &room.mesh.network_secret, &peer_ip);
                    let dir = state_dir.to_path_buf();
                    let p_ip = peer_ip.clone();
                    let p_name = peer.device_name.clone();
                    println!(
                        "[nodedeck-mesh-daemon] armed live zero-restart /api/pin approver for {} ({}) on 127.0.0.1:{}",
                        p_name, p_ip, api_port
                    );
                    let handle = tokio::spawn(async move {
                        let mut ticks: u32 = 0;
                        loop {
                            match approve_collab_pin_if_pending(&dir, api_port, &p_ip, &p_name, &expected_pin).await {
                                Some(true) => {
                                    println!(
                                        "[nodedeck-mesh-daemon] approved live Moonlight PIN pairing for {} ({}) — zero Sunshine restart!",
                                        p_name, p_ip
                                    );
                                }
                                _ => {}
                            }
                            ticks = ticks.saturating_add(1);
                            // Poll fast (300ms) for first 30s, then 1.5s in case collaborator reconnects.
                            let delay = if ticks < 100 {
                                Duration::from_millis(300)
                            } else {
                                Duration::from_millis(1500)
                            };
                            tokio::time::sleep(delay).await;
                        }
                    });
                    self.pin_task = Some(handle);
                    self.active_session_key = Some(session_key);
                    return;
                }

                // Fallback path (only if Sunshine Web API has custom user password):
                #[cfg(not(target_os = "macos"))]
                {
                    let pem = peer.cert_pem.trim().to_string();
                    if !pem.is_empty() {
                        let state_path = resolve_state_file_path(state_dir);
                        let cert = ControlPlaneClientCert {
                            device_id: format!("collab-ephemeral-{}", peer.device_name),
                            device_name: format!("Collab: {}", peer.device_name),
                            cert_pem: pem.clone(),
                            unique_id: peer.unique_id.clone(),
                        };
                        match sync_client_certs_to_state(&state_path, &[cert]) {
                            Ok(changed) => {
                                let _ = fs::write(collab_cert_marker_file(state_dir), &pem);
                                self.fallback_cert_pem = Some(pem);
                                self.active_session_key = Some(session_key);
                                if changed {
                                    println!(
                                        "[nodedeck-mesh-daemon] fallback injected ephemeral collab cert for {} -> reloading Sunshine",
                                        peer.device_name
                                    );
                                    Self::reload_local_sunshine(state_dir);
                                }
                            }
                            Err(err) => {
                                eprintln!("[nodedeck-mesh-daemon] failed to inject ephemeral collab cert: {err}");
                            }
                        }
                    }
                }
            }
            None => {
                if self.active_session_key.is_some() || self.fallback_cert_pem.is_some() {
                    println!("[nodedeck-mesh-daemon] collab session ended -> revoking ephemeral Sunshine access");
                    self.clear(state_dir).await;
                }
            }
        }
    }

    fn remove_from_sunshine_fallback(state_dir: &Path, cert_pem: &str) {
        #[cfg(target_os = "macos")]
        {
            let _ = (state_dir, cert_pem);
        }
        #[cfg(not(target_os = "macos"))]
        {
            let state_path = resolve_state_file_path(state_dir);
            match remove_client_cert_from_state(&state_path, cert_pem) {
                Ok(true) => {
                    println!(
                        "[nodedeck-mesh-daemon] fallback removed ephemeral collab cert -> reloading Sunshine"
                    );
                    Self::reload_local_sunshine(state_dir);
                }
                Ok(false) => {}
                Err(err) => {
                    eprintln!("[nodedeck-mesh-daemon] failed to remove ephemeral collab cert: {err}");
                }
            }
        }
    }

    #[cfg(not(target_os = "macos"))]
    fn try_reload_sunshine_via_ui_api(state_dir: &Path) -> bool {
        use std::io::{Read, Write};
        use std::net::{SocketAddr, TcpStream};

        let Ok(raw_port) = fs::read_to_string(state_dir.join("ui-port.txt")) else {
            return false;
        };
        let Ok(port) = raw_port.trim().parse::<u16>() else {
            return false;
        };
        if port == 0 {
            return false;
        }
        let ui_token = fs::read_to_string(state_dir.join("ui-token.txt"))
            .unwrap_or_default()
            .trim()
            .to_string();
        let addr = SocketAddr::from(([127, 0, 0, 1], port));
        let Ok(mut stream) = TcpStream::connect_timeout(&addr, Duration::from_secs(2)) else {
            return false;
        };
        let _ = stream.set_write_timeout(Some(Duration::from_secs(2)));
        let _ = stream.set_read_timeout(Some(Duration::from_secs(30)));
        let body = "{\"restart\":true}";
        let req = format!(
            "POST /api/local_host/start HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nX-NodeDeck-UI-Token: {ui_token}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
            body.len()
        );
        if stream.write_all(req.as_bytes()).is_err() {
            return false;
        }
        let mut resp = String::new();
        let _ = stream.read_to_string(&mut resp);
        resp.starts_with("HTTP/1.1 200") || resp.starts_with("HTTP/1.0 200")
    }

    #[cfg(not(target_os = "macos"))]
    fn reload_local_sunshine(state_dir: &Path) {
        use std::sync::atomic::AtomicBool;
        static RELOADING: AtomicBool = AtomicBool::new(false);
        if RELOADING.swap(true, Ordering::SeqCst) {
            return;
        }
        let dir = state_dir.to_path_buf();
        std::thread::spawn(move || {
            // Prefer delegating restart to the interactive GUI process (Windows Session 1 / desktop user)
            // so Sunshine always spawns inside the user's interactive desktop session with GPU & display capture.
            if Self::try_reload_sunshine_via_ui_api(&dir) {
                println!("[nodedeck-mesh-daemon] reloaded local Sunshine via interactive UI API");
                RELOADING.store(false, Ordering::SeqCst);
                return;
            }
            let (_, sun_http, _) = detect_local_sunshine(&dir);
            #[cfg(target_os = "linux")]
            {
                let _ = StdCommand::new("pkill").args(["-f", "sunshine|nodedeck-host"]).status();
                std::thread::sleep(Duration::from_millis(400));
                let _ = nodedeck_core::platform::linux::activate_user_sunshine(sun_http);
            }
            #[cfg(target_os = "windows")]
            {
                use std::os::windows::process::CommandExt;
                const CREATE_NO_WINDOW: u32 = 0x0800_0000;
                let mut k1 = StdCommand::new("taskkill");
                k1.args(["/F", "/IM", "nodedeck-host.exe", "/IM", "sunshine.exe"])
                    .creation_flags(CREATE_NO_WINDOW);
                let _ = k1.status();
                std::thread::sleep(Duration::from_millis(450));
                let _ = nodedeck_core::platform::windows::activate_local_sunshine(&dir, sun_http);
            }
            RELOADING.store(false, Ordering::SeqCst);
        });
    }
}

async fn poll_and_reconcile_guest_room(
    cp: &ControlPlaneClient,
    et_bin: &Path,
    state_dir: &Path,
    room_sup: &mut RoomTunnelSupervisor,
    mode: MeshRoutingMode,
) {
    let Some(mut guest) = load_guest_room(state_dir) else {
        if room_sup.child.is_some() || room_sup.active_key.is_some() {
            room_sup.stop(state_dir).await;
        }
        return;
    };
    if guest.guest_token.is_empty() || guest.server_url.is_empty() {
        clear_guest_room(state_dir);
        room_sup.stop(state_dir).await;
        return;
    }
    match cp.guest_get_room(&guest.server_url, &guest.guest_token).await {
        Ok(resp) => {
            if let Some(room) = resp.room {
                if room.status == "ended" {
                    println!("[nodedeck-mesh-daemon] guest room {} ended -> tearing down tunnel", room.room_code);
                    clear_guest_room(state_dir);
                    room_sup.stop(state_dir).await;
                    return;
                }
                guest.room = room.clone();
                save_guest_room(state_dir, &guest);
                room_sup
                    .reconcile_room(et_bin, state_dir, Some(&room), &guest.device_name, mode)
                    .await;
            } else {
                println!("[nodedeck-mesh-daemon] guest room cleared on server -> tearing down tunnel");
                clear_guest_room(state_dir);
                room_sup.stop(state_dir).await;
            }
        }
        Err(err) => {
            let msg = err.to_string();
            if msg.contains("401") || msg.contains("403") || msg.contains("404") || msg.contains("410") {
                println!("[nodedeck-mesh-daemon] guest token revoked ({msg}) -> tearing down tunnel");
                clear_guest_room(state_dir);
                room_sup.stop(state_dir).await;
            } else {
                // Transient network blip — keep existing guest room tunnel alive
                room_sup
                    .reconcile_room(et_bin, state_dir, Some(&guest.room), &guest.device_name, mode)
                    .await;
            }
        }
    }
}

#[cfg(unix)]
fn preserve_dir_owner(path: &Path) {
    use std::os::unix::fs::MetadataExt;
    if let Some(parent) = path.parent() {
        if let Ok(meta) = fs::metadata(parent) {
            let uid = meta.uid();
            let gid = meta.gid();
            if uid != 0 {
                let _ = std::os::unix::fs::chown(path, Some(uid), Some(gid));
            }
        }
    }
}

#[cfg(not(unix))]
fn preserve_dir_owner(_path: &Path) {}

fn current_exe_fingerprint() -> Option<(std::time::SystemTime, u64)> {
    let exe = std::env::current_exe().ok()?;
    let meta = fs::metadata(exe).ok()?;
    let mtime = meta.modified().ok()?;
    Some((mtime, meta.len()))
}

fn save_session(state_dir: &Path, session: &AccountSession) -> Result<()> {
    fs::create_dir_all(state_dir)?;
    let path = session_file(state_dir);
    let data = serde_json::to_string_pretty(session)?;
    fs::write(&path, data)?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = fs::set_permissions(&path, fs::Permissions::from_mode(0o600));
    }
    preserve_dir_owner(&path);
    Ok(())
}

fn default_device_name() -> String {
    hostname::get()
        .ok()
        .and_then(|s| s.into_string().ok())
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| "nodedeck-node".to_string())
}

fn current_ssh_user() -> String {
    std::env::var("USER")
        .or_else(|_| std::env::var("USERNAME"))
        .or_else(|_| std::env::var("LOGNAME"))
        .unwrap_or_else(|_| "user".to_string())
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
    let suffix = format!(
        "{:08x}",
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.subsec_nanos())
            .unwrap_or(0x12345678)
    );
    let id = format!("{}-{clean}-{suffix}", current_platform_name());
    let _ = fs::create_dir_all(state_dir);
    let _ = fs::write(id_file, &id);
    id
}

fn detect_local_sunshine(state_dir: &Path) -> (bool, u16, u16) {
    let mut http_port: u16 = 47989;
    #[allow(unused_mut)]
    let mut candidates = vec![
        state_dir.join("host.conf"),
        state_dir.join("host").join("host.conf"),
    ];
    // System daemon often runs as root with --state-dir /etc/nodedeck while nodedeck-host
    // runs under the desktop user's home directory (~/.config/nodedeck/host/host.conf).
    if let Some(sess) = load_session(state_dir) {
        let user = sess.ssh_user.trim();
        if !user.is_empty() && !user.contains('/') && !user.contains("..") {
            #[cfg(target_os = "linux")]
            {
                let home = if user == "root" {
                    PathBuf::from("/root")
                } else {
                    PathBuf::from("/home").join(user)
                };
                candidates.push(home.join(".config/nodedeck/host/host.conf"));
                candidates.push(home.join(".config/nodedeck/host.conf"));
            }
            #[cfg(target_os = "macos")]
            {
                let home = PathBuf::from("/Users").join(user);
                candidates.push(home.join("Library/Application Support/NodeDeck/host/host.conf"));
                candidates.push(home.join("Library/Application Support/NodeDeck/host.conf"));
            }
        }
    }
    for cand in candidates {
        if let Ok(txt) = fs::read_to_string(&cand) {
            let cfg = parse_host_conf(&txt);
            if let Some(p) = cfg.get("port").and_then(|s| s.parse::<u16>().ok()) {
                http_port = p;
                break;
            }
        }
    }
    let https_port = http_port.saturating_sub(5).max(1);
    let running = std::net::TcpStream::connect_timeout(
        &std::net::SocketAddr::from(([127, 0, 0, 1], http_port)),
        Duration::from_millis(250),
    )
    .is_ok();
    (running, http_port, https_port)
}

fn restart_user_mesh_service_if_linux() {
    #[cfg(target_os = "linux")]
    {
        let sys_active = StdCommand::new("systemctl")
            .args(["is-active", "--quiet", "nodedeck-mesh.service"])
            .status()
            .map(|s| s.success())
            .unwrap_or(false);
        if sys_active {
            return;
        }
        let _ = StdCommand::new("systemctl")
            .args(["--user", "enable", "--now", "nodedeck-mesh.service"])
            .status();
        let _ = StdCommand::new("systemctl")
            .args(["--user", "restart", "nodedeck-mesh.service"])
            .status();
    }
}

struct PidFileGuard(PathBuf);

impl Drop for PidFileGuard {
    fn drop(&mut self) {
        let _ = fs::remove_file(&self.0);
    }
}

pub fn run_from_args<I, T>(args: I) -> Result<()>
where
    I: IntoIterator<Item = T>,
    T: Into<std::ffi::OsString> + Clone,
{
    let cli = Cli::parse_from(args);
    let rt = tokio::runtime::Builder::new_multi_thread()
        .enable_all()
        .build()?;
    rt.block_on(run_cli(cli))
}

#[cfg(target_os = "windows")]
fn discover_windows_user_state_dir(pointer_file: &Path) -> Option<PathBuf> {
    if let Ok(raw) = fs::read_to_string(pointer_file) {
        let p = PathBuf::from(raw.trim());
        if !p.as_os_str().is_empty() && p.is_dir() {
            return Some(p);
        }
    }
    let users_root = Path::new(r"C:\Users");
    let mut best: Option<(std::time::SystemTime, PathBuf)> = None;
    if let Ok(entries) = fs::read_dir(users_root) {
        for entry in entries.flatten() {
            let cand = entry.path().join(r"AppData\Roaming\NodeDeck");
            if !cand.is_dir() {
                continue;
            }
            let marker = ["account.json", "settings.json", "hosts.json"]
                .iter()
                .map(|name| cand.join(name))
                .find(|f| f.is_file());
            if let Some(m) = marker {
                let mtime = fs::metadata(&m)
                    .and_then(|md| md.modified())
                    .unwrap_or(std::time::UNIX_EPOCH);
                if best.as_ref().map(|(t, _)| mtime > *t).unwrap_or(true) {
                    best = Some((mtime, cand));
                }
            }
        }
    }
    best.map(|(_, p)| p)
}

async fn run_cli(cli: Cli) -> Result<()> {
    let paths = default_platform_paths();
    let mut state_dir = cli.state_dir.unwrap_or_else(|| paths.state_dir.clone());
    let state_dir_file = cli.state_dir_file;
    let cp = ControlPlaneClient::new();

    match cli.command {
        Commands::Register {
            server,
            username,
            password,
            invite,
            device_name,
            role,
        } => {
            let dev_name = device_name.unwrap_or_else(default_device_name);
            let ssh_user = current_ssh_user();
            let device_id = get_or_create_device_id(&state_dir, &dev_name);
            let lan_ips = discover_lan_ips("");
            let resp = cp
                .register(
                    &server,
                    &username,
                    &password,
                    &invite,
                    &device_id,
                    &dev_name,
                    current_platform_name(),
                    &role,
                    &ssh_user,
                    &lan_ips,
                )
                .await?;
            finish_auth(&cp, &state_dir, &server, &ssh_user, resp).await?;
        }

        Commands::Login {
            server,
            username,
            password,
            device_name,
            role,
        } => {
            let dev_name = device_name.unwrap_or_else(default_device_name);
            let ssh_user = current_ssh_user();
            let device_id = get_or_create_device_id(&state_dir, &dev_name);
            let lan_ips = discover_lan_ips("");
            let resp = cp
                .login(
                    &server,
                    &username,
                    &password,
                    &device_id,
                    &dev_name,
                    current_platform_name(),
                    &role,
                    &ssh_user,
                    &lan_ips,
                )
                .await?;
            finish_auth(&cp, &state_dir, &server, &ssh_user, resp).await?;
        }

        Commands::Logout => {
            let _ = fs::remove_file(session_file(&state_dir));
            #[cfg(target_os = "linux")]
            {
                let _ = StdCommand::new("systemctl")
                    .args(["--user", "stop", "nodedeck-mesh.service"])
                    .status();
            }
            println!("Signed out.");
        }

        Commands::Status => {
            if let Some(sess) = load_session(&state_dir) {
                println!(
                    "Account: {} | Device: {} ({}) | Seed: {}",
                    sess.user.username,
                    sess.device.device_name,
                    sess.device.virtual_cidr,
                    sess.mesh.seed_uri
                );
            } else {
                println!("Account: not signed in (state_dir={})", state_dir.display());
            }
            let peers = fetch_live_peer_transports_direct(None);
            println!("Live EasyTier peers ({}):", peers.len());
            for p in peers {
                println!(
                    "  - {:<24} {:<15} {}",
                    p.hostname,
                    if p.ipv4.is_empty() { "-" } else { &p.ipv4 },
                    p.detailed_badge()
                );
            }
        }

        Commands::AccessPassword => {
            let (user_dir, _) = headless_peer_auth::resolve_user_nodedeck_dir(&state_dir, "");
            let access_file = user_dir.join("host_access.json");
            let store = nodedeck_core::host_access::HostAccessStore::load_or_create(access_file.clone());
            println!("Pairing Code (Local Access Password): {}", store.current_password());
            println!("Trusted devices: {}", store.authorized_clients().len());
            println!("File: {}", access_file.display());
        }

        Commands::Daemon => {
            #[cfg(target_os = "windows")]
            {
                install_windows_shutdown_guards();
                // Silently ensure Windows Firewall rules (EasyTier/Room/Voice 28443-28445,
                // Remote Desktop 47984/47989/48010/47998-48000, PeerFS 48025) & start sshd if
                // already installed — zero extra UAC prompts and zero console windows.
                std::thread::spawn(|| {
                    use std::os::windows::process::CommandExt;
                    const CREATE_NO_WINDOW: u32 = 0x0800_0000;
                    let fw_rules: &[(&str, &str, &str)] = &[
                        ("NodeDeck EasyTier Mesh UDP", "UDP", "11010,28443-28445,48026"),
                        ("NodeDeck Remote Desktop TCP", "TCP", "47984,47989,48010"),
                        ("NodeDeck Remote Desktop UDP", "UDP", "47998-48000,48002,48010"),
                        ("NodeDeck PeerFS TCP", "TCP", "48025"),
                    ];
                    for (name, proto, ports) in fw_rules {
                        let exists = std::process::Command::new("netsh")
                            .args(["advfirewall", "firewall", "show", "rule", &format!("name={name}")])
                            .creation_flags(CREATE_NO_WINDOW)
                            .output()
                            .map(|o| o.status.success())
                            .unwrap_or(false);
                        if !exists {
                            let _ = std::process::Command::new("netsh")
                                .args([
                                    "advfirewall", "firewall", "add", "rule",
                                    &format!("name={name}"),
                                    "dir=in", "action=allow",
                                    &format!("protocol={proto}"),
                                    &format!("localport={ports}"),
                                ])
                                .creation_flags(CREATE_NO_WINDOW)
                                .output();
                        }
                    }
                    // Start OpenSSH Server silently if installed and currently stopped.
                    let _ = std::process::Command::new("sc")
                        .args(["config", "sshd", "start=", "auto"])
                        .creation_flags(CREATE_NO_WINDOW)
                        .output();
                    let _ = std::process::Command::new("sc")
                        .args(["start", "sshd"])
                        .creation_flags(CREATE_NO_WINDOW)
                        .output();
                });
            }

            let boot_exe_fp = current_exe_fingerprint();

            // When launched via MSI SYSTEM Scheduled Task (`--state-dir-file`), publish our
            // system PID file immediately so non-elevated NodeDeck.exe sees the daemon is live
            // and never pops a UAC prompt, then resolve (or wait for) the active user's state_dir.
            let _sys_pid_guard = if let Some(ref ptr_file) = state_dir_file {
                let guard = ptr_file.parent().map(|dir| {
                    let _ = fs::create_dir_all(dir);
                    let sys_pid = dir.join("mesh-daemon.pid");
                    let _ = fs::write(&sys_pid, std::process::id().to_string());
                    PidFileGuard(sys_pid)
                });
                loop {
                    if is_shutdown_requested() {
                        return Ok(());
                    }
                    #[cfg(target_os = "windows")]
                    let resolved = discover_windows_user_state_dir(ptr_file);
                    #[cfg(not(target_os = "windows"))]
                    let resolved = fs::read_to_string(ptr_file)
                        .ok()
                        .map(|s| PathBuf::from(s.trim()))
                        .filter(|p| p.is_dir());
                    if let Some(dir) = resolved {
                        state_dir = dir;
                        break;
                    }
                    tokio::time::sleep(Duration::from_millis(1500)).await;
                }
                guard
            } else {
                None
            };

            let _ = fs::create_dir_all(&state_dir);
            let pid_file = state_dir.join("mesh-daemon.pid");
            let _ = fs::write(&pid_file, std::process::id().to_string());
            preserve_dir_owner(&pid_file);
            let _pid_guard = PidFileGuard(pid_file);
            let ver_marker = state_dir.join(".daemon-version");
            let _ = fs::write(&ver_marker, env!("CARGO_PKG_VERSION"));
            preserve_dir_owner(&ver_marker);

            let mut et_candidates = Vec::new();
            if let Ok(exe) = std::env::current_exe() {
                if let Some(dir) = exe.parent() {
                    #[cfg(windows)]
                    et_candidates.push(dir.join("easytier-core.exe"));
                    #[cfg(not(windows))]
                    et_candidates.push(dir.join("easytier-core"));
                }
            }
            et_candidates.extend(paths.easytier_core_candidates.iter().cloned());
            let et_bin = resolve_first_executable(&et_candidates)
                .context("easytier-core binary not found")?;
            let toml_path = runtime_toml_file(&state_dir);
            let mut room_sup = RoomTunnelSupervisor::new();
            let mut collab_guard = CollabCertGuard::new();
            #[cfg(not(target_os = "macos"))]
            let mut stale_reaper = StaleSessionReaper::new();
            let shared_updater = nodedeck_core::updater::UpdateManager::new();
            let headless_peer = headless_peer_auth::HeadlessPeerHandle::start_with_updater(
                state_dir.clone(),
                Arc::clone(&shared_updater),
            );
            // Spawn privileged daemon remote-update handoff poller (Windows SYSTEM / Linux root / macOS root).
            // Allows non-privileged GUI/engine `/peer/v1/update/install` to trigger unattended official updates
            // with zero UAC / pkexec / sudo prompt by writing `remote-update-trigger.json`.
            {
                let upd_poll = Arc::clone(&shared_updater);
                let sd_poll = state_dir.clone();
                tokio::spawn(async move {
                    loop {
                        tokio::time::sleep(Duration::from_secs(2)).await;
                        let mut trigger_dir: Option<PathBuf> = None;
                        if nodedeck_core::updater::take_remote_update_trigger(&sd_poll).is_some() {
                            trigger_dir = Some(sd_poll.clone());
                        }
                        #[cfg(target_os = "linux")]
                        if trigger_dir.is_none() {
                            let hint = load_session(&sd_poll)
                                .map(|s| s.ssh_user)
                                .unwrap_or_default();
                            let (user_dir, _) =
                                headless_peer_auth::resolve_user_nodedeck_dir(&sd_poll, &hint);
                            if user_dir != sd_poll
                                && nodedeck_core::updater::take_remote_update_trigger(&user_dir)
                                    .is_some()
                            {
                                trigger_dir = Some(user_dir);
                            }
                        }
                        let Some(status_dir) = trigger_dir else {
                            continue;
                        };
                        let cur = upd_poll.snapshot();
                        if matches!(cur.state.as_str(), "downloading" | "verifying" | "installing") {
                            continue;
                        }
                        let upd_run = Arc::clone(&upd_poll);
                        tokio::spawn(async move {
                            let write_status = |s: &nodedeck_core::updater::UpdateSnapshot| {
                                let _ = nodedeck_core::updater::write_remote_update_status(
                                    &status_dir,
                                    s,
                                );
                                preserve_dir_owner(&status_dir.join(nodedeck_core::updater::REMOTE_UPDATE_STATUS_FILE));
                            };
                            match upd_run.check_latest(true).await {
                                Ok(snap) => {
                                    write_status(&snap);
                                    if !snap.has_update || snap.download_url.is_empty() {
                                        return;
                                    }
                                    if let Err(e) = upd_run
                                        .start_download_and_install_with_mode(
                                            nodedeck_core::updater::UpdateInstallMode::Unattended,
                                            || {},
                                        )
                                        .await
                                    {
                                        let mut err_snap = upd_run.snapshot();
                                        err_snap.state = "error".to_string();
                                        err_snap.message = e.to_string();
                                        write_status(&err_snap);
                                        return;
                                    }
                                    for _ in 0..1200 {
                                        let s = upd_run.snapshot();
                                        write_status(&s);
                                        if !matches!(
                                            s.state.as_str(),
                                            "downloading" | "verifying"
                                        ) {
                                            break;
                                        }
                                        tokio::time::sleep(Duration::from_millis(300)).await;
                                    }
                                }
                                Err(e) => {
                                    let mut err_snap = upd_run.snapshot();
                                    err_snap.state = "error".to_string();
                                    err_snap.message = e.to_string();
                                    write_status(&err_snap);
                                }
                            }
                        });
                    }
                });
            }
            collab_guard.scrub_stale_on_startup(&state_dir).await;
            {
                let boot_sd = state_dir.clone();
                let _ = tokio::task::spawn_blocking(move || {
                    headless_peer_auth::cleanup_orphaned_vdisplay_on_boot(&boot_sd);
                })
                .await;
            }
            #[cfg(unix)]
            let mut sigterm = tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate()).ok();

            let run_shutdown_cleanup = |sd: &Path| {
                let sd_owned = sd.to_path_buf();
                async move {
                    let _ = tokio::task::spawn_blocking(move || {
                        headless_peer_auth::restore_on_shutdown(&sd_owned);
                    })
                    .await;
                }
            };

            loop {
                if is_shutdown_requested() {
                    collab_guard.clear(&state_dir).await;
                    room_sup.stop(&state_dir).await;
                    run_shutdown_cleanup(&state_dir).await;
                    return Ok(());
                }
                if let (Some(boot), Some(now)) = (boot_exe_fp, current_exe_fingerprint()) {
                    if now != boot {
                        println!("[nodedeck-mesh-daemon] binary updated on disk -> exiting cleanly so supervisor respawns new version");
                        collab_guard.clear(&state_dir).await;
                        room_sup.stop(&state_dir).await;
                        run_shutdown_cleanup(&state_dir).await;
                        return Ok(());
                    }
                }
                let loaded = load_session(&state_dir).filter(|s| !s.token.is_empty());
                let Some(mut sess) = loaded else {
                    headless_peer.clear_session();
                    // Accountless Guest mode: even when not signed in, supervise any active
                    // guest_room.json (Co-op Game Room or Remote Collaboration session)!
                    collab_guard.clear(&state_dir).await;
                    let mode = load_routing_mode(&state_dir);
                    poll_and_reconcile_guest_room(&cp, &et_bin, &state_dir, &mut room_sup, mode).await;
                    #[cfg(unix)]
                    let sigterm_fut = async {
                        if let Some(ref mut s) = sigterm {
                            let _ = s.recv().await;
                        } else {
                            std::future::pending::<()>().await;
                        }
                    };
                    #[cfg(not(unix))]
                    let sigterm_fut = std::future::pending::<()>();
                    tokio::select! {
                        _ = tokio::time::sleep(Duration::from_secs(3)) => {}
                        _ = shutdown_notify().notified() => {
                            collab_guard.clear(&state_dir).await;
                            room_sup.stop(&state_dir).await;
                            run_shutdown_cleanup(&state_dir).await;
                            return Ok(());
                        }
                        _ = tokio::signal::ctrl_c() => {
                            collab_guard.clear(&state_dir).await;
                            room_sup.stop(&state_dir).await;
                            run_shutdown_cleanup(&state_dir).await;
                            return Ok(());
                        }
                        _ = sigterm_fut => {
                            collab_guard.clear(&state_dir).await;
                            room_sup.stop(&state_dir).await;
                            run_shutdown_cleanup(&state_dir).await;
                            return Ok(());
                        }
                    }
                    continue;
                };

                headless_peer.update_session(
                    &sess.mesh.network_name,
                    &sess.mesh.network_secret,
                    &sess.ssh_user,
                );
                let active_ips = discover_lan_ips(&sess.device.virtual_cidr);
                let (sun_on, sun_http, sun_https) = detect_local_sunshine(&state_dir);
                match cp
                    .heartbeat(
                        &sess.server_url,
                        &sess.token,
                        &sess.device.device_name,
                        current_platform_name(),
                        if sun_on { "both" } else { &sess.device.role },
                        &sess.ssh_user,
                        sess.device.ssh_port,
                        sun_http,
                        sun_https,
                        sun_on,
                        &active_ips,
                    )
                    .await
                {
                    Ok(resp) => {
                        // Guard against concurrent logout or account switch while heartbeat was in flight:
                        // NEVER overwrite disk account.json with a stale user's session!
                        let cur_disk = load_session(&state_dir);
                        if cur_disk.as_ref().map(|d| d.token.as_str()) != Some(sess.token.as_str()) {
                            println!("[nodedeck-mesh-daemon] account changed or signed out during boot heartbeat; aborting stale write");
                            continue;
                        }
                        let pending = resp.pending_commands.clone();
                        sess = AccountSession::from_response(
                            &sess.server_url,
                            &sess.token,
                            &sess.ssh_user,
                            resp,
                        );
                        let _ = save_session(&state_dir, &sess);
                        handle_certs_keys_and_commands(&cp, &state_dir, &sess, &pending).await;
                    }
                    Err(e) if e.is_unauthorized() => {
                        println!("[nodedeck-mesh-daemon] session token revoked (HTTP 401); clearing stale session and staying idle");
                        if load_session(&state_dir).as_ref().map(|d| d.token.as_str()) == Some(sess.token.as_str()) {
                            let _ = fs::remove_file(session_file(&state_dir));
                        }
                        collab_guard.clear(&state_dir).await;
                        room_sup.stop(&state_dir).await;
                        tokio::time::sleep(Duration::from_secs(3)).await;
                        continue;
                    }
                    Err(_) => {}
                }

                let active_key = sess.mesh_identity_key();
                let active_mode = load_routing_mode(&state_dir);
                let toml = build_easytier_runtime_toml_with_mode(
                    &sess,
                    &active_ips,
                    platform_dev_name(),
                    active_mode,
                );
                fs::create_dir_all(&state_dir)?;
                fs::write(&toml_path, &toml)?;
                #[cfg(unix)]
                {
                    use std::os::unix::fs::PermissionsExt;
                    let _ = fs::set_permissions(&toml_path, fs::Permissions::from_mode(0o600));
                }
                preserve_dir_owner(&toml_path);

                println!(
                    "[nodedeck-mesh-daemon] starting easytier-core for {} ({}) mode={} seed={}",
                    sess.device.device_name,
                    sess.device.virtual_cidr,
                    active_mode.as_str(),
                    sess.mesh.seed_uri
                );
                let mut et_cmd = Command::new(&et_bin);
                if let Some(et_dir) = et_bin.parent() {
                    et_cmd.current_dir(et_dir);
                }
                et_cmd.args(["-c", &toml_path.to_string_lossy()]);
                #[cfg(target_os = "windows")]
                {
                    et_cmd.creation_flags(0x0800_0000);
                }
                let mut child = et_cmd
                    .spawn()
                    .context("failed to spawn easytier-core")?;
                // Stagger second WinTUN adapter creation slightly on Windows to avoid SetupAPI race.
                #[cfg(target_os = "windows")]
                if sess.active_room.is_some() || load_guest_room(&state_dir).is_some() {
                    tokio::time::sleep(Duration::from_millis(1200)).await;
                }
                if sess.active_room.is_some() {
                    room_sup.reconcile(&et_bin, &state_dir, &sess, active_mode).await;
                } else {
                    poll_and_reconcile_guest_room(&cp, &et_bin, &state_dir, &mut room_sup, active_mode).await;
                }
                collab_guard.reconcile(&state_dir, sess.active_room.as_ref()).await;

                let mut hb_ticks: u32 = 0;
                loop {
                    #[cfg(unix)]
                    let sigterm_fut = async {
                        if let Some(ref mut s) = sigterm {
                            let _ = s.recv().await;
                        } else {
                            std::future::pending::<()>().await;
                        }
                    };
                    #[cfg(not(unix))]
                    let sigterm_fut = std::future::pending::<()>();
                    tokio::select! {
                        status = child.wait() => {
                            if is_shutdown_requested() {
                                collab_guard.clear(&state_dir).await;
                                room_sup.stop(&state_dir).await;
                                run_shutdown_cleanup(&state_dir).await;
                                return Ok(());
                            }
                            #[cfg(target_os = "windows")]
                            if let Ok(ref st) = status {
                                if is_windows_shutdown_exit_code(st) {
                                    eprintln!("[nodedeck-mesh-daemon] easytier-core exited with OS shutdown code ({st:?}); waiting cleanly");
                                    collab_guard.clear(&state_dir).await;
                                    room_sup.stop(&state_dir).await;
                                    run_shutdown_cleanup(&state_dir).await;
                                    tokio::select! {
                                        _ = tokio::time::sleep(Duration::from_secs(8)) => {}
                                        _ = shutdown_notify().notified() => return Ok(()),
                                    }
                                    if is_shutdown_requested() {
                                        return Ok(());
                                    }
                                    break;
                                }
                            }
                            eprintln!("[nodedeck-mesh-daemon] easytier-core exited ({status:?}), restarting in 2s");
                            tokio::select! {
                                _ = tokio::time::sleep(Duration::from_secs(2)) => {}
                                _ = shutdown_notify().notified() => {
                                    collab_guard.clear(&state_dir).await;
                                    room_sup.stop(&state_dir).await;
                                    run_shutdown_cleanup(&state_dir).await;
                                    return Ok(());
                                }
                            }
                            break;
                        }
                        _ = shutdown_notify().notified() => {
                            let _ = child.kill().await;
                            collab_guard.clear(&state_dir).await;
                            room_sup.stop(&state_dir).await;
                            run_shutdown_cleanup(&state_dir).await;
                            return Ok(());
                        }
                        _ = tokio::time::sleep(Duration::from_secs(2)) => {
                            hb_ticks += 1;
                            // Auto-restart on daemon binary upgrade: only trigger when the on-disk
                            // daemon binary still exists and its fingerprint actually changed.
                            // Transient None (e.g. during atomic app replacement) must NOT drop mesh.
                            if hb_ticks % 5 == 0 {
                                if let (Some(boot), Some(now)) = (boot_exe_fp, current_exe_fingerprint()) {
                                    if now != boot {
                                        println!("[nodedeck-mesh-daemon] binary updated on disk -> stopping easytier-core and exiting for respawn");
                                        let _ = child.kill().await;
                                        collab_guard.clear(&state_dir).await;
                                        room_sup.stop(&state_dir).await;
                                        run_shutdown_cleanup(&state_dir).await;
                                        return Ok(());
                                    }
                                }
                            }
                            // Instant (<2s) hot-reload when the user switches Latency vs Quality mode in the GUI.
                            let now_mode = load_routing_mode(&state_dir);
                            if now_mode != active_mode {
                                println!(
                                    "[nodedeck-mesh-daemon] routing mode changed ({} -> {}) -> reloading easytier-core",
                                    active_mode.as_str(),
                                    now_mode.as_str()
                                );
                                let _ = child.kill().await;
                                let _ = child.wait().await;
                                break;
                            }
                            // Instant (<2s) room tunnel reconciliation whenever the UI writes a newly
                            // joined/activated room to account.json or guest_room.json on disk.
                            if let Some(ref disk_quick) = load_session(&state_dir) {
                                if disk_quick.token == sess.token && disk_quick.active_room.is_some() {
                                    room_sup.reconcile(&et_bin, &state_dir, disk_quick, now_mode).await;
                                }
                            }
                            // During active remote assistance, poll every 2s so ephemeral cert injection
                            // happens almost instantaneously once the collaborator clicks Accept.
                            let fast_collab_poll = sess.active_room.as_ref().map(|r| r.is_collab()).unwrap_or(false);
                            if !fast_collab_poll && hb_ticks % 2 != 0 {
                                continue;
                            }
                            let disk_sess = match load_session(&state_dir) {
                                Some(d) => d,
                                None => {
                                    // Distinguish genuine sign-out (account.json deleted) from transient
                                    // concurrent-write I/O glitches so we never spuriously tear down tunnels.
                                    if session_file(&state_dir).exists() {
                                        continue;
                                    }
                                    println!("[nodedeck-mesh-daemon] signed out, stopping easytier-core");
                                    let _ = child.kill().await;
                                    let _ = child.wait().await;
                                    collab_guard.clear(&state_dir).await;
                                    room_sup.stop(&state_dir).await;
                                    run_shutdown_cleanup(&state_dir).await;
                                    break;
                                }
                            };
                            if disk_sess.token.is_empty() {
                                let _ = child.kill().await;
                                let _ = child.wait().await;
                                collab_guard.clear(&state_dir).await;
                                room_sup.stop(&state_dir).await;
                                run_shutdown_cleanup(&state_dir).await;
                                break;
                            }
                            if disk_sess.token != sess.token
                                || disk_sess.user.username != sess.user.username
                                || disk_sess.device.device_id != sess.device.device_id
                            {
                                println!(
                                    "[nodedeck-mesh-daemon] account switched on disk ({} -> {}), reloading easytier-core",
                                    sess.user.username, disk_sess.user.username
                                );
                                let _ = child.kill().await;
                                let _ = child.wait().await;
                                collab_guard.clear(&state_dir).await;
                                room_sup.stop(&state_dir).await;
                                break;
                            }
                            let now_ips = discover_lan_ips(&sess.device.virtual_cidr);
                            let _ = &active_ips;
                            let (sun_on, sun_http, sun_https) = detect_local_sunshine(&state_dir);
                            // Unconditional local stale-session + virtual-display safety watchdog (~4s cadence,
                            // runs even if control plane is unreachable or offline!):
                            // 1. Keeps display awake while an active stream is running.
                            // 2. Tears down orphaned headless Linux virtual display via watchdog_tick_headless_vdisplay.
                            // 3. Immediately disables virtual display when stale_reaper cancels a dead Sunshine session!
                            #[cfg(not(target_os = "macos"))]
                            {
                                #[cfg(target_os = "windows")]
                                let (reap_dir, reap_user, sun_busy) = (
                                    state_dir.clone(),
                                    None::<String>,
                                    sun_on && nodedeck_core::platform::windows::has_active_stream_session(sun_http),
                                );
                                #[cfg(target_os = "linux")]
                                let (reap_dir, reap_user, sun_busy) = {
                                    let (ud, uu) = headless_peer_auth::resolve_user_nodedeck_dir(&state_dir, &sess.ssh_user);
                                    let b = sun_on && nodedeck_core::platform::linux::has_active_stream_session(sun_http);
                                    (ud, uu, b)
                                };
                                #[cfg(target_os = "windows")]
                                if sun_busy {
                                    nodedeck_core::platform::windows::pulse_keep_display_awake();
                                }
                                #[cfg(target_os = "linux")]
                                {
                                    if sun_busy {
                                        nodedeck_core::platform::linux::wake_display_and_prevent_sleep(35);
                                    }
                                    let wd_sd = state_dir.clone();
                                    let wd_user = sess.ssh_user.clone();
                                    let _ = tokio::task::spawn_blocking(move || {
                                        headless_peer_auth::watchdog_tick_headless_vdisplay(&wd_sd, &wd_user, sun_busy);
                                    })
                                    .await;
                                }
                                if sun_on {
                                    let reaped = stale_reaper
                                        .tick(&reap_dir, sun_http, reap_user.as_deref(), sun_busy)
                                        .await;
                                    #[cfg(target_os = "linux")]
                                    if reaped {
                                        let wd_sd = state_dir.clone();
                                        let wd_user = sess.ssh_user.clone();
                                        let _ = tokio::task::spawn_blocking(move || {
                                            headless_peer_auth::force_disable_headless_vdisplay(&wd_sd, &wd_user);
                                        })
                                        .await;
                                    }
                                    #[cfg(not(target_os = "linux"))]
                                    let _ = reaped;
                                }
                            }
                            match cp.heartbeat(
                                &sess.server_url,
                                &sess.token,
                                &sess.device.device_name,
                                current_platform_name(),
                                if sun_on { "both" } else { &sess.device.role },
                                &sess.ssh_user,
                                sess.device.ssh_port,
                                sun_http,
                                sun_https,
                                sun_on,
                                &now_ips,
                            ).await {
                                Ok(resp) => {
                                    // Re-verify disk account.json BEFORE writing: if the user signed out or
                                    // switched accounts while heartbeat was in flight, DO NOT resurrect the old account!
                                    let latest_disk = load_session(&state_dir);
                                    if latest_disk.as_ref().map(|d| d.token.as_str()) != Some(sess.token.as_str()) {
                                        println!("[nodedeck-mesh-daemon] account changed or signed out during heartbeat; stopping old mesh without overwriting account.json");
                                        let _ = child.kill().await;
                                        collab_guard.clear(&state_dir).await;
                                        room_sup.stop(&state_dir).await;
                                        break;
                                    }
                                    let pending = resp.pending_commands.clone();
                                    sess = AccountSession::from_response(&sess.server_url, &sess.token, &sess.ssh_user, resp);
                                    let _ = save_session(&state_dir, &sess);
                                    handle_certs_keys_and_commands(&cp, &state_dir, &sess, &pending).await;
                                    if sess.active_room.is_some() {
                                        room_sup.reconcile(&et_bin, &state_dir, &sess, now_mode).await;
                                    } else {
                                        poll_and_reconcile_guest_room(&cp, &et_bin, &state_dir, &mut room_sup, now_mode).await;
                                    }
                                    collab_guard.reconcile(&state_dir, sess.active_room.as_ref()).await;
                                    if sess.mesh_identity_key() != active_key {
                                        println!("[nodedeck-mesh-daemon] mesh identity or seed_uri changed -> reloading easytier-core");
                                        let _ = child.kill().await;
                                        break;
                                    }
                                }
                                Err(e) if e.is_unauthorized() => {
                                    println!("[nodedeck-mesh-daemon] token revoked (HTTP 401), stopping easytier-core");
                                    if load_session(&state_dir).as_ref().map(|d| d.token.as_str()) == Some(sess.token.as_str()) {
                                        let _ = fs::remove_file(session_file(&state_dir));
                                    }
                                    let _ = child.kill().await;
                                    collab_guard.clear(&state_dir).await;
                                    room_sup.stop(&state_dir).await;
                                    run_shutdown_cleanup(&state_dir).await;
                                    break;
                                }
                                Err(_) => {}
                            }
                        }
                        _ = tokio::signal::ctrl_c() => {
                            let _ = child.kill().await;
                            collab_guard.clear(&state_dir).await;
                            room_sup.stop(&state_dir).await;
                            run_shutdown_cleanup(&state_dir).await;
                            return Ok(());
                        }
                        _ = sigterm_fut => {
                            let _ = child.kill().await;
                            collab_guard.clear(&state_dir).await;
                            room_sup.stop(&state_dir).await;
                            run_shutdown_cleanup(&state_dir).await;
                            return Ok(());
                        }
                    }
                }
            }
        }
    }

    Ok(())
}

async fn finish_auth(
    cp: &ControlPlaneClient,
    state_dir: &Path,
    server: &str,
    ssh_user: &str,
    resp: nodedeck_core::ControlPlaneStateResponse,
) -> Result<()> {
    let pending = resp.pending_commands.clone();
    let sess = AccountSession::from_response(server, "", ssh_user, resp);
    save_session(state_dir, &sess)?;
    let toml = build_easytier_runtime_toml_with_mode(
        &sess,
        &discover_lan_ips(&sess.device.virtual_cidr),
        platform_dev_name(),
        load_routing_mode(state_dir),
    );
    fs::write(runtime_toml_file(state_dir), toml)?;
    handle_certs_keys_and_commands(cp, state_dir, &sess, &pending).await;
    restart_user_mesh_service_if_linux();
    println!(
        "Signed in as {} -> {} ({})",
        sess.user.username, sess.device.device_name, sess.device.virtual_cidr
    );
    Ok(())
}

#[cfg(target_os = "windows")]
fn is_interactive_gui_running() -> bool {
    use std::os::windows::process::CommandExt;
    const CREATE_NO_WINDOW: u32 = 0x0800_0000;
    let mut cmd = StdCommand::new("tasklist");
    cmd.args(["/FI", "IMAGENAME eq NodeDeck.exe", "/NH"])
        .creation_flags(CREATE_NO_WINDOW);
    match cmd.output() {
        Ok(out) if out.status.success() => String::from_utf8_lossy(&out.stdout)
            .to_ascii_lowercase()
            .contains("nodedeck.exe"),
        _ => false,
    }
}

#[cfg(target_os = "linux")]
fn is_interactive_gui_running() -> bool {
    if let Ok(entries) = fs::read_dir("/proc") {
        for entry in entries.flatten() {
            let fname = entry.file_name();
            let s = fname.to_string_lossy();
            if !s.bytes().all(|b| b.is_ascii_digit()) {
                continue;
            }
            if let Ok(raw) = fs::read(entry.path().join("cmdline")) {
                if let Some(arg0) = raw.split(|&b| b == 0).next() {
                    let arg0_str = String::from_utf8_lossy(arg0);
                    if Path::new(arg0_str.as_ref())
                        .file_name()
                        .map(|n| n == "nodedeck_flutter" || n == "nodedeck-engine" || n == "nodedeck-desktop")
                        .unwrap_or(false)
                    {
                        return true;
                    }
                }
            }
        }
    }
    false
}

async fn handle_certs_keys_and_commands(
    cp: &ControlPlaneClient,
    state_dir: &Path,
    sess: &AccountSession,
    pending: &[nodedeck_core::ControlPlanePendingCommand],
) {
    // Zero-Trust LAN Security:
    // Do NOT auto-inject same-account SSH public keys into authorized_keys and do NOT auto-merge
    // same-account Moonlight client certificates into Sunshine host_state.json!
    // Friends sharing the same account get full P2P LAN gaming (10.99.0.x), while Remote Desktop /
    // File Transfer / Clipboard strictly require entering this host's local Access Password via
    // POST /peer/v1/authorize (TCP 48025).
    let _ = (cp, state_dir, sess);
    #[cfg(target_os = "macos")]
    let _ = pending;
    // On macOS, NodeDeck.app runs inside the user's Aqua GUI session (with Screen Recording TCC)
    // and is the sole owner of `activate_host` / `sync_certs` commands so the root mesh daemon
    // must not swallow and prematurely ACK them.
    #[cfg(not(target_os = "macos"))]
    {
        let (_, sun_http, sun_https) = detect_local_sunshine(state_dir);

        for cmd in pending {
            if cmd.action == "activate_host" || cmd.action == "sync_certs" {
                let is_activate = cmd.action == "activate_host";
                if is_activate && is_interactive_gui_running() {
                    // When the interactive GUI (`NodeDeck.exe` / `nodedeck-desktop`) is running,
                    // let the GUI session consume and ACK `activate_host` so display-wake APIs
                    // run inside the user's interactive desktop session rather than Session 0 / root.
                    continue;
                }
                #[cfg(target_os = "linux")]
                let host_ready = if is_activate {
                    nodedeck_core::platform::linux::activate_user_sunshine(sun_http)
                } else {
                    nodedeck_core::platform::linux::is_local_port_open(sun_http)
                };
                #[cfg(target_os = "windows")]
                let host_ready = if is_activate {
                    nodedeck_core::platform::windows::activate_local_sunshine(state_dir, sun_http)
                } else {
                    nodedeck_core::platform::windows::is_local_port_open(sun_http)
                };
                let _ = cp
                    .ack_command(
                        &sess.server_url,
                        &sess.token,
                        cmd.id,
                        if host_ready || !is_activate { "done" } else { "failed" },
                        json!({
                            "sunshine_enabled": host_ready,
                            "sunshine_http_port": sun_http,
                            "sunshine_https_port": sun_https,
                            "error": if host_ready || !is_activate { "" } else { "Local host did not listen on streaming port within timeout" },
                        }),
                    )
                    .await;
            }
        }
    }
}
