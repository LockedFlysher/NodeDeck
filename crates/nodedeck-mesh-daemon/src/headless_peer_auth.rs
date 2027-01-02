//! Headless Linux Peer Auth & Display Control listener (TCP :48025) for `nodedeck-mesh-daemon`.
//!
//! Ensures headless Linux servers (e.g. GPU workstations running `nodedeck-mesh-daemon` +
//! `nodedeck-host.service` without the desktop GUI open) always accept unified Pairing Code
//! (`POST /peer/v1/authorize`) and Privacy Screen (`POST /peer/v1/privacy`) requests 24/7.
//! If `nodedeck-desktop` GUI already owns TCP 48025, this server yields gracefully and retries.

#[cfg(target_os = "linux")]
use std::net::SocketAddr;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
#[cfg(target_os = "linux")]
use std::time::Duration;

#[cfg(target_os = "linux")]
use nodedeck_core::host_access::{HostAccessStore, HostAccessVerifyResult};
use nodedeck_core::peer_protocol::derive_auth_token;
#[cfg(target_os = "linux")]
use nodedeck_core::peer_protocol::{is_allowed_mesh_or_loopback_ip, PEER_FILE_AGENT_PORT};
#[cfg(target_os = "linux")]
use nodedeck_core::platform::constant_time_eq;
#[cfg(target_os = "linux")]
use nodedeck_core::sunshine::{
    resolve_state_file_path, revoke_client_certs_from_state, sync_client_certs_to_state,
};
#[cfg(target_os = "linux")]
use nodedeck_core::ControlPlaneClientCert;
#[cfg(target_os = "linux")]
use serde_json::{json, Value};
#[cfg(target_os = "linux")]
use tokio::io::{AsyncReadExt, AsyncWriteExt};
#[cfg(target_os = "linux")]
use tokio::net::{TcpListener, TcpStream};

use crate::load_session;

#[derive(Clone)]
pub struct HeadlessPeerHandle {
    auth_token: Arc<Mutex<String>>,
    ssh_user: Arc<Mutex<String>>,
    #[allow(dead_code)]
    pub updater: Arc<nodedeck_core::updater::UpdateManager>,
    #[cfg(target_os = "linux")]
    access_store: Arc<Mutex<Option<(PathBuf, Arc<HostAccessStore>)>>>,
}

impl HeadlessPeerHandle {
    #[allow(dead_code)]
    pub fn start(state_dir: PathBuf) -> Self {
        Self::start_with_updater(state_dir, nodedeck_core::updater::UpdateManager::new())
    }

    pub fn start_with_updater(
        state_dir: PathBuf,
        updater: Arc<nodedeck_core::updater::UpdateManager>,
    ) -> Self {
        let handle = Self {
            auth_token: Arc::new(Mutex::new(String::new())),
            ssh_user: Arc::new(Mutex::new(String::new())),
            updater,
            #[cfg(target_os = "linux")]
            access_store: Arc::new(Mutex::new(None)),
        };
        #[cfg(target_os = "linux")]
        {
            nodedeck_core::warm_local_metrics_cache();
            let h = handle.clone();
            tokio::spawn(async move {
                run_headless_peer_loop(state_dir, h).await;
            });
        }
        #[cfg(not(target_os = "linux"))]
        {
            let _ = state_dir;
        }
        handle
    }

    pub fn update_session(&self, network_name: &str, network_secret: &str, ssh_user: &str) {
        let tok = if !network_name.is_empty() && !network_secret.is_empty() {
            derive_auth_token(network_name, network_secret)
        } else {
            String::new()
        };
        if let Ok(mut g) = self.auth_token.lock() {
            *g = tok;
        }
        if !ssh_user.trim().is_empty() {
            if let Ok(mut g) = self.ssh_user.lock() {
                *g = ssh_user.trim().to_string();
            }
        }
    }

    pub fn clear_session(&self) {
        if let Ok(mut g) = self.auth_token.lock() {
            g.clear();
        }
    }
}

/// Resolves the interactive Linux user's `~/.config/nodedeck` directory so the root system
/// `nodedeck-mesh-daemon` reads and writes the EXACT same `host_access.json` and
/// `host/sunshine_state.json` as `nodedeck-desktop` and `nodedeck-host.service`.
pub fn resolve_user_nodedeck_dir(state_dir: &Path, hint_user: &str) -> (PathBuf, Option<String>) {
    // 1. Explicit hint user from account.json ssh_user
    if !hint_user.trim().is_empty() && hint_user.trim() != "root" {
        let home_cfg = PathBuf::from(format!("/home/{}/.config/nodedeck", hint_user.trim()));
        if home_cfg.exists() {
            return (home_cfg, Some(hint_user.trim().to_string()));
        }
    }

    // 2. Session on disk may have ssh_user
    if let Some(sess) = load_session(state_dir) {
        let u = sess.ssh_user.trim();
        if !u.is_empty() && u != "root" {
            let home_cfg = PathBuf::from(format!("/home/{u}/.config/nodedeck"));
            if home_cfg.exists() {
                return (home_cfg, Some(u.to_string()));
            }
        }
    }

    // 3. Scan /home/*/.config/nodedeck for an existing host_access.json or host/host.conf
    if let Ok(entries) = std::fs::read_dir("/home") {
        let mut fallback_dir: Option<(PathBuf, String)> = None;
        for entry in entries.flatten() {
            let uname = entry.file_name().to_string_lossy().to_string();
            let cfg = entry.path().join(".config").join("nodedeck");
            if cfg.join("host_access.json").exists() || cfg.join("host").join("host.conf").exists() {
                return (cfg, Some(uname));
            }
            if fallback_dir.is_none() && cfg.exists() {
                fallback_dir = Some((cfg, uname));
            }
        }
        if let Some((d, u)) = fallback_dir {
            return (d, Some(u));
        }
    }

    (state_dir.to_path_buf(), None)
}

#[cfg(target_os = "linux")]
fn reload_user_sunshine_for(user: Option<&str>) {
    if let Some(u) = user.filter(|s| !s.is_empty() && *s != "root") {
        // Reload the user's systemd nodedeck-host.service when running as root
        let script = format!(
            "UID_NUM=$(id -u {u} 2>/dev/null || echo 1000); \
             sudo -u {u} XDG_RUNTIME_DIR=/run/user/$UID_NUM DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/$UID_NUM/bus \
             systemctl --user restart nodedeck-host.service 2>/dev/null || true"
        );
        let _ = std::process::Command::new("sh").args(["-c", &script]).output();
        return;
    }
    let _ = nodedeck_core::platform::linux::reload_user_sunshine(false);
}

#[cfg(target_os = "linux")]
fn preserve_owner(path: &Path, user: Option<&str>) {
    if let Some(u) = user.filter(|s| !s.is_empty() && *s != "root") {
        let _ = std::process::Command::new("chown")
            .arg(format!("{u}:{u}"))
            .arg(path)
            .output();
    }
}

#[cfg(target_os = "linux")]
async fn run_headless_peer_loop(state_dir: PathBuf, handle: HeadlessPeerHandle) {
    let bind_addr = format!("0.0.0.0:{PEER_FILE_AGENT_PORT}");
    loop {
        match TcpListener::bind(&bind_addr).await {
            Ok(listener) => {
                println!(
                    "[nodedeck-mesh-daemon] headless peer auth server listening on {bind_addr}"
                );
                loop {
                    let Ok((stream, peer_addr)) = listener.accept().await else {
                        continue;
                    };
                    let sd = state_dir.clone();
                    let h = handle.clone();
                    tokio::spawn(async move {
                        let _ = handle_conn(stream, peer_addr, sd, h).await;
                    });
                }
            }
            Err(_) => {
                // Likely owned by nodedeck-desktop GUI — retry gently without spamming logs
                tokio::time::sleep(Duration::from_secs(5)).await;
            }
        }
    }
}

#[cfg(target_os = "linux")]
async fn write_json(stream: &mut TcpStream, status: u16, reason: &str, v: Value) -> anyhow::Result<()> {
    let body = serde_json::to_vec(&v)?;
    let hdr = format!(
        "HTTP/1.1 {status} {reason}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
        body.len()
    );
    stream.write_all(hdr.as_bytes()).await?;
    stream.write_all(&body).await?;
    stream.flush().await?;
    Ok(())
}

