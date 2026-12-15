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
use nodedeck_core::peer_protocol::{
    constant_time_eq, is_allowed_mesh_or_loopback_ip, PEER_FILE_AGENT_PORT,
};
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
    #[cfg(target_os = "linux")]
    access_store: Arc<Mutex<Option<(PathBuf, Arc<HostAccessStore>)>>>,
}

impl HeadlessPeerHandle {
    pub fn start(state_dir: PathBuf) -> Self {
        let handle = Self {
            auth_token: Arc::new(Mutex::new(String::new())),
            ssh_user: Arc::new(Mutex::new(String::new())),
            #[cfg(target_os = "linux")]
            access_store: Arc::new(Mutex::new(None)),
        };
        #[cfg(target_os = "linux")]
        {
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
    let path = raw_target.split('?').next().unwrap_or(raw_target);

    let mut content_len: usize = 0;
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
    if expected_tok.is_empty() || !constant_time_eq(&expected_tok, &mesh_hdr) {
        let _ = write_json(&mut stream, 401, "Unauthorized", json!({"ok": false, "error": "Invalid mesh auth token"})).await;
        return Ok(());
    }

    // Read body if present (bounded at 256 KB)
    let mut body = buf[header_end..].to_vec();
    let cap = content_len.min(256 * 1024);
    while body.len() < cap {
        let need = (cap - body.len()).min(tmp.len());
        let n = tokio::time::timeout(Duration::from_secs(5), stream.read(&mut tmp[..need])).await??;
        if n == 0 {
            break;
        }
        body.extend_from_slice(&tmp[..n]);
    }
    body.truncate(cap);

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

    if method == "GET" && path == "/peer/v1/ping" {
        let authorized = !client_token.is_empty() && store.is_authorized(&client_token);
        let host_name = hostname::get().ok().and_then(|s| s.into_string().ok()).unwrap_or_default();
        write_json(
            &mut stream,
            200,
            "OK",
            json!({
                "ok": true,
                "platform": "linux",
                "hostname": host_name,
                "auth_required": true,
                "authorized": authorized,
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

        match store.verify_password(pwd, &peer_addr.ip().to_string()) {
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
                        "sunshine_paired": sunshine_paired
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

    if client_token.is_empty() || !store.is_authorized(&client_token) {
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
        ("GET", "/peer/v1/display/status") | ("POST", "/peer/v1/privacy") => {
            let x99 = Path::new("/tmp/.X11-unix/X99").exists();
            let msg = if x99 {
                "当前 Linux 服务器运行在独立虚拟显示器 (:99)，物理显示器天然隔离"
            } else {
                "无头 Linux 节点未检测到可控硬件背光，建议启用独立虚拟显示器 (:99)"
            };
            write_json(
                &mut stream,
                200,
                "OK",
                json!({
                    "ok": x99,
                    "os": "linux",
                    "privacy_active": x99,
                    "privacy_method": if x99 { "isolated_virtual_display" } else { "none" },
                    "virtual_display_active": x99,
                    "virtual_display_supported": true,
                    "virtual_display_id": if x99 { ":99" } else { "" },
                    "virtual_display_name": if x99 { "NodeDeck Isolated Virtual Display (:99)" } else { "" },
                    "displays": [],
                    "message": msg
                }),
            )
            .await?;
        }
        _ => {
            write_json(&mut stream, 404, "Not Found", json!({"ok": false, "error": "Endpoint not available in headless mesh daemon"})).await?;
        }
    }

    Ok(())
}