#[cfg(target_os = "linux")]
async fn handle_conn(
    mut stream: TcpStream,
    peer_addr: SocketAddr,
    state_dir: PathBuf,
    handle: HeadlessPeerHandle,
) -> anyhow::Result<()> {
    if !is_allowed_mesh_or_loopback_ip(peer_addr.ip()) {
        let _ = write_json(&mut stream, 403, "Forbidden", json!({"ok": false, "error": "Mesh/loopback only"})).await;
        return Ok(());
    }

    let mut buf = Vec::with_capacity(4096);
    let mut tmp = [0u8; 4096];
    let header_end = loop {
        let n = tokio::time::timeout(Duration::from_secs(5), stream.read(&mut tmp)).await??;
        if n == 0 {
            return Ok(());
        }
        buf.extend_from_slice(&tmp[..n]);
        if let Some(pos) = buf.windows(4).position(|w| w == b"\r\n\r\n") {
            break pos + 4;
        }
        if buf.len() > 64 * 1024 {
            return Ok(());
        }
    };

    let head = String::from_utf8_lossy(&buf[..header_end]);
    let mut lines = head.lines();
    let req_line = lines.next().unwrap_or("");
    let mut parts = req_line.split_whitespace();
    let method = parts.next().unwrap_or("");
    let raw_target = parts.next().unwrap_or("/");
    let (path, query) = crate::headless_pty_fs::parse_query_map(raw_target);

    let mut content_len: u64 = 0;
    let mut mesh_hdr = String::new();
    let mut client_token = String::new();
    for line in lines {
        if let Some((k, v)) = line.split_once(':') {
            let kl = k.trim().to_ascii_lowercase();
            let vl = v.trim();
            match kl.as_str() {
                "content-length" => content_len = vl.parse().unwrap_or(0),
                "x-nodedeck-mesh-auth" => mesh_hdr = vl.to_string(),
                "x-nodedeck-client-token" => client_token = vl.to_string(),
                _ => {}
            }
        }
    }

    let expected_tok = handle.auth_token.lock().map(|g| g.clone()).unwrap_or_default();
    if expected_tok.is_empty() || !constant_time_eq(expected_tok.as_bytes(), mesh_hdr.as_bytes()) {
        let _ = write_json(&mut stream, 401, "Unauthorized", json!({"ok": false, "error": "Invalid mesh auth token"})).await;
        return Ok(());
    }

    // For /peer/v1/upload, stream the request body directly to disk without 256 KB truncation.
    let initial_body = buf[header_end..].to_vec();
    let body = if method == "POST" && path == "/peer/v1/upload" {
        Vec::new()
    } else {
        let mut b = initial_body.clone();
        let cap = (content_len as usize).min(2 * 1024 * 1024);
        while b.len() < cap {
            let need = (cap - b.len()).min(tmp.len());
            let n = tokio::time::timeout(Duration::from_secs(5), stream.read(&mut tmp[..need])).await??;
            if n == 0 {
                break;
            }
            b.extend_from_slice(&tmp[..n]);
        }
        b.truncate(cap);
        b
    };

    let hint_user = handle.ssh_user.lock().map(|g| g.clone()).unwrap_or_default();
    let (user_dir, owner_user) = resolve_user_nodedeck_dir(&state_dir, &hint_user);
    let access_file = user_dir.join("host_access.json");
    let store: Arc<HostAccessStore> = {
        let mut guard = handle.access_store.lock().unwrap();
        let reuse = guard
            .as_ref()
            .filter(|(p, _)| *p == access_file)
            .map(|(_, s)| s.clone());
        if let Some(existing) = reuse {
            existing.sync_from_disk();
            existing
        } else {
            let fresh = Arc::new(HostAccessStore::load_or_create(access_file.clone()));
            preserve_owner(&access_file, owner_user.as_deref());
            *guard = Some((access_file.clone(), fresh.clone()));
            fresh
        }
    };

    let require_pwd = store.require_same_account_password();
    let same_account_auto_trust = !require_pwd;

    if method == "GET" && path == "/peer/v1/metrics" {
        let metrics = tokio::task::spawn_blocking(nodedeck_core::collect_local_metrics_json)
            .await
            .unwrap_or_else(|_| json!({"ok": false, "error": "metrics task failed"}));
        write_json(&mut stream, 200, "OK", metrics).await?;
        return Ok(());
    }

    if method == "GET" && path == "/peer/v1/ping" {
        let authorized = same_account_auto_trust
            || (!client_token.is_empty() && store.is_authorized(&client_token));
        let host_name = hostname::get().ok().and_then(|s| s.into_string().ok()).unwrap_or_default();
        write_json(
            &mut stream,
            200,
            "OK",
            json!({
                "ok": true,
                "platform": "linux",
                "app_version": nodedeck_core::updater::normalize_version(nodedeck_core::updater::CURRENT_VERSION),
                "remote_update_supported": true,
                "hostname": host_name,
                "auth_required": require_pwd,
                "authorized": authorized,
                "same_account_auto_trust": same_account_auto_trust,
                "headless": true
            }),
        )
        .await?;
        return Ok(());
    }

    if method == "POST" && path == "/peer/v1/authorize" {
        let v: Value = serde_json::from_slice(&body).unwrap_or(json!({}));
        let pwd = v["password"].as_str().unwrap_or("");
        let client_id = v["client_id"].as_str().unwrap_or("").trim().to_string();
        let device_name = v["device_name"].as_str().unwrap_or("NodeDeck Client").trim().to_string();
        let unique_id = v["unique_id"].as_str().unwrap_or("").trim().to_string();
        let cert_pem = v["cert_pem"].as_str().unwrap_or("").trim().to_string();
        let remember = v["remember"].as_bool().unwrap_or(false);

        let verify_res = if same_account_auto_trust {
            HostAccessVerifyResult::Ok
        } else {
            store.verify_password(pwd, &peer_addr.ip().to_string())
        };

        match verify_res {
            HostAccessVerifyResult::Ok => {
                let issued = store.issue_client_token(
                    if client_id.is_empty() { &device_name } else { &client_id },
                    &device_name,
                    &cert_pem,
                    remember,
                );
                preserve_owner(&access_file, owner_user.as_deref());

                let mut sunshine_paired = false;
                if cert_pem.contains("BEGIN CERTIFICATE") {
                    let state_file = resolve_state_file_path(&user_dir);
                    let cert = ControlPlaneClientCert {
                        device_id: if client_id.is_empty() { unique_id.clone() } else { client_id.clone() },
                        device_name: device_name.clone(),
                        unique_id: unique_id.clone(),
                        cert_pem: cert_pem.clone(),
                    };
                    let owner_clone = owner_user.clone();
                    let write_res = tokio::task::spawn_blocking(move || {
                        let res = sync_client_certs_to_state(&state_file, &[cert]);
                        if res.is_ok() {
                            preserve_owner(&state_file, owner_clone.as_deref());
                        }
                        (res, owner_clone)
                    })
                    .await;
                    if let Ok((Ok(changed), owner_for_reload)) = write_res {
                        sunshine_paired = true;
                        if changed {
                            // Reload nodedeck-host.service asynchronously so HTTP 200 returns immediately
                            // instead of blocking the client on systemctl restart (~5-8s).
                            tokio::task::spawn_blocking(move || {
                                reload_user_sunshine_for(owner_for_reload.as_deref());
                            });
                        }
                    }
                }

                write_json(
                    &mut stream,
                    200,
                    "OK",
                    json!({
                        "ok": true,
                        "client_token": issued,
                        "remembered": remember,
                        "sunshine_paired": sunshine_paired,
                        "same_account_auto_trust": same_account_auto_trust
                    }),
                )
                .await?;
            }
            HostAccessVerifyResult::WrongPassword => {
                write_json(&mut stream, 401, "Unauthorized", json!({"ok": false, "error": "配对码（本机访问密码）错误"})).await?;
            }
            HostAccessVerifyResult::RateLimited => {
                write_json(
                    &mut stream,
                    429,
                    "Too Many Requests",
                    json!({"ok": false, "error": "密码错误次数过多，请 60 秒后再试"}),
                )
                .await?;
            }
        }
        return Ok(());
    }

    if require_pwd && (client_token.is_empty() || !store.is_authorized(&client_token)) {
        write_json(
            &mut stream,
            403,
            "Forbidden",
            json!({"ok": false, "error": "Host access password required", "auth_required": true}),
        )
        .await?;
        return Ok(());
    }

    match (method, path) {
        ("POST", "/peer/v1/remember") => {
            let ok = store.promote_to_remembered(&client_token);
            preserve_owner(&access_file, owner_user.as_deref());
            write_json(&mut stream, 200, "OK", json!({"ok": ok, "remembered": ok})).await?;
        }
        ("POST", "/peer/v1/revoke_self") => {
            if let Some(cert_pem) = store.revoke_client_token(&client_token) {
                preserve_owner(&access_file, owner_user.as_deref());
                let state_file = resolve_state_file_path(&user_dir);
                let owner_clone = owner_user.clone();
                let changed = tokio::task::spawn_blocking(move || {
                    let c = revoke_client_certs_from_state(&state_file, Some(&cert_pem)).unwrap_or(false);
                    if c {
                        preserve_owner(&state_file, owner_clone.as_deref());
                    }
                    c
                })
                .await
                .unwrap_or(false);
                if changed {
                    let owner_for_reload = owner_user.clone();
                    tokio::task::spawn_blocking(move || {
                        reload_user_sunshine_for(owner_for_reload.as_deref());
                    });
                }
            }
            write_json(&mut stream, 200, "OK", json!({"ok": true})).await?;
        }
        ("GET", "/peer/v1/display/status") => {
            let x99 = Path::new("/tmp/.X11-unix/X99").exists();
            let (x11_out, x11_w, x11_h, x11_fps, x11_place, p_active, p_method) = {
                let g = headless_vd_state().lock().unwrap();
                (
                    g.active_output.clone(),
                    g.width,
                    g.height,
                    g.fps,
                    if g.placement.is_empty() { "right".to_string() } else { g.placement.clone() },
                    g.privacy_active,
                    g.privacy_method.clone(),
                )
            };
            let x11_active = !x11_out.is_empty();
            let vd_active = x11_active || x99;
            let eff_privacy = x99 || p_active;
            let eff_method = if x99 {
                "isolated_virtual_display".to_string()
            } else if p_active {
                p_method
            } else {
                "none".to_string()
            };
            let msg = if x11_active {
                format!("Linux 无线扩展副屏 ({x11_out}, {x11_w}×{x11_h}@{x11_fps}Hz) 运行中")
            } else if x99 {
                "当前 Linux 服务器运行在独立虚拟显示器 (:99)，物理显示器天然隔离".to_string()
            } else if p_active {
                "Linux 隐私屏已开启".to_string()
            } else {
                String::new()
            };
            write_json(
                &mut stream,
                200,
                "OK",
                json!({
                    "ok": true,
                    "os": "linux",
                    "privacy_active": eff_privacy,
                    "privacy_method": eff_method,
                    "virtual_display_active": vd_active,
                    "virtual_display_supported": true,
                    "virtual_display_id": if x11_active { x11_out.as_str() } else if x99 { ":99" } else { "" },
                    "virtual_display_name": if x11_active { format!("NodeDeck SideDisplay ({x11_out})") } else if x99 { "NodeDeck Isolated Virtual Display (:99)".to_string() } else { String::new() },
                    "virtual_display_mode": if x11_active { "extend" } else if x99 { "isolated" } else { "none" },
                    "virtual_display_placement": x11_place,
                    "virtual_display_width": if x11_active { x11_w } else if x99 { 1920 } else { 0 },
                    "virtual_display_height": if x11_active { x11_h } else if x99 { 1080 } else { 0 },
                    "virtual_display_fps": if x11_active { x11_fps } else if x99 { 60 } else { 0 },
                    "virtual_display_hidpi": false,
                    "virtual_display_backend": if x11_active { "linux_x11_virtual" } else if x99 { "linux_isolated_x99" } else { "linux_x11_virtual" },
                    "displays": [],
                    "message": msg
                }),
            )
            .await?;
        }
        ("POST", "/peer/v1/privacy") => {
            let v: Value = serde_json::from_slice(&body).unwrap_or_else(|_| json!({}));
            let enabled = v["enabled"].as_bool().unwrap_or(true);
            let owner_clone = owner_user.clone();
            let resp = tokio::task::spawn_blocking(move || {
                headless_linux_set_privacy(owner_clone.as_deref(), enabled)
            })
            .await
            .unwrap_or_else(|e| json!({
                "ok": false,
                "os": "linux",
                "privacy_active": false,
                "privacy_method": "none",
                "virtual_display_active": false,
                "virtual_display_supported": true,
                "virtual_display_id": "",
                "virtual_display_name": "",
                "virtual_display_mode": "none",
                "virtual_display_placement": "right",
                "virtual_display_width": 0,
                "virtual_display_height": 0,
                "virtual_display_fps": 0,
                "virtual_display_hidpi": false,
                "virtual_display_backend": "linux_x11_virtual",
                "displays": [],
                "message": format!("Task error: {e}")
            }));
            write_json(&mut stream, 200, "OK", resp).await?;
        }
        ("POST", "/peer/v1/virtual-display") => {
            let v: Value = serde_json::from_slice(&body).unwrap_or_else(|_| json!({}));
            let Some(enabled) = v["enabled"].as_bool() else {
                write_json(
                    &mut stream,
                    400,
                    "Bad Request",
                    json!({"ok": false, "message": "Missing enabled field"}),
                )
                .await?;
                return Ok(());
            };
            let mode = v["mode"].as_str().unwrap_or("isolated").to_string();
            let placement = v["placement"].as_str().unwrap_or("right").to_string();
            let width = (v["width"].as_u64().unwrap_or(1920) as u32).clamp(800, 3840);
            let height = (v["height"].as_u64().unwrap_or(1200) as u32).clamp(600, 2160);
            let fps = (v["fps"].as_u64().unwrap_or(60) as u32).clamp(30, 144);
            let owner_clone = owner_user.clone();
            let user_dir_clone = user_dir.clone();
            let resp = tokio::task::spawn_blocking(move || {
                headless_linux_set_virtual_display(
                    &user_dir_clone,
                    owner_clone.as_deref(),
                    enabled,
                    &mode,
                    &placement,
                    width,
                    height,
                    fps,
                )
            })
            .await
            .unwrap_or_else(|e| json!({
                "ok": false,
                "os": "linux",
                "privacy_active": false,
                "privacy_method": "none",
                "virtual_display_active": false,
                "virtual_display_supported": false,
                "virtual_display_id": "",
                "virtual_display_name": "",
                "virtual_display_mode": "none",
                "virtual_display_placement": "right",
                "virtual_display_width": 0,
                "virtual_display_height": 0,
                "virtual_display_fps": 0,
                "virtual_display_hidpi": false,
                "virtual_display_backend": "none",
                "displays": [],
                "message": format!("Task error: {e}")
            }));
            write_json(&mut stream, 200, "OK", resp).await?;
        }
        ("POST", "/peer/v1/lock-screen") => {
            #[cfg(target_os = "linux")]
            {
                let ok = std::process::Command::new("loginctl")
                    .arg("lock-sessions")
                    .status()
                    .map(|s| s.success())
                    .unwrap_or(false);
                write_json(
                    &mut stream,
                    200,
                    "OK",
                    json!({
                        "ok": ok,
                        "method": if ok { "loginctl" } else { "failed" },
                        "message": if ok { "Linux 桌面已锁屏" } else { "触发 loginctl lock-sessions 失败" }
                    }),
                )
                .await?;
            }
            #[cfg(not(target_os = "linux"))]
            {
                write_json(&mut stream, 200, "OK", json!({"ok": false, "message": "Unsupported OS"})).await?;
            }
        }
        ("POST", "/peer/v1/mic/state") => {
            let v: Value = serde_json::from_slice(&body).unwrap_or_else(|_| json!({}));
            let active = v["enabled"]
                .as_bool()
                .or_else(|| v["active"].as_bool())
                .unwrap_or(false);
            let sample_rate = (v["sample_rate"].as_u64().unwrap_or(48_000) as u32).clamp(8_000, 96_000);
            let channels = (v["channels"].as_u64().unwrap_or(1) as u16).clamp(1, 2);
            let owner_clone = owner_user.clone();
            let resp = tokio::task::spawn_blocking(move || {
                headless_linux_mic_set_state(owner_clone.as_deref(), active, sample_rate, channels)
            })
            .await
            .unwrap_or_else(|e| json!({"ok": false, "error": format!("Task error: {e}")}));
            write_json(&mut stream, 200, "OK", resp).await?;
        }
        ("POST", "/peer/v1/mic/push") => {
            let v: Value = serde_json::from_slice(&body).unwrap_or_else(|_| json!({}));
            let seq = v["seq"].as_u64().unwrap_or(0);
            let pcm_b64 = v["pcm_b64"].as_str().unwrap_or("").to_string();
            let sample_rate = (v["sample_rate"].as_u64().unwrap_or(48_000) as u32).clamp(8_000, 96_000);
            let resp = headless_linux_mic_push(seq, &pcm_b64, sample_rate);
            write_json(&mut stream, 200, "OK", resp).await?;
        }
        ("GET", "/peer/v1/mic/status") => {
            write_json(&mut stream, 200, "OK", headless_linux_mic_status()).await?;
        }
        ("GET", "/peer/v1/update/status") => {
            let upd = handle.updater.snapshot();
            write_json(
                &mut stream,
                200,
                "OK",
                json!({
                    "ok": true,
                    "host_version": nodedeck_core::updater::normalize_version(nodedeck_core::updater::CURRENT_VERSION),
                    "platform": nodedeck_core::updater::current_platform_slug(),
                    "update": upd,
                }),
            )
            .await?;
        }
        ("POST", "/peer/v1/update/check") => {
            match handle.updater.check_latest(true).await {
                Ok(upd) => {
                    write_json(
                        &mut stream,
                        200,
                        "OK",
                        json!({
                            "ok": true,
                            "host_version": nodedeck_core::updater::normalize_version(nodedeck_core::updater::CURRENT_VERSION),
                            "platform": nodedeck_core::updater::current_platform_slug(),
                            "update": upd,
                        }),
                    )
                    .await?;
                }
                Err(e) => {
                    write_json(
                        &mut stream,
                        502,
                        "Bad Gateway",
                        json!({
                            "ok": false,
                            "error": e.to_string(),
                            "update": handle.updater.snapshot(),
                        }),
                    )
                    .await?;
                }
            }
        }
        ("POST", "/peer/v1/update/install") => {
            let mut snap = handle.updater.snapshot();
            if !matches!(snap.state.as_str(), "downloading" | "verifying" | "installing")
                && (!snap.has_update || snap.download_url.is_empty())
            {
                match handle.updater.check_latest(true).await {
                    Ok(checked) => snap = checked,
                    Err(e) => {
                        write_json(
                            &mut stream,
                            502,
                            "Bad Gateway",
                            json!({
                                "ok": false,
                                "error": e.to_string(),
                                "update": handle.updater.snapshot(),
                            }),
                        )
                        .await?;
                        return Ok(());
                    }
                }
            }
            if !snap.has_update || snap.download_url.is_empty() {
                write_json(
                    &mut stream,
                    200,
                    "OK",
                    json!({
                        "ok": true,
                        "started": false,
                        "already_up_to_date": true,
                        "update": snap,
                    }),
                )
                .await?;
            } else {
                match handle
                    .updater
                    .start_download_and_install_with_mode(
                        nodedeck_core::updater::UpdateInstallMode::Unattended,
                        || {},
                    )
                    .await
                {
                    Ok(()) => {
                        let upd = handle.updater.snapshot();
                        write_json(
                            &mut stream,
                            200,
                            "OK",
                            json!({
                                "ok": true,
                                "started": true,
                                "already_up_to_date": false,
                                "update": upd,
                            }),
                        )
                        .await?;
                    }
                    Err(e) => {
                        write_json(
                            &mut stream,
                            500,
                            "Internal Server Error",
                            json!({
                                "ok": false,
                                "error": e.to_string(),
                                "update": handle.updater.snapshot(),
                            }),
                        )
                        .await?;
                    }
                }
            }
        }
        ("POST", "/peer/v1/update/cancel") => {
            handle.updater.cancel_download();
            write_json(
                &mut stream,
                200,
                "OK",
                json!({
                    "ok": true,
                    "update": handle.updater.snapshot(),
                }),
            )
            .await?;
        }
        ("GET", "/peer/v1/clipboard") => {
            let since = query
                .get("since")
                .map(|s| s.trim().to_ascii_lowercase())
                .unwrap_or_default();
            let owner_clone = owner_user.clone();
            let text = tokio::task::spawn_blocking(move || {
                crate::headless_pty_fs::clipboard_get(owner_clone.as_deref())
            })
            .await
            .unwrap_or_default();
            if text.is_empty() || text.len() > crate::headless_pty_fs::MAX_CLIPBOARD_BYTES {
                write_json(
                    &mut stream,
                    200,
                    "OK",
                    json!({"ok": true, "changed": false, "text": "", "hash": "", "empty": true}),
                )
                .await?;
            } else {
                let hash = crate::headless_pty_fs::clipboard_hash(&text);
                if !since.is_empty() && since == hash {
                    write_json(
                        &mut stream,
                        200,
                        "OK",
                        json!({"ok": true, "changed": false, "hash": hash, "empty": false}),
                    )
                    .await?;
                } else {
                    write_json(
                        &mut stream,
                        200,
                        "OK",
                        json!({"ok": true, "changed": true, "text": text, "hash": hash, "empty": false}),
                    )
                    .await?;
                }
            }
        }
        ("POST", "/peer/v1/clipboard") => {
            let v: Value = serde_json::from_slice(&body).unwrap_or_else(|_| json!({}));
            let Some(text) = v["text"].as_str().map(|s| s.to_string()) else {
                write_json(&mut stream, 400, "Bad Request", json!({"ok": false, "error": "Missing text field"})).await?;
                return Ok(());
            };
            if text.len() > crate::headless_pty_fs::MAX_CLIPBOARD_BYTES {
                write_json(&mut stream, 413, "Payload Too Large", json!({"ok": false, "error": "Clipboard text exceeds 256 KB limit"})).await?;
                return Ok(());
            }
            let hash = crate::headless_pty_fs::clipboard_hash(&text);
            let bytes = text.len();
            let owner_clone = owner_user.clone();
            let ok = tokio::task::spawn_blocking(move || {
                crate::headless_pty_fs::clipboard_set(owner_clone.as_deref(), &text)
            })
            .await
            .unwrap_or(false);
            if ok {
                write_json(&mut stream, 200, "OK", json!({"ok": true, "hash": hash, "bytes": bytes})).await?;
            } else {
                write_json(&mut stream, 500, "Internal Server Error", json!({"ok": false, "error": "Failed to set clipboard"})).await?;
            }
        }
        ("POST", "/peer/v1/list") => {
            let v: Value = serde_json::from_slice(&body).unwrap_or_else(|_| json!({}));
            let req_path = v["path"].as_str().unwrap_or("~").to_string();
            let owner_clone = owner_user.clone();
            match tokio::task::spawn_blocking(move || {
                crate::headless_pty_fs::fs_list_dir(owner_clone.as_deref(), &req_path)
            })
            .await?
            {
                Ok((cwd, home, entries)) => {
                    write_json(&mut stream, 200, "OK", json!({"ok": true, "cwd": cwd, "home": home, "entries": entries})).await?;
                }
                Err(e) => {
                    write_json(&mut stream, 400, "Bad Request", json!({"ok": false, "error": e.to_string()})).await?;
                }
            }
        }
        ("POST", "/peer/v1/mkdir") => {
            let v: Value = serde_json::from_slice(&body).unwrap_or_else(|_| json!({}));
            let req_path = v["path"].as_str().unwrap_or("").to_string();
            let check_p = crate::headless_pty_fs::expand_owner_path(owner_user.as_deref(), &req_path);
            if crate::headless_pty_fs::is_protected_security_path(&check_p) {
                write_json(
                    &mut stream,
                    403,
                    "Forbidden",
                    json!({"ok": false, "code": "PROTECTED_PATH", "error": "Access to protected security/credential path is denied"}),
                )
                .await?;
                return Ok(());
            }
            let owner_clone = owner_user.clone();
            match tokio::task::spawn_blocking(move || {
                crate::headless_pty_fs::fs_mkdir(owner_clone.as_deref(), &req_path)
            })
            .await?
            {
                Ok(created) => {
                    write_json(&mut stream, 200, "OK", json!({"ok": true, "path": created})).await?;
                }
                Err(e) => {
                    write_json(&mut stream, 400, "Bad Request", json!({"ok": false, "error": e.to_string()})).await?;
                }
            }
        }
        ("POST", "/peer/v1/delete") => {
            let v: Value = serde_json::from_slice(&body).unwrap_or_else(|_| json!({}));
            let req_path = v["path"].as_str().unwrap_or("").to_string();
            let check_p = crate::headless_pty_fs::expand_owner_path(owner_user.as_deref(), &req_path);
            if crate::headless_pty_fs::is_protected_security_path(&check_p) {
                write_json(
                    &mut stream,
                    403,
                    "Forbidden",
                    json!({"ok": false, "code": "PROTECTED_PATH", "error": "Access to protected security/credential path is denied"}),
                )
                .await?;
                return Ok(());
            }
            let owner_clone = owner_user.clone();
            match tokio::task::spawn_blocking(move || {
                crate::headless_pty_fs::fs_delete(owner_clone.as_deref(), &req_path)
            })
            .await?
            {
                Ok(()) => {
                    write_json(&mut stream, 200, "OK", json!({"ok": true})).await?;
                }
                Err(e) => {
                    write_json(&mut stream, 400, "Bad Request", json!({"ok": false, "error": e.to_string()})).await?;
                }
            }
        }
        ("POST", "/peer/v1/stat") => {
            let v: Value = serde_json::from_slice(&body).unwrap_or_else(|_| json!({}));
            let req_path = v["path"].as_str().unwrap_or("").to_string();
            let p = crate::headless_pty_fs::expand_owner_path(owner_user.as_deref(), &req_path);
            if crate::headless_pty_fs::is_protected_security_path(&p) {
                write_json(
                    &mut stream,
                    403,
                    "Forbidden",
                    json!({"ok": false, "code": "PROTECTED_PATH", "error": "Access to protected security/credential path is denied"}),
                )
                .await?;
                return Ok(());
            }
            if let Ok(meta) = std::fs::metadata(&p) {
                let is_dir = meta.is_dir();
                let size = if is_dir { 0 } else { meta.len() };
                write_json(&mut stream, 200, "OK", json!({"ok": true, "exists": true, "is_dir": is_dir, "size": size})).await?;
            } else {
                write_json(&mut stream, 200, "OK", json!({"ok": true, "exists": false, "is_dir": false, "size": 0})).await?;
            }
        }
        ("POST", "/peer/v1/upload") => {
            let (code, reason, val) = crate::headless_pty_fs::handle_upload_stream(
                &mut stream,
                &initial_body,
                content_len,
                &query,
                owner_user.as_deref(),
            )
            .await?;
            write_json(&mut stream, code, reason, val).await?;
        }
        ("GET", "/peer/v1/download") => {
            if let Some((code, reason, val)) = crate::headless_pty_fs::handle_download_stream(
                &mut stream,
                &query,
                owner_user.as_deref(),
            )
            .await?
            {
                write_json(&mut stream, code, reason, val).await?;
            }
        }
        ("GET", "/peer/v1/pty/list") => {
            let sessions = crate::headless_pty_fs::headless_pty_manager().list_sessions();
            write_json(&mut stream, 200, "OK", json!({"ok": true, "sessions": sessions})).await?;
        }
        ("POST", "/peer/v1/pty/open") => {
            let v: Value = serde_json::from_slice(&body).unwrap_or_else(|_| json!({}));
            let sid = v["session_id"].as_str().map(|s| s.to_string());
            let cols = v["cols"].as_u64().map(|n| n as u16);
            let rows = v["rows"].as_u64().map(|n| n as u16);
            let cwd = v["cwd"].as_str().map(|s| s.to_string());
            let owner_clone = owner_user.clone();
            match tokio::task::spawn_blocking(move || {
                crate::headless_pty_fs::headless_pty_manager().open_or_attach(
                    owner_clone.as_deref(),
                    sid.as_deref(),
                    cols,
                    rows,
                    cwd.as_deref(),
                )
            })
            .await?
            {
                Ok(res) => {
                    write_json(
                        &mut stream,
                        200,
                        "OK",
                        json!({
                            "ok": true,
                            "session_id": res.session_id,
                            "title": res.title,
                            "cols": res.cols,
                            "rows": res.rows,
                            "alive": res.alive,
                            "base_offset": res.base_offset,
                            "cursor": res.cursor,
                            "data_b64": res.data_b64,
                        }),
                    )
                    .await?;
                }
                Err(e) => {
                    write_json(&mut stream, 400, "Bad Request", json!({"ok": false, "error": e.to_string()})).await?;
                }
            }
        }
        ("POST", "/peer/v1/pty/input") => {
            let v: Value = serde_json::from_slice(&body).unwrap_or_else(|_| json!({}));
            let sid = v["session_id"].as_str().unwrap_or("").to_string();
            let data_b64 = v["data_b64"].as_str().unwrap_or("").to_string();
            match tokio::task::spawn_blocking(move || {
                crate::headless_pty_fs::headless_pty_manager().write_input_b64(&sid, &data_b64)
            })
            .await?
            {
                Ok(written) => {
                    write_json(&mut stream, 200, "OK", json!({"ok": true, "written": written})).await?;
                }
                Err(e) => {
                    write_json(&mut stream, 400, "Bad Request", json!({"ok": false, "error": e.to_string()})).await?;
                }
            }
        }
        ("GET", "/peer/v1/pty/poll") => {
            let sid = query.get("session_id").cloned().unwrap_or_default();
            let cursor: u64 = query.get("cursor").and_then(|s| s.parse().ok()).unwrap_or(0);
            let timeout_ms: u64 = query
                .get("timeout_ms")
                .and_then(|s| s.parse().ok())
                .unwrap_or(crate::headless_pty_fs::DEFAULT_POLL_TIMEOUT_MS);
            match crate::headless_pty_fs::headless_pty_manager()
                .poll(&sid, cursor, timeout_ms)
                .await
            {
                Ok(res) => {
                    write_json(
                        &mut stream,
                        200,
                        "OK",
                        json!({
                            "ok": true,
                            "session_id": res.session_id,
                            "cursor": res.cursor,
                            "data_b64": res.data_b64,
                            "alive": res.alive,
                            "exit_code": res.exit_code,
                        }),
                    )
                    .await?;
                }
                Err(e) => {
                    write_json(&mut stream, 404, "Not Found", json!({"ok": false, "error": e.to_string()})).await?;
                }
            }
        }
        ("POST", "/peer/v1/pty/resize") => {
            let v: Value = serde_json::from_slice(&body).unwrap_or_else(|_| json!({}));
            let sid = v["session_id"].as_str().unwrap_or("");
            let cols = v["cols"].as_u64().unwrap_or(80) as u16;
            let rows = v["rows"].as_u64().unwrap_or(24) as u16;
            match crate::headless_pty_fs::headless_pty_manager().resize(sid, cols, rows) {
                Ok((c, r)) => {
                    write_json(&mut stream, 200, "OK", json!({"ok": true, "session_id": sid, "cols": c, "rows": r})).await?;
                }
                Err(e) => {
                    write_json(&mut stream, 400, "Bad Request", json!({"ok": false, "error": e.to_string()})).await?;
                }
            }
        }
        ("POST", "/peer/v1/pty/close") => {
            let v: Value = serde_json::from_slice(&body).unwrap_or_else(|_| json!({}));
            let sid = v["session_id"].as_str().unwrap_or("").to_string();
            let closed = tokio::task::spawn_blocking(move || {
                crate::headless_pty_fs::headless_pty_manager().close(&sid)
            })
            .await?;
            write_json(&mut stream, 200, "OK", json!({"ok": true, "closed": closed})).await?;
        }
        _ => {
            write_json(&mut stream, 404, "Not Found", json!({"ok": false, "error": "Endpoint not available in headless mesh daemon"})).await?;
        }
    }

    Ok(())
}

#[cfg(target_os = "linux")]
#[derive(Default)]
struct HeadlessVdState {
    active_output: String,
    width: u32,
    height: u32,
    fps: u32,
    placement: String,
    privacy_active: bool,
    privacy_method: String,
    saved_xrandr_outputs: Vec<String>,
    saved_brightnessctl: bool,
    saved_ddc_vcp10: Option<u32>,
    saw_stream: bool,
    idle_ticks: u32,
}

#[cfg(target_os = "linux")]
fn headless_vd_state() -> &'static std::sync::Mutex<HeadlessVdState> {
    static ST: std::sync::OnceLock<std::sync::Mutex<HeadlessVdState>> = std::sync::OnceLock::new();
    ST.get_or_init(|| std::sync::Mutex::new(HeadlessVdState::default()))
}

#[cfg(target_os = "linux")]
fn headless_vd_marker_path(user_dir: &Path) -> PathBuf {
    user_dir.join("active_virtual_display.json")
}

#[cfg(target_os = "linux")]
fn read_host_conf_output_name(user_dir: &Path) -> Option<String> {
    for conf_path in [user_dir.join("host").join("host.conf"), user_dir.join("host.conf")] {
        let Ok(raw) = std::fs::read_to_string(&conf_path) else {
            continue;
        };
        for line in raw.lines() {
            let trimmed = line.trim();
            if let Some(rest) = trimmed.strip_prefix("output_name") {
                if let Some((_, val)) = rest.split_once('=') {
                    let v = val.trim();
                    if !v.is_empty() {
                        return Some(v.to_string());
                    }
                }
            }
        }
    }
    None
}

#[cfg(target_os = "linux")]
pub fn force_disable_headless_vdisplay(state_dir: &Path, hint_user: &str) {
    let (user_dir, owner_user) = resolve_user_nodedeck_dir(state_dir, hint_user);
    let has_active = headless_vd_state()
        .lock()
        .map(|g| !g.active_output.is_empty())
        .unwrap_or(false);
    let has_marker = headless_vd_marker_path(&user_dir).exists();
    if has_active || has_marker {
        let _ = headless_linux_set_virtual_display(
            &user_dir,
            owner_user.as_deref(),
            false,
            "extend",
            "right",
            0,
            0,
            0,
        );
    }
}

pub fn cleanup_orphaned_vdisplay_on_boot(state_dir: &Path) {
    #[cfg(target_os = "linux")]
    {
        let hint_user = load_session(state_dir)
            .map(|s| s.ssh_user)
            .unwrap_or_default();
        let (user_dir, owner_user) = resolve_user_nodedeck_dir(state_dir, &hint_user);
        let conf_path = if user_dir.join("host").join("host.conf").exists() {
            user_dir.join("host").join("host.conf")
        } else {
            user_dir.join("host.conf")
        };
        let port = read_host_conf_port(&conf_path);
        if nodedeck_core::platform::linux::has_active_stream_session(port) {
            return;
        }
        let has_marker = headless_vd_marker_path(&user_dir).exists();
        let has_output_name = read_host_conf_output_name(&user_dir).is_some();
        if has_marker || has_output_name {
            println!(
                "[nodedeck-mesh-daemon] boot self-healing: cleaning up orphaned Linux virtual display (marker={has_marker}, output_name={has_output_name})"
            );
            let _ = headless_linux_set_virtual_display(
                &user_dir,
                owner_user.as_deref(),
                false,
                "extend",
                "right",
                0,
                0,
                0,
            );
        }
    }
    #[cfg(not(target_os = "linux"))]
    {
        let _ = state_dir;
    }
}

pub fn restore_on_shutdown(state_dir: &Path) {
    #[cfg(target_os = "linux")]
    {
        let hint_user = load_session(state_dir)
            .map(|s| s.ssh_user)
            .unwrap_or_default();
        let (_, owner_user) = resolve_user_nodedeck_dir(state_dir, &hint_user);
        let was_privacy = headless_vd_state()
            .lock()
            .map(|g| g.privacy_active)
            .unwrap_or(false);
        if was_privacy {
            let _ = headless_linux_set_privacy(owner_user.as_deref(), false);
        }
        let _ = headless_linux_mic_set_state(owner_user.as_deref(), false, 48_000, 1);
        crate::headless_pty_fs::headless_pty_manager().close_all();
        force_disable_headless_vdisplay(state_dir, &hint_user);
    }
    #[cfg(not(target_os = "linux"))]
    {
        let _ = state_dir;
    }
}

#[cfg(target_os = "linux")]
pub fn watchdog_tick_headless_vdisplay(state_dir: &Path, hint_user: &str, has_active_stream: bool) {
    let (should_teardown_vd, should_restore_privacy) = {
        let mut g = headless_vd_state().lock().unwrap();
        let any_active = !g.active_output.is_empty() || g.privacy_active;
        if !any_active {
            g.saw_stream = false;
            g.idle_ticks = 0;
            return;
        }
        if has_active_stream {
            g.saw_stream = true;
            g.idle_ticks = 0;
            return;
        }
        g.idle_ticks = g.idle_ticks.saturating_add(1);
        let threshold = if g.saw_stream { 2 } else { 5 };
        if g.idle_ticks >= threshold {
            let vd = !g.active_output.is_empty();
            let pr = g.privacy_active;
            g.saw_stream = false;
            g.idle_ticks = 0;
            (vd, pr)
        } else {
            (false, false)
        }
    };
    if should_restore_privacy || should_teardown_vd {
        let (user_dir, owner_user) = resolve_user_nodedeck_dir(state_dir, hint_user);
        if should_restore_privacy {
            let _ = headless_linux_set_privacy(owner_user.as_deref(), false);
        }
        if should_teardown_vd {
            let _ = headless_linux_set_virtual_display(
                &user_dir,
                owner_user.as_deref(),
                false,
                "extend",
                "right",
                0,
                0,
                0,
            );
        }
    }
}

#[cfg(target_os = "linux")]
fn run_xrandr_for_owner(owner_user: Option<&str>, args: &str) -> std::io::Result<std::process::Output> {
    let u = owner_user.filter(|s| !s.is_empty() && *s != "root");
    let cmd = if let Some(user) = u {
        format!(
            "UID_NUM=$(id -u {user} 2>/dev/null || echo 1000); \
             XAUTH=/run/user/$UID_NUM/gdm/Xauthority; [ -f \"$XAUTH\" ] || XAUTH=/home/{user}/.Xauthority; \
             sudo -u {user} DISPLAY=:0 XAUTHORITY=\"$XAUTH\" xrandr {args}"
        )
    } else {
        format!("DISPLAY=${{DISPLAY:-:0}} xrandr {args}")
    };
    std::process::Command::new("sh").args(["-lc", &cmd]).output()
}

#[cfg(target_os = "linux")]
fn headless_linux_set_privacy(owner_user: Option<&str>, enabled: bool) -> Value {
    let x99 = Path::new("/tmp/.X11-unix/X99").exists();
    let build_resp = |ok: bool, p_active: bool, p_method: &str, msg: &str| -> Value {
        let (x11_out, x11_w, x11_h, x11_fps, x11_place) = {
            let g = headless_vd_state().lock().unwrap();
            (
                g.active_output.clone(),
                g.width,
                g.height,
                g.fps,
                if g.placement.is_empty() { "right".to_string() } else { g.placement.clone() },
            )
        };
        let x11_active = !x11_out.is_empty();
        let vd_active = x11_active || x99;
        json!({
            "ok": ok,
            "os": "linux",
            "privacy_active": p_active,
            "privacy_method": p_method,
            "virtual_display_active": vd_active,
            "virtual_display_supported": true,
            "virtual_display_id": if x11_active { x11_out.as_str() } else if x99 { ":99" } else { "" },
            "virtual_display_name": if x11_active { format!("NodeDeck SideDisplay ({x11_out})") } else if x99 { "NodeDeck Isolated Virtual Display (:99)".to_string() } else { String::new() },
            "virtual_display_mode": if x11_active { "extend" } else if x99 { "isolated" } else { "none" },
            "virtual_display_placement": x11_place,
            "virtual_display_width": if x11_active { x11_w } else if x99 { 1920 } else { 0 },
            "virtual_display_height": if x11_active { x11_h } else if x99 { 1080 } else { 0 },
            "virtual_display_fps": if x11_active { x11_fps } else if x99 { 60 } else { 0 },
            "virtual_display_hidpi": false,
            "virtual_display_backend": if x11_active { "linux_x11_virtual" } else if x99 { "linux_isolated_x99" } else { "linux_x11_virtual" },
            "displays": [],
            "message": msg
        })
    };

    if x99 {
        let msg = if enabled {
            "当前主机已运行在独立虚拟显示器 (:99)，物理显示器天然隔离"
        } else {
            "独立虚拟显示器 (:99) 持续保持物理隔离"
        };
        return build_resp(true, true, "isolated_virtual_display", msg);
    }

    if !enabled {
        let (saved_xrandr, used_bctl, saved_ddc) = {
            let mut g = headless_vd_state().lock().unwrap();
            g.privacy_active = false;
            g.privacy_method.clear();
            let xr = std::mem::take(&mut g.saved_xrandr_outputs);
            let b = g.saved_brightnessctl;
            g.saved_brightnessctl = false;
            let d = g.saved_ddc_vcp10.take();
            (xr, b, d)
        };
        for out_name in saved_xrandr {
            let _ = run_xrandr_for_owner(owner_user, &format!("--output {out_name} --brightness 1"));
        }
        if used_bctl {
            let _ = std::process::Command::new("brightnessctl").arg("-r").output();
        }
        if let Some(prev) = saved_ddc {
            let _ = std::process::Command::new("ddcutil")
                .args(["setvcp", "10", &prev.to_string()])
                .output();
        }
        return build_resp(true, false, "none", "隐私屏已关闭，显示器已恢复");
    }

    let mut methods: Vec<&str> = Vec::new();
    if let Ok(out) = run_xrandr_for_owner(owner_user, "--query") {
        if out.status.success() {
            let txt = String::from_utf8_lossy(&out.stdout);
            let mut phys_outputs = Vec::new();
            for line in txt.lines() {
                if !line.contains(" connected") {
                    continue;
                }
                let Some(name) = line.split_whitespace().next() else { continue };
                let low = name.to_ascii_lowercase();
                let is_virt = low.starts_with("virtual")
                    || low.starts_with("dvi-i-")
                    || low.contains("vkms")
                    || low.contains("evdi");
                if !is_virt {
                    phys_outputs.push(name.to_string());
                }
            }
            if phys_outputs.is_empty() {
                let mut g = headless_vd_state().lock().unwrap();
                g.privacy_active = true;
                g.privacy_method = "headless_no_physical_display".to_string();
                g.saw_stream = false;
                g.idle_ticks = 0;
                return build_resp(
                    true,
                    true,
                    "headless_no_physical_display",
                    "当前 Linux 主机无物理显示器连接，画面仅向远程输出",
                );
            }
            let mut blanked = Vec::new();
            for name in phys_outputs {
                if let Ok(r) = run_xrandr_for_owner(owner_user, &format!("--output {name} --brightness 0")) {
                    if r.status.success() {
                        blanked.push(name);
                    }
                }
            }
            if !blanked.is_empty() {
                let mut g = headless_vd_state().lock().unwrap();
                for name in blanked {
                    if !g.saved_xrandr_outputs.contains(&name) {
                        g.saved_xrandr_outputs.push(name);
                    }
                }
                methods.push("xrandr_lut");
            }
        }
    }

    if let Ok(st) = std::process::Command::new("brightnessctl").arg("-s").output() {
        if st.status.success() {
            if let Ok(z) = std::process::Command::new("brightnessctl").args(["set", "0"]).output() {
                if z.status.success() {
                    headless_vd_state().lock().unwrap().saved_brightnessctl = true;
                    methods.push("backlight");
                }
            }
        }
    }

    if let Ok(out) = std::process::Command::new("ddcutil").args(["getvcp", "10", "--brief"]).output() {
        if out.status.success() {
            let s = String::from_utf8_lossy(&out.stdout);
            let cur_val = s
                .split_whitespace()
                .nth(3)
                .and_then(|v| v.parse::<u32>().ok())
                .unwrap_or(50);
            if let Ok(set_out) = std::process::Command::new("ddcutil").args(["setvcp", "10", "0"]).output() {
                if set_out.status.success() {
                    headless_vd_state().lock().unwrap().saved_ddc_vcp10 = Some(cur_val.max(10));
                    methods.push("ddc_backlight");
                }
            }
        }
    }

    if !methods.is_empty() {
        let method = methods.join("+");
        {
            let mut g = headless_vd_state().lock().unwrap();
            g.privacy_active = true;
            g.privacy_method = method.clone();
            g.saw_stream = false;
            g.idle_ticks = 0;
        }
        return build_resp(
            true,
            true,
            &method,
            "隐私屏已开启（已黑屏物理显示器硬件输出，远程串流画质不受影响）",
        );
    }

    build_resp(
        false,
        false,
        "none",
        "当前 Linux 主机未检测到可控物理显示输出；建议启用独立虚拟显示器 (:99)",
    )
}

#[cfg(target_os = "linux")]
fn clamp_linux_virtual_dims(w: u32, h: u32) -> (u32, u32) {
    let mut fw = w.max(800) as f64;
    let mut fh = h.max(600) as f64;
    // Cap Linux X11/vkms virtual display safely at 2560×1440 to stay within hybrid PRIME
    // Intel+NVIDIA framebuffer limits while preserving the client's aspect ratio.
    let scale = (2560.0 / fw).min(1440.0 / fh).min(1.0);
    fw *= scale;
    fh *= scale;
    let cw = (((fw.round() as u32) / 8) * 8).clamp(800, 2560);
    let ch = (((fh.round() as u32) / 8) * 8).clamp(600, 1440);
    (cw, ch)
}

#[cfg(target_os = "linux")]
fn read_host_conf_port(conf_path: &Path) -> u16 {
    if let Ok(text) = std::fs::read_to_string(conf_path) {
        for line in text.lines() {
            let trimmed = line.trim();
            if let Some(rest) = trimmed.strip_prefix("port") {
                let rest = rest.trim_start();
                if let Some(val) = rest.strip_prefix('=') {
                    if let Ok(p) = val.trim().parse::<u16>() {
                        if p > 0 {
                            return p;
                        }
                    }
                }
            }
        }
    }
    47989
}

#[cfg(target_os = "linux")]
fn wait_sunshine_ready(port: u16, max_wait: Duration) {
    let deadline = std::time::Instant::now() + max_wait;
    let addr: SocketAddr = ([127, 0, 0, 1], port).into();
    while std::time::Instant::now() < deadline {
        if std::net::TcpStream::connect_timeout(&addr, Duration::from_millis(250)).is_ok() {
            // Give Sunshine's async encoder probe (~1.3s) a moment to complete so the very first
            // client /launch request succeeds without hitting "No working encoder".
            std::thread::sleep(Duration::from_millis(1600));
            return;
        }
        std::thread::sleep(Duration::from_millis(200));
    }
}

#[cfg(target_os = "linux")]
fn headless_linux_set_virtual_display(
    user_dir: &Path,
    owner_user: Option<&str>,
    enabled: bool,
    mode: &str,
    placement: &str,
    width: u32,
    height: u32,
    fps: u32,
) -> Value {
    let conf_path = if user_dir.join("host").join("host.conf").exists() {
        user_dir.join("host").join("host.conf")
    } else {
        user_dir.join("host.conf")
    };
    let sunshine_port = read_host_conf_port(&conf_path);
    let set_conf_output = |out_name: Option<&str>| {
        let mut targets = vec![conf_path.clone()];
        if out_name.is_none() {
            let alt = user_dir.join("host.conf");
            if alt != conf_path && alt.is_file() {
                targets.push(alt);
            }
        }
        for target_conf in targets {
            let existing = std::fs::read_to_string(&target_conf).unwrap_or_default();
            let mut lines: Vec<String> = existing
                .lines()
                .filter(|l| !l.trim_start().starts_with("output_name"))
                .map(|s| s.to_string())
                .collect();
            while lines.last().map(|l| l.trim().is_empty()).unwrap_or(false) {
                lines.pop();
            }
            if let Some(n) = out_name.map(|s| s.trim()).filter(|s| !s.is_empty()) {
                lines.push(format!("output_name = {n}"));
            }
            let body = if lines.is_empty() { String::new() } else { format!("{}\n", lines.join("\n")) };
            let _ = std::fs::write(&target_conf, body);
            preserve_owner(&target_conf, owner_user);
        }
    };

    let run_xrandr_as_user = |args: &str| -> std::io::Result<std::process::Output> {
        let valid_user = |s: &str| -> bool {
            !s.is_empty()
                && s != "root"
                && s.len() <= 32
                && s.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-')
        };
        let parsed_args: Vec<&str> = args
            .split_whitespace()
            .filter(|tok| {
                !tok.is_empty()
                    && tok
                        .bytes()
                        .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.' | b':' | b'+' | b'/' | b'x'))
            })
            .collect();
        if let Some(user) = owner_user.filter(|s| valid_user(s)) {
            let uid_str = std::process::Command::new("id")
                .args(["-u", user])
                .output()
                .ok()
                .and_then(|o| {
                    if o.status.success() {
                        Some(String::from_utf8_lossy(&o.stdout).trim().to_string())
                    } else {
                        None
                    }
                })
                .filter(|s| !s.is_empty() && s.bytes().all(|b| b.is_ascii_digit()))
                .unwrap_or_else(|| "1000".to_string());
            let gdm_xauth = format!("/run/user/{uid_str}/gdm/Xauthority");
            let xauth = if std::path::Path::new(&gdm_xauth).is_file() {
                gdm_xauth
            } else {
                format!("/home/{user}/.Xauthority")
            };
            let mut cmd = std::process::Command::new("sudo");
            cmd.args(["-u", user, "DISPLAY=:0", &format!("XAUTHORITY={xauth}"), "xrandr"]);
            cmd.args(&parsed_args);
            cmd.output()
        } else {
            let disp = std::env::var("DISPLAY").unwrap_or_else(|_| ":0".to_string());
            std::process::Command::new("xrandr")
                .env("DISPLAY", disp)
                .args(&parsed_args)
                .output()
        }
    };

    // Scans `xrandr --query` in exact XRRGetScreenResourcesCurrent order so `virt_idx` and
    // `primary_idx` match Sunshine's `x11grab.cpp` 0-based `output_name` numeric display index.
    let find_virt_and_primary = || -> (Option<(String, usize, Vec<String>)>, Option<(String, usize)>) {
        let Ok(out) = run_xrandr_as_user("--query") else { return (None, None); };
        let txt = String::from_utf8_lossy(&out.stdout);
        let mut primary: Option<(String, usize)> = None;
        let mut first_conn: Option<(String, usize)> = None;
        let mut virt: Option<(String, usize, Vec<String>)> = None;
        let mut output_idx: usize = 0;
        let mut cur_is_selected_virt = false;
        for line in txt.lines() {
            if line.starts_with(' ') || line.starts_with('\t') {
                if cur_is_selected_virt {
                    if let Some(mode_tok) = line.split_whitespace().next() {
                        if let Some((_, _, ref mut modes)) = virt {
                            modes.push(mode_tok.to_string());
                        }
                    }
                }
                continue;
            }
            let parts: Vec<&str> = line.split_whitespace().collect();
            if parts.len() < 2 {
                cur_is_selected_virt = false;
                continue;
            }
            let name = parts[0];
            let status = parts[1];
            if status != "connected" && status != "disconnected" {
                cur_is_selected_virt = false;
                continue;
            }
            let idx = output_idx;
            output_idx += 1;
            cur_is_selected_virt = false;
            let low = name.to_ascii_lowercase();
            if low.starts_with("virtual") || low.starts_with("dvi-i-") || low.contains("vkms") || low.contains("evdi") {
                if virt.is_none() || status == "connected" {
                    virt = Some((name.to_string(), idx, Vec::new()));
                    cur_is_selected_virt = true;
                }
                continue;
            }
            if status == "connected" {
                if first_conn.is_none() { first_conn = Some((name.to_string(), idx)); }
                if line.contains(" primary ") { primary = Some((name.to_string(), idx)); }
            }
        }
        (virt, primary.or(first_conn))
    };

    if !enabled {
        let tracked = {
            let mut g = headless_vd_state().lock().unwrap();
            let prev = std::mem::take(&mut g.active_output);
            g.width = 0;
            g.height = 0;
            g.fps = 0;
            g.saw_stream = false;
            g.idle_ticks = 0;
            prev
        };
        let (virt_opt, pri_opt) = find_virt_and_primary();
        let marker_virt = std::fs::read_to_string(headless_vd_marker_path(user_dir))
            .ok()
            .and_then(|s| serde_json::from_str::<Value>(&s).ok())
            .and_then(|v| v["device_id"].as_str().map(|s| s.to_string()))
            .filter(|s| !s.is_empty());
        let had_output_name = read_host_conf_output_name(user_dir).is_some();
        let target_off = if !tracked.is_empty() {
            Some(tracked)
        } else if marker_virt.is_some() {
            marker_virt
        } else {
            virt_opt.map(|(n, _, _)| n)
        };
        let mut disabled_any = false;
        if let Some(v) = target_off {
            let _ = run_xrandr_as_user(&format!("--output {v} --off"));
            disabled_any = true;
        }
        let pri_idx_str = pri_opt.map(|(_, idx)| idx.to_string());
        set_conf_output(pri_idx_str.as_deref());
        let _ = std::fs::remove_file(headless_vd_marker_path(user_dir));
        if (disabled_any || had_output_name) && nodedeck_core::platform::linux::is_local_port_open(sunshine_port) {
            reload_user_sunshine_for(owner_user);
        }
        return json!({
            "ok": true,
            "os": "linux",
            "privacy_active": false,
            "privacy_method": "none",
            "virtual_display_active": false,
            "virtual_display_supported": true,
            "virtual_display_id": "",
            "virtual_display_name": "",
            "virtual_display_mode": "none",
            "virtual_display_placement": placement,
            "virtual_display_width": 0,
            "virtual_display_height": 0,
            "virtual_display_fps": 0,
            "virtual_display_hidpi": false,
            "virtual_display_backend": "linux_x11_virtual",
            "displays": [],
            "message": "Linux 虚拟副屏已关闭，已切回默认物理显示器"
        });
    }

    let norm_mode = match mode.trim().to_ascii_lowercase().as_str() {
        "extend" | "secondary" | "wireless_secondary" => "extend",
        _ => "isolated",
    };
    let x99 = Path::new("/tmp/.X11-unix/X99").exists();
    if norm_mode == "isolated" && x99 {
        return json!({
            "ok": true,
            "os": "linux",
            "privacy_active": true,
            "privacy_method": "isolated_virtual_display",
            "virtual_display_active": true,
            "virtual_display_supported": true,
            "virtual_display_id": ":99",
            "virtual_display_name": "NodeDeck Isolated Virtual Display (:99)",
            "virtual_display_mode": "isolated",
            "virtual_display_placement": placement,
            "virtual_display_width": 1920,
            "virtual_display_height": 1080,
            "virtual_display_fps": 60,
            "virtual_display_hidpi": false,
            "virtual_display_backend": "linux_isolated_x99",
            "displays": [],
            "message": "独立虚拟显示器 (:99) 已在运行中"
        });
    }
    if norm_mode == "extend" || norm_mode == "isolated" {
        let (eff_w, eff_h) = clamp_linux_virtual_dims(width, height);
        let eff_fps = fps.clamp(30, 120);
        let (mut virt_opt, mut pri_opt) = find_virt_and_primary();
        if virt_opt.is_none() {
            // Root mesh daemon can safely attempt `modprobe vkms` once to expose a kernel virtual connector
            let _ = std::process::Command::new("modprobe").arg("vkms").output();
            std::thread::sleep(std::time::Duration::from_millis(750));
            let rescan = find_virt_and_primary();
            virt_opt = rescan.0;
            pri_opt = rescan.1;
        }
        if let Some((virt, virt_idx, builtin_modes)) = virt_opt {
            let can_live_reposition = {
                let g = headless_vd_state().lock().unwrap();
                norm_mode == "extend"
                    && !g.active_output.is_empty()
                    && g.active_output == virt
                    && g.width == eff_w
                    && g.height == eff_h
                    && g.fps == eff_fps
            };
            let pos_flag = match placement {
                "left" => "--left-of",
                "top" | "above" => "--above",
                "bottom" | "below" => "--below",
                _ => "--right-of",
            };
            let native_mode = format!("{eff_w}x{eff_h}");
            let chosen_mode = if builtin_modes.iter().any(|m| m == &native_mode) {
                native_mode
            } else {
                let mode_name = format!("ND_{eff_w}x{eff_h}_{eff_fps}");
                if let Ok(cvt_out) = std::process::Command::new("cvt")
                    .args([&eff_w.to_string(), &eff_h.to_string(), &eff_fps.to_string()])
                    .output()
                {
                    let txt = String::from_utf8_lossy(&cvt_out.stdout);
                    if let Some(mline) = txt.lines().find(|l| l.trim_start().starts_with("Modeline ")) {
                        let tokens: Vec<&str> = mline.split_whitespace().collect();
                        if tokens.len() >= 12 {
                            let rest = tokens[2..].join(" ");
                            let _ = run_xrandr_as_user(&format!("--newmode {mode_name} {rest}"));
                            let _ = run_xrandr_as_user(&format!("--addmode {virt} {mode_name}"));
                        }
                    }
                }
                mode_name
            };
            let pos_arg = pri_opt.map(|(p, _)| format!("{pos_flag} {p}")).unwrap_or_default();
            let mut applied = run_xrandr_as_user(&format!("--output {virt} --mode {chosen_mode} {pos_arg}"))
                .map(|o| o.status.success())
                .unwrap_or(false);
            if !can_live_reposition && applied {
                // GNOME Shell / Mutter often overrides a newly enabled virtual output back to its
                // default 1024x768 preferred mode ~200-400ms after activation; re-assert target mode.
                std::thread::sleep(std::time::Duration::from_millis(450));
                let _ = run_xrandr_as_user(&format!("--output {virt} --mode {chosen_mode} {pos_arg}"));
            }
            if !applied {
                applied = run_xrandr_as_user(&format!("--output {virt} --auto {pos_arg}"))
                    .map(|o| o.status.success())
                    .unwrap_or(false);
            }
            if applied {
                if let Ok(mut g) = headless_vd_state().lock() {
                    g.active_output = virt.clone();
                    g.width = eff_w;
                    g.height = eff_h;
                    g.fps = eff_fps;
                    g.placement = placement.to_string();
                    if !can_live_reposition {
                        g.saw_stream = false;
                        g.idle_ticks = 0;
                    }
                }
                if !can_live_reposition {
                    // Sunshine's Linux X11 backend (`x11grab.cpp`) selects displays by 0-based
                    // XRandR output index (e.g. `5`), NOT by string name (`Virtual-2-1`).
                    let idx_str = virt_idx.to_string();
                    set_conf_output(Some(&idx_str));
                    let mp = headless_vd_marker_path(user_dir);
                    if let Ok(marker_json) = serde_json::to_string_pretty(&json!({
                        "os": "linux",
                        "device_id": virt,
                        "mode": norm_mode,
                        "output_name": idx_str,
                    })) {
                        let _ = std::fs::write(&mp, marker_json);
                        preserve_owner(&mp, owner_user);
                    }
                    reload_user_sunshine_for(owner_user);
                    wait_sunshine_ready(sunshine_port, Duration::from_secs(8));
                }
                return json!({
                    "ok": true,
                    "os": "linux",
                    "privacy_active": norm_mode == "isolated",
                    "privacy_method": if norm_mode == "isolated" { "linux_x11_virtual" } else { "none" },
                    "virtual_display_active": true,
                    "virtual_display_supported": true,
                    "virtual_display_id": virt,
                    "virtual_display_name": format!("NodeDeck SideDisplay ({virt})"),
                    "virtual_display_mode": norm_mode,
                    "virtual_display_placement": placement,
                    "virtual_display_width": eff_w,
                    "virtual_display_height": eff_h,
                    "virtual_display_fps": eff_fps,
                    "virtual_display_hidpi": false,
                    "virtual_display_backend": "linux_x11_virtual",
                    "displays": [],
                    "message": if can_live_reposition {
                        format!("Linux 无线副屏 ({virt}) 已实时调整方位至 {placement} ({eff_w}×{eff_h}@{eff_fps}Hz)")
                    } else if norm_mode == "isolated" {
                        format!("Linux 仅虚拟屏已开启 ({virt} [id:{virt_idx}], {eff_w}×{eff_h}@{eff_fps}Hz)")
                    } else {
                        format!("Linux 无线扩展副屏已开启 ({virt} [id:{virt_idx}], {eff_w}×{eff_h}@{eff_fps}Hz)")
                    }
                });
            }
        }
        return json!({
            "ok": false,
            "os": "linux",
            "privacy_active": false,
            "privacy_method": "none",
            "virtual_display_active": false,
            "virtual_display_supported": false,
            "virtual_display_id": "",
            "virtual_display_name": "",
            "virtual_display_mode": "none",
            "virtual_display_placement": placement,
            "virtual_display_width": 0,
            "virtual_display_height": 0,
            "virtual_display_fps": 0,
            "virtual_display_hidpi": false,
            "virtual_display_backend": "none",
            "displays": [],
            "message": "当前 Linux Xorg 会话未暴露虚拟输出（NVIDIA 驱动可安装 `evdi-dkms` 或配置虚拟输出，或在主机配置切换为独立虚拟屏 :99）"
        });
    }

    unreachable!()
}

#[cfg(target_os = "linux")]
#[derive(Default)]
struct HeadlessMicState {
    active: bool,
    sink_name: String,
    module_id: Option<String>,
    owner_user: Option<String>,
    sample_rate: u32,
    channels: u16,
    packets_rx: u64,
    level: f32,
    pacat_child: Option<std::process::Child>,
}

#[cfg(target_os = "linux")]
fn headless_mic_state() -> &'static std::sync::Mutex<HeadlessMicState> {
    static ST: std::sync::OnceLock<std::sync::Mutex<HeadlessMicState>> = std::sync::OnceLock::new();
    ST.get_or_init(|| std::sync::Mutex::new(HeadlessMicState::default()))
}

#[cfg(target_os = "linux")]
fn run_pulse_cmd_as_owner(owner_user: Option<&str>, cmd: &str) -> std::io::Result<std::process::Output> {
    let u = owner_user.filter(|s| !s.is_empty() && *s != "root");
    let sh_cmd = if let Some(user) = u {
        format!(
            "UID_NUM=$(id -u {user} 2>/dev/null || echo 1000); \
             sudo -u {user} XDG_RUNTIME_DIR=/run/user/$UID_NUM PULSE_RUNTIME_PATH=/run/user/$UID_NUM/pulse {cmd}"
        )
    } else {
        cmd.to_string()
    };
    std::process::Command::new("sh").args(["-c", &sh_cmd]).output()
}

#[cfg(target_os = "linux")]
fn headless_linux_mic_set_state(
    owner_user: Option<&str>,
    active: bool,
    sample_rate: u32,
    channels: u16,
) -> serde_json::Value {
    use serde_json::json;
    let mut g = headless_mic_state().lock().unwrap();
    if let Some(mut ch) = g.pacat_child.take() {
        let _ = ch.kill();
        let _ = ch.wait();
    }
    if !active {
        if let Some(mid) = g.module_id.take() {
            let _ = run_pulse_cmd_as_owner(g.owner_user.as_deref().or(owner_user), &format!("pactl unload-module {mid}"));
        }
        g.active = false;
        g.sink_name.clear();
        g.level = 0.0;
        return json!({
            "ok": true,
            "active": false,
            "sink_name": "",
            "packets_rx": g.packets_rx,
            "level": 0.0,
        });
    }

    // Unload any previously created module before creating a fresh sink.
    if let Some(mid) = g.module_id.take() {
        let _ = run_pulse_cmd_as_owner(g.owner_user.as_deref().or(owner_user), &format!("pactl unload-module {mid}"));
    }

    let mut sink_name = "buffer".to_string();
    let mut created_mod: Option<String> = None;
    if let Ok(out) = run_pulse_cmd_as_owner(
        owner_user,
        "pactl load-module module-null-sink sink_name=nodedeck_virtual_mic sink_properties=device.description=NodeDeck_Remote_Mic",
    ) {
        if out.status.success() {
            let mid = String::from_utf8_lossy(&out.stdout).trim().to_string();
            if !mid.is_empty() {
                created_mod = Some(mid);
            }
            sink_name = "nodedeck_virtual_mic".to_string();
        }
    }
    if sink_name == "nodedeck_virtual_mic" {
        let u = owner_user.filter(|s| !s.is_empty() && *s != "root");
        let mut cmd = std::process::Command::new("sh");
        let sh_cmd = if let Some(user) = u {
            format!(
                "UID_NUM=$(id -u {user} 2>/dev/null || echo 1000); \
                 exec sudo -u {user} XDG_RUNTIME_DIR=/run/user/$UID_NUM PULSE_RUNTIME_PATH=/run/user/$UID_NUM/pulse \
                 pacat --playback --device=nodedeck_virtual_mic --raw --format=s16le --rate={sample_rate} --channels={channels}"
            )
        } else {
            format!("exec pacat --playback --device=nodedeck_virtual_mic --raw --format=s16le --rate={sample_rate} --channels={channels}")
        };
        cmd.args(["-c", &sh_cmd])
            .stdin(std::process::Stdio::piped())
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::null());
        if let Ok(child) = cmd.spawn() {
            g.pacat_child = Some(child);
        }
    }
    g.active = true;
    g.sink_name = sink_name.clone();
    g.module_id = created_mod;
    g.owner_user = owner_user.map(|s| s.to_string());
    g.sample_rate = sample_rate;
    g.channels = channels;
    g.packets_rx = 0;
    g.level = 0.0;
    json!({
        "ok": true,
        "active": true,
        "sink_name": sink_name,
        "sample_rate": sample_rate,
        "channels": channels,
    })
}

#[cfg(target_os = "linux")]
fn headless_linux_mic_push(_seq: u64, pcm_b64: &str, _sample_rate: u32) -> serde_json::Value {
    use base64::Engine as _;
    use serde_json::json;
    let Ok(pcm) = base64::engine::general_purpose::STANDARD.decode(pcm_b64.trim()) else {
        return json!({"ok": false, "error": "Invalid base64 PCM payload"});
    };
    let mut sum_sq: f64 = 0.0;
    let mut count: usize = 0;
    for chunk in pcm.chunks_exact(2) {
        let s = i16::from_le_bytes([chunk[0], chunk[1]]) as f64 / 32768.0;
        sum_sq += s * s;
        count += 1;
    }
    let rms = if count > 0 { (sum_sq / count as f64).sqrt().clamp(0.0, 1.0) as f32 } else { 0.0 };
    let mut g = headless_mic_state().lock().unwrap();
    if !g.active {
        return json!({"ok": false, "error": "Remote mic receiver is inactive"});
    }
    g.packets_rx = g.packets_rx.saturating_add(1);
    g.level = rms;
    {
        use std::io::Write;
        if let Some(ref mut ch) = g.pacat_child {
            if let Some(ref mut stdin) = ch.stdin {
                let _ = stdin.write_all(&pcm);
                let _ = stdin.flush();
            }
        }
    }
    json!({
        "ok": true,
        "packets_rx": g.packets_rx,
        "level": g.level,
        "sink_name": g.sink_name,
    })
}

#[cfg(target_os = "linux")]
fn headless_linux_mic_status() -> serde_json::Value {
    use serde_json::json;
    let g = headless_mic_state().lock().unwrap();
    json!({
        "ok": true,
        "active": g.active,
        "sink_name": g.sink_name,
        "sample_rate": g.sample_rate,
        "channels": g.channels,
        "packets_rx": g.packets_rx,
        "level": g.level,
    })
}
