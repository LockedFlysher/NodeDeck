use anyhow::{bail, Result};
use serde::Serialize;
use serde_json::{json, Value};
use std::collections::{HashMap, HashSet};
use std::io::{Read, Write};
use std::net::SocketAddr;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpListener, TcpStream};

use crate::host_access::{HostAccessStore, HostAccessVerifyResult};
use crate::ssh_ops::{self, SftpEntry, SshTarget};
use nodedeck_core::sunshine::{revoke_client_certs_from_state, sync_client_certs_to_state};
use nodedeck_core::ControlPlaneClientCert;

pub use nodedeck_core::peer_protocol::{
    clipboard_hash, derive_auth_token, is_allowed_mesh_or_loopback_ip,
    is_protected_security_path, make_non_colliding_name, FileConflictPolicy, MAX_CLIPBOARD_BYTES,
    PEER_FILE_AGENT_PORT,
};
pub use nodedeck_core::platform::constant_time_eq;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PeerClipboardSnapshot {
    pub changed: bool,
    pub text: Option<String>,
    pub hash: String,
    pub empty: bool,
}

fn percent_encode_query(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    for b in s.as_bytes() {
        match *b {
            b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'-' | b'_' | b'.' | b'~' => {
                out.push(*b as char);
            }
            _ => out.push_str(&format!("%{:02X}", b)),
        }
    }
    out
}

fn percent_decode_query(s: &str) -> String {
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

fn parse_query_map(raw_target: &str) -> (&str, HashMap<String, String>) {
    let mut map = HashMap::new();
    let (path, q) = match raw_target.split_once('?') {
        Some((p, q)) => (p, q),
        None => return (raw_target, map),
    };
    for pair in q.split('&') {
        if let Some((k, v)) = pair.split_once('=') {
            map.insert(percent_decode_query(k), percent_decode_query(v));
        }
    }
    (path, map)
}

fn expand_local_path(raw: &str) -> PathBuf {
    let t = raw.trim();
    let home = std::env::var("NODEDECK_LOCAL_FILES_DIR")
        .ok()
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
        .map(PathBuf::from)
        .or_else(dirs::home_dir)
        .unwrap_or_else(|| PathBuf::from("."));
    if t.is_empty() || t == "~" {
        return home;
    }
    if let Some(rest) = t.strip_prefix("~/").or_else(|| t.strip_prefix("~\\")) {
        return home.join(rest);
    }
    PathBuf::from(t)
}

fn join_remote_path(dir: &str, name: &str) -> String {
    let d = dir.trim();
    if d.contains('\\') || (d.len() >= 2 && d.as_bytes()[1] == b':') {
        let sep = if d.contains('\\') { "\\" } else { "/" };
        if d.ends_with('\\') || d.ends_with('/') {
            format!("{d}{name}")
        } else {
            format!("{d}{sep}{name}")
        }
    } else if d.is_empty() || d == "/" {
        format!("/{name}")
    } else if d.ends_with('/') {
        format!("{d}{name}")
    } else {
        format!("{d}/{name}")
    }
}

fn base_name(path: &str) -> String {
    let trimmed = path.trim().trim_end_matches(|c| c == '/' || c == '\\');
    if let Some(pos) = trimmed.rfind(|c| c == '/' || c == '\\') {
        trimmed[pos + 1..].to_string()
    } else {
        trimmed.to_string()
    }
}

fn find_header_end(buf: &[u8]) -> Option<usize> {
    buf.windows(4).position(|w| w == b"\r\n\r\n").map(|p| p + 4)
}

// =============================================================================
// 1. Authenticated Zero-SSH Peer File Server (TCP 48025)
// =============================================================================

pub type CertAuthorizerFn = Arc<dyn Fn(&str, &str, &str) -> bool + Send + Sync>;
pub type CertRevokerFn = Arc<dyn Fn(&str) + Send + Sync>;
pub type HostNameProviderFn = Arc<dyn Fn() -> String + Send + Sync>;

#[derive(Clone)]
pub struct PeerServerHooks {
    pub host_access: Arc<HostAccessStore>,
    pub state_dir: PathBuf,
    pub cert_authorizer: Option<CertAuthorizerFn>,
    pub cert_revoker: Option<CertRevokerFn>,
    pub lan_discovery: Option<Arc<crate::lan_discovery::LanDiscoveryManager>>,
    pub pty: Arc<crate::pty_terminal::PtyManager>,
    pub remote_mic: Arc<crate::remote_mic::RemoteMicManager>,
    pub updater: Arc<nodedeck_core::updater::UpdateManager>,
    pub quit_trigger: Option<Arc<dyn Fn() + Send + Sync>>,
    pub host_name_provider: Option<HostNameProviderFn>,
}

pub fn default_sunshine_state_path(state_dir: &Path) -> PathBuf {
    // CRITICAL: ALWAYS use the exact same `file_state` resolution as `nodedeck-core::write_host_conf`
    // and `sunshine.exe` / `nodedeck-host` so password-authorized client certificates are written
    // into the exact `host_state.json` file that Sunshine actually loads!
    nodedeck_core::resolve_state_file_path(state_dir)
}

pub fn reload_local_sunshine_if_idle(state_dir: &Path) {
    let port = nodedeck_core::read_configured_port(state_dir);
    let was_listening = std::net::TcpStream::connect_timeout(
        &std::net::SocketAddr::from(([127, 0, 0, 1], port)),
        std::time::Duration::from_millis(120),
    )
    .is_ok();
    #[cfg(target_os = "linux")]
    {
        if was_listening && !nodedeck_core::platform::linux::has_active_stream_session(port) {
            let _ = nodedeck_core::platform::linux::reload_user_sunshine(false);
        }
    }
    #[cfg(target_os = "windows")]
    {
        if was_listening && !nodedeck_core::platform::windows::has_active_stream_session(port) {
            if nodedeck_core::platform::windows::start_local_sunshine(state_dir, true) {
                let _ = nodedeck_core::platform::windows::wait_until_listening(
                    port,
                    std::time::Duration::from_secs(5),
                );
            }
        }
    }
    #[cfg(target_os = "macos")]
    {
        if was_listening && !nodedeck_core::platform::macos::has_active_stream_session(port) {
            if nodedeck_core::platform::macos::start_local_sunshine(state_dir, true) {
                let _ = nodedeck_core::platform::macos::wait_until_listening(
                    port,
                    std::time::Duration::from_secs(5),
                );
            }
        }
    }
}

pub struct PeerFileServerHandle {
    auth_token: Arc<Mutex<String>>,
}

impl PeerFileServerHandle {
    pub fn start(
        initial_token: String,
        host_access: Arc<HostAccessStore>,
        state_dir: PathBuf,
        lan_discovery: Arc<crate::lan_discovery::LanDiscoveryManager>,
        pty: Arc<crate::pty_terminal::PtyManager>,
        remote_mic: Arc<crate::remote_mic::RemoteMicManager>,
        updater: Arc<nodedeck_core::updater::UpdateManager>,
        quit_trigger: Option<Arc<dyn Fn() + Send + Sync>>,
        host_name_provider: HostNameProviderFn,
    ) -> Self {
        nodedeck_core::warm_local_metrics_cache();
        let auth_dir = state_dir.clone();
        let rev_dir = state_dir.clone();
        let hooks = PeerServerHooks {
            host_access,
            state_dir: state_dir.clone(),
            cert_authorizer: Some(Arc::new(move |unique_id: &str, device_name: &str, cert_pem: &str| {
                let state_file = default_sunshine_state_path(&auth_dir);
                let cert = ControlPlaneClientCert {
                    device_id: unique_id.to_string(),
                    device_name: device_name.to_string(),
                    unique_id: unique_id.to_string(),
                    cert_pem: cert_pem.to_string(),
                };
                match sync_client_certs_to_state(&state_file, &[cert]) {
                    Ok(changed) => {
                        if changed {
                            reload_local_sunshine_if_idle(&auth_dir);
                        }
                        true
                    }
                    Err(_) => false,
                }
            })),
            cert_revoker: Some(Arc::new(move |cert_pem: &str| {
                let state_file = default_sunshine_state_path(&rev_dir);
                if let Ok(true) = revoke_client_certs_from_state(&state_file, Some(cert_pem)) {
                    reload_local_sunshine_if_idle(&rev_dir);
                }
            })),
            lan_discovery: Some(lan_discovery),
            pty,
            remote_mic,
            updater,
            quit_trigger,
            host_name_provider: Some(host_name_provider),
        };
        let auth_token = Arc::new(Mutex::new(initial_token));
        let tok_ref = Arc::clone(&auth_token);
        tokio::spawn(async move {
            let bind_addr = format!("0.0.0.0:{PEER_FILE_AGENT_PORT}");
            let Ok(listener) = TcpListener::bind(&bind_addr).await else {
                return;
            };
            loop {
                let Ok((stream, peer_addr)) = listener.accept().await else {
                    continue;
                };
                let tok = Arc::clone(&tok_ref);
                let hk = hooks.clone();
                tokio::spawn(async move {
                    let _ = handle_peer_conn(stream, peer_addr, tok, hk).await;
                });
            }
        });
        Self { auth_token }
    }

    pub fn set_auth_token(&self, token: String) {
        if let Ok(mut g) = self.auth_token.lock() {
            *g = token;
        }
    }
}

async fn write_peer_json(stream: &mut TcpStream, status: u16, reason: &str, v: Value) -> Result<()> {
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

async fn read_exact_body(
    stream: &mut TcpStream,
    initial: &[u8],
    content_len: usize,
) -> Result<Vec<u8>> {
    let mut out = Vec::with_capacity(content_len);
    let take = initial.len().min(content_len);
    out.extend_from_slice(&initial[..take]);
    let mut tmp = [0u8; 16384];
    while out.len() < content_len {
        let need = (content_len - out.len()).min(tmp.len());
        let n = stream.read(&mut tmp[..need]).await?;
        if n == 0 {
            bail!("Unexpected EOF reading request body");
        }
        out.extend_from_slice(&tmp[..n]);
    }
    Ok(out)
}

async fn handle_peer_conn(
    mut stream: TcpStream,
    peer_addr: SocketAddr,
    auth_token: Arc<Mutex<String>>,
    hooks: PeerServerHooks,
) -> Result<()> {
    let is_mesh_or_loopback = is_allowed_mesh_or_loopback_ip(peer_addr.ip());
    let is_lan_or_loopback = crate::lan_discovery::is_private_lan_or_loopback_ip(peer_addr.ip());
    if !is_mesh_or_loopback && !is_lan_or_loopback {
        write_peer_json(
            &mut stream,
            403,
            "Forbidden",
            json!({"ok": false, "error": "Private LAN, encrypted private mesh (10.99.x.x), or loopback required"}),
        )
        .await?;
        return Ok(());
    }

    let mut buf = Vec::with_capacity(8192);
    let mut tmp = [0u8; 4096];
    let header_end = loop {
        let n = stream.read(&mut tmp).await?;
        if n == 0 {
            return Ok(());
        }
        buf.extend_from_slice(&tmp[..n]);
        if let Some(pos) = find_header_end(&buf) {
            break pos;
        }
        if buf.len() > 64 * 1024 {
            return Ok(());
        }
    };

    let header_str = String::from_utf8_lossy(&buf[..header_end - 4]);
    let mut lines = header_str.split("\r\n");
    let req_line = lines.next().unwrap_or("");
    let mut parts = req_line.split_whitespace();
    let method = parts.next().unwrap_or("").to_ascii_uppercase();
    let raw_target = parts.next().unwrap_or("/");

    let mut headers: HashMap<String, String> = HashMap::new();
    for line in lines {
        if let Some((k, v)) = line.split_once(':') {
            headers.insert(k.trim().to_ascii_lowercase(), v.trim().to_string());
        }
    }

    let content_len: u64 = headers
        .get("content-length")
        .and_then(|s| s.parse().ok())
        .unwrap_or(0);
    let initial_body = &buf[header_end..];
    let (path, query) = parse_query_map(raw_target);
    let peer_ip_str = peer_addr.ip().to_string();

    // Public (unauthenticated, rate-limited) LAN 6-Digit Mutual Confirmation Pairing routes:
    if method == "POST" && path == "/peer/v1/lan-pair/request" {
        let Some(ref lan) = hooks.lan_discovery else {
            write_peer_json(
                &mut stream,
                503,
                "Service Unavailable",
                json!({"ok": false, "error": "LAN pairing unavailable"}),
            )
            .await?;
            return Ok(());
        };
        let body = read_exact_body(&mut stream, initial_body, (content_len as usize).min(128 * 1024)).await?;
        let v: Value = serde_json::from_slice(&body).unwrap_or(json!({}));
        let requester_device_id = v["requester_device_id"].as_str().unwrap_or("");
        let requester_name = v["requester_name"].as_str().unwrap_or("");
        let requester_os = v["requester_os"].as_str().unwrap_or("");
        let requester_cert_pem = v["requester_cert_pem"].as_str().unwrap_or("");
        let requester_unique_id = v["requester_unique_id"].as_str().unwrap_or("");
        let host_os = nodedeck_core::platform::current_platform_name();
        let host_name = hooks
            .host_name_provider
            .as_ref()
            .map(|f| f())
            .filter(|s| !s.trim().is_empty())
            .or_else(|| hostname::get().ok().and_then(|h| h.into_string().ok()))
            .unwrap_or_else(|| host_os.to_string());
        match lan.create_incoming_request(
            &peer_ip_str,
            requester_device_id,
            requester_name,
            requester_os,
            requester_cert_pem,
            requester_unique_id,
            &host_name,
            host_os,
        ) {
            Ok(resp) => {
                write_peer_json(&mut stream, 200, "OK", serde_json::to_value(resp)?).await?;
            }
            Err(crate::lan_discovery::LanPairError::RateLimited) => {
                write_peer_json(
                    &mut stream,
                    429,
                    "Too Many Requests",
                    json!({"ok": false, "code": "RATE_LIMITED", "error": "配对请求过于频繁，请 1 分钟后再试"}),
                )
                .await?;
            }
            Err(crate::lan_discovery::LanPairError::InvalidRequest(msg)) => {
                write_peer_json(
                    &mut stream,
                    400,
                    "Bad Request",
                    json!({"ok": false, "error": msg}),
                )
                .await?;
            }
        }
        return Ok(());
    }

    if method == "GET" && path == "/peer/v1/lan-pair/status" {
        let Some(ref lan) = hooks.lan_discovery else {
            write_peer_json(
                &mut stream,
                503,
                "Service Unavailable",
                json!({"ok": false, "error": "LAN pairing unavailable"}),
            )
            .await?;
            return Ok(());
        };
        let request_id = query.get("request_id").map(|s| s.as_str()).unwrap_or("");
        match lan.poll_status(&peer_ip_str, request_id) {
            Ok(val) => {
                write_peer_json(&mut stream, 200, "OK", val).await?;
            }
            Err(crate::lan_discovery::LanPairError::RateLimited) => {
                write_peer_json(
                    &mut stream,
                    429,
                    "Too Many Requests",
                    json!({"ok": false, "code": "RATE_LIMITED", "error": "轮询过于频繁，请稍后再试"}),
                )
                .await?;
            }
            Err(crate::lan_discovery::LanPairError::InvalidRequest(msg)) => {
                write_peer_json(
                    &mut stream,
                    400,
                    "Bad Request",
                    json!({"ok": false, "error": msg}),
                )
                .await?;
            }
        }
        return Ok(());
    }

    let expected_mesh = auth_token.lock().map(|g| g.clone()).unwrap_or_default();
    let expected_lan = hooks
        .lan_discovery
        .as_ref()
        .map(|l| l.lan_peer_token().to_string())
        .unwrap_or_default();
    let provided = headers.get("x-nodedeck-mesh-auth").map(|s| s.as_str()).unwrap_or("");
    let client_token = headers
        .get("x-nodedeck-client-token")
        .map(|s| s.as_str())
        .unwrap_or("");

    let mesh_auth_matched = !expected_mesh.is_empty()
        && !provided.is_empty()
        && constant_time_eq(provided.as_bytes(), expected_mesh.as_bytes());
    let lan_peer_tok_matched = !expected_lan.is_empty()
        && !provided.is_empty()
        && constant_time_eq(provided.as_bytes(), expected_lan.as_bytes());
    let client_tok_authorized = hooks.host_access.is_authorized(client_token);

    if !provided.is_empty() && !mesh_auth_matched && !lan_peer_tok_matched {
        write_peer_json(
            &mut stream,
            401,
            "Unauthorized",
            json!({"ok": false, "error": "Invalid mesh auth token"}),
        )
        .await?;
        return Ok(());
    }

    // Same-account devices holding the 256-bit derived account auth token may communicate
    // over EITHER encrypted EasyTier Mesh (10.99.x.x) OR a direct private RFC1918 LAN
    // (public WAN, CGNAT, and co-op 10.100.x.x are already blocked with 403 above).
    let via_cloud_mesh = (is_mesh_or_loopback || is_lan_or_loopback) && mesh_auth_matched;
    let via_trusted_lan_client =
        client_tok_authorized && (provided.is_empty() || lan_peer_tok_matched || mesh_auth_matched);

    if !via_cloud_mesh && !via_trusted_lan_client {
        let err_msg = if expected_mesh.is_empty() {
            "Account not signed in and client token not authorized"
        } else if !is_mesh_or_loopback {
            "Trusted LAN pairing token required over LAN"
        } else {
            "Invalid mesh auth token"
        };
        write_peer_json(
            &mut stream,
            401,
            "Unauthorized",
            json!({"ok": false, "error": err_msg}),
        )
        .await?;
        return Ok(());
    }

    let require_pwd = hooks.host_access.require_same_account_password();
    let same_account_auto_trust = via_cloud_mesh && !require_pwd;

    // Public (mesh-authenticated) routes that do not require an already-authorized client token:
    if method == "GET" && path == "/peer/v1/metrics" {
        let metrics = tokio::task::spawn_blocking(nodedeck_core::collect_local_metrics_json)
            .await
            .unwrap_or_else(|_| json!({"ok": false, "error": "Failed to collect local metrics"}));
        write_peer_json(&mut stream, 200, "OK", metrics).await?;
        return Ok(());
    }

    if method == "GET" && path == "/peer/v1/ping" {
        let platform = nodedeck_core::platform::current_platform_name();
        let host_name = hostname::get()
            .ok()
            .and_then(|h| h.into_string().ok())
            .unwrap_or_else(|| platform.to_string());
        let home = dirs::home_dir()
            .map(|p| p.to_string_lossy().into_owned())
            .unwrap_or_else(|| "~".into());
        let is_auth = same_account_auto_trust || hooks.host_access.is_authorized(client_token);
        write_peer_json(
            &mut stream,
            200,
            "OK",
            json!({
                "ok": true,
                "protocol": 2,
                "platform": platform,
                "app_version": nodedeck_core::updater::normalize_version(nodedeck_core::updater::CURRENT_VERSION),
                "remote_update_supported": true,
                "hostname": host_name,
                "home": home,
                "clipboard": true,
                "auth_required": require_pwd,
                "authorized": is_auth,
                "same_account_auto_trust": same_account_auto_trust
            }),
        )
        .await?;
        return Ok(());
    }

    if method == "POST" && path == "/peer/v1/authorize" {
        let body = read_exact_body(&mut stream, initial_body, (content_len as usize).min(128 * 1024)).await?;
        let v: Value = serde_json::from_slice(&body).unwrap_or(json!({}));
        let password = v["password"].as_str().unwrap_or("");
        let client_id = v["client_id"].as_str().unwrap_or("");
        let device_name = v["device_name"].as_str().unwrap_or("NodeDeck Client");
        let unique_id = v["unique_id"].as_str().unwrap_or("");
        let cert_pem = v["cert_pem"].as_str().unwrap_or("");
        let remember = v["remember"].as_bool().unwrap_or(false);

        let verify_res = if same_account_auto_trust {
            HostAccessVerifyResult::Ok
        } else {
            hooks.host_access.verify_password(password, &peer_ip_str)
        };

        match verify_res {
            HostAccessVerifyResult::RateLimited => {
                write_peer_json(
                    &mut stream,
                    429,
                    "Too Many Requests",
                    json!({
                        "ok": false,
                        "code": "RATE_LIMITED",
                        "error": "密码错误次数过多，请 1 分钟后再试"
                    }),
                )
                .await?;
                return Ok(());
            }
            HostAccessVerifyResult::WrongPassword => {
                write_peer_json(
                    &mut stream,
                    403,
                    "Forbidden",
                    json!({
                        "ok": false,
                        "code": "WRONG_PASSWORD",
                        "error": "访问密码错误"
                    }),
                )
                .await?;
                return Ok(());
            }
            HostAccessVerifyResult::Ok => {
                let mut sunshine_paired = false;
                if !cert_pem.trim().is_empty() {
                    if let Some(ref auth_fn) = hooks.cert_authorizer {
                        let auth_fn = Arc::clone(auth_fn);
                        let uid = unique_id.to_string();
                        let dname = device_name.to_string();
                        let pem = cert_pem.to_string();
                        sunshine_paired = tokio::task::spawn_blocking(move || auth_fn(&uid, &dname, &pem))
                            .await
                            .unwrap_or(false);
                    }
                }
                let issued = hooks.host_access.issue_client_token(client_id, device_name, cert_pem, remember);
                write_peer_json(
                    &mut stream,
                    200,
                    "OK",
                    json!({
                        "ok": true,
                        "client_token": issued,
                        "sunshine_paired": sunshine_paired,
                        "same_account_auto_trust": same_account_auto_trust
                    }),
                )
                .await?;
                return Ok(());
            }
        }
    }

    // ALL other /peer/v1/* endpoints require an authorized client_token when secondary password is enabled
    // (or when connecting via trusted LAN pairing instead of cloud same-account mesh)!
    if !same_account_auto_trust && !client_tok_authorized {
        write_peer_json(
            &mut stream,
            403,
            "Forbidden",
            json!({
                "ok": false,
                "code": "HOST_AUTH_REQUIRED",
                "error": "需要输入此主机的访问密码后才能远程控制或访问文件/剪贴板"
            }),
        )
        .await?;
        return Ok(());
    }

    match (method.as_str(), path) {
        ("POST", "/peer/v1/remember") => {
            let promoted = hooks.host_access.promote_to_remembered(client_token);
            write_peer_json(&mut stream, 200, "OK", json!({"ok": promoted})).await?;
        }

        ("POST", "/peer/v1/revoke_self") => {
            if let Some(cert_pem) = hooks.host_access.revoke_client_token(client_token) {
                if let Some(ref rev_fn) = hooks.cert_revoker {
                    let rev_fn = Arc::clone(rev_fn);
                    let _ = tokio::task::spawn_blocking(move || rev_fn(&cert_pem)).await;
                }
            }
            write_peer_json(&mut stream, 200, "OK", json!({"ok": true})).await?;
        }

        ("GET", "/peer/v1/clipboard") => {
            let since = query
                .get("since")
                .map(|s| s.trim().to_ascii_lowercase())
                .unwrap_or_default();
            let text = tokio::task::spawn_blocking(ssh_ops::get_windows_clipboard_text)
                .await
                .ok()
                .flatten()
                .unwrap_or_default();
            if text.is_empty() || text.len() > MAX_CLIPBOARD_BYTES {
                write_peer_json(
                    &mut stream,
                    200,
                    "OK",
                    json!({
                        "ok": true,
                        "changed": false,
                        "text": "",
                        "hash": "",
                        "empty": true
                    }),
                )
                .await?;
            } else {
                let hash = clipboard_hash(&text);
                if !since.is_empty() && since == hash {
                    write_peer_json(
                        &mut stream,
                        200,
                        "OK",
                        json!({
                            "ok": true,
                            "changed": false,
                            "hash": hash,
                            "empty": false
                        }),
                    )
                    .await?;
                } else {
                    write_peer_json(
                        &mut stream,
                        200,
                        "OK",
                        json!({
                            "ok": true,
                            "changed": true,
                            "text": text,
                            "hash": hash,
                            "empty": false
                        }),
                    )
                    .await?;
                }
            }
        }

        ("POST", "/peer/v1/clipboard") => {
            let max_body = (MAX_CLIPBOARD_BYTES + 128 * 1024) as u64;
            if content_len > max_body {
                write_peer_json(
                    &mut stream,
                    413,
                    "Payload Too Large",
                    json!({"ok": false, "error": "Clipboard payload exceeds 256 KB limit"}),
                )
                .await?;
                return Ok(());
            }
            let body = read_exact_body(&mut stream, initial_body, content_len as usize).await?;
            let v: Value = serde_json::from_slice(&body).unwrap_or(json!({}));
            let Some(text) = v["text"].as_str().map(|s| s.to_string()) else {
                write_peer_json(
                    &mut stream,
                    400,
                    "Bad Request",
                    json!({"ok": false, "error": "Missing text field"}),
                )
                .await?;
                return Ok(());
            };
            if text.len() > MAX_CLIPBOARD_BYTES {
                write_peer_json(
                    &mut stream,
                    413,
                    "Payload Too Large",
                    json!({"ok": false, "error": "Clipboard text exceeds 256 KB limit"}),
                )
                .await?;
                return Ok(());
            }
            let hash = clipboard_hash(&text);
            let bytes = text.len();
            let wrote = tokio::task::spawn_blocking(move || ssh_ops::set_local_clipboard_text_checked(&text))
                .await
                .unwrap_or(false);
            if wrote {
                write_peer_json(
                    &mut stream,
                    200,
                    "OK",
                    json!({"ok": true, "hash": hash, "bytes": bytes}),
                )
                .await?;
            } else {
                write_peer_json(
                    &mut stream,
                    500,
                    "Internal Server Error",
                    json!({"ok": false, "error": "Failed to write local OS clipboard"}),
                )
                .await?;
            }
        }

        ("GET", "/peer/v1/display/status") => {
            let sd = hooks.state_dir.clone();
            let st = tokio::task::spawn_blocking(move || crate::display_privacy::current_status(&sd, true, ""))
                .await?;
            write_peer_json(&mut stream, 200, "OK", serde_json::to_value(st)?).await?;
        }

        ("POST", "/peer/v1/lock-screen") => {
            if content_len > 0 {
                let _ = read_exact_body(&mut stream, initial_body, (content_len as usize).min(16 * 1024)).await;
            }
            match tokio::task::spawn_blocking(crate::diagnostics::lock_local_screen).await {
                Ok(Ok(method)) => {
                    write_peer_json(&mut stream, 200, "OK", json!({"ok": true, "method": method})).await?;
                }
                Ok(Err(e)) => {
                    write_peer_json(
                        &mut stream,
                        500,
                        "Internal Server Error",
                        json!({"ok": false, "error": e.to_string()}),
                    )
                    .await?;
                }
                Err(e) => {
                    write_peer_json(
                        &mut stream,
                        500,
                        "Internal Server Error",
                        json!({"ok": false, "error": e.to_string()}),
                    )
                    .await?;
                }
            }
        }

        ("POST", "/peer/v1/privacy") => {
            let body = read_exact_body(&mut stream, initial_body, (content_len as usize).min(64 * 1024)).await?;
            let v: Value = serde_json::from_slice(&body).unwrap_or(json!({}));
            let Some(enabled) = v["enabled"].as_bool() else {
                write_peer_json(
                    &mut stream,
                    400,
                    "Bad Request",
                    json!({"ok": false, "message": "Missing enabled field"}),
                )
                .await?;
                return Ok(());
            };
            let sd = hooks.state_dir.clone();
            let st = tokio::task::spawn_blocking(move || crate::display_privacy::set_privacy_screen(&sd, enabled))
                .await?;
            write_peer_json(&mut stream, 200, "OK", serde_json::to_value(st)?).await?;
        }

        ("GET", "/peer/v1/display-privacy") => {
            let sd = hooks.state_dir.clone();
            let st = tokio::task::spawn_blocking(move || crate::display_privacy::current_status(&sd, true, ""))
                .await?;
            write_peer_json(&mut stream, 200, "OK", serde_json::to_value(st)?).await?;
        }

        ("POST", "/peer/v1/select-display") => {
            let body = read_exact_body(&mut stream, initial_body, (content_len as usize).min(64 * 1024)).await?;
            let v: Value = serde_json::from_slice(&body).unwrap_or(json!({}));
            let display_id = v["display_id"].as_str().unwrap_or("").trim().to_string();
            if display_id.is_empty() {
                write_peer_json(
                    &mut stream,
                    400,
                    "Bad Request",
                    json!({"ok": false, "message": "Missing display_id field"}),
                )
                .await?;
                return Ok(());
            }
            let sd = hooks.state_dir.clone();
            let st = tokio::task::spawn_blocking(move || {
                crate::display_privacy::select_physical_display(&sd, &display_id)
            })
            .await?;
            write_peer_json(&mut stream, 200, "OK", serde_json::to_value(st)?).await?;
        }

        ("POST", "/peer/v1/virtual-display") => {
            let body = read_exact_body(&mut stream, initial_body, (content_len as usize).min(64 * 1024)).await?;
            let v: Value = serde_json::from_slice(&body).unwrap_or(json!({}));
            let Some(enabled) = v["enabled"].as_bool() else {
                write_peer_json(
                    &mut stream,
                    400,
                    "Bad Request",
                    json!({"ok": false, "message": "Missing enabled field"}),
                )
                .await?;
                return Ok(());
            };
            let req = crate::display_privacy::VirtualDisplayRequest {
                enabled,
                mode: v["mode"].as_str().unwrap_or("isolated").to_string(),
                placement: v["placement"].as_str().unwrap_or("right").to_string(),
                width: v["width"].as_u64().unwrap_or(1920) as u32,
                height: v["height"].as_u64().unwrap_or(1200) as u32,
                fps: v["fps"].as_u64().unwrap_or(60) as u32,
                hidpi: v["hidpi"].as_bool().unwrap_or(true),
            };
            let sd = hooks.state_dir.clone();
            let st = tokio::task::spawn_blocking(move || crate::display_privacy::set_virtual_display(&sd, req))
                .await?;
            write_peer_json(&mut stream, 200, "OK", serde_json::to_value(st)?).await?;
        }

        ("POST", "/peer/v1/list") => {
            let body = read_exact_body(&mut stream, initial_body, (content_len as usize).min(2 * 1024 * 1024)).await?;
            let v: Value = serde_json::from_slice(&body).unwrap_or(json!({}));
            let req_path = v["path"].as_str().unwrap_or("~").to_string();
            match tokio::task::spawn_blocking(move || ssh_ops::local_list_dir(&req_path)).await? {
                Ok((cwd, home, entries)) => {
                    write_peer_json(
                        &mut stream,
                        200,
                        "OK",
                        json!({"ok": true, "cwd": cwd, "home": home, "entries": entries}),
                    )
                    .await?;
                }
                Err(e) => {
                    write_peer_json(&mut stream, 400, "Bad Request", json!({"ok": false, "error": e.to_string()})).await?;
                }
            }
        }

        ("POST", "/peer/v1/mkdir") => {
            let body = read_exact_body(&mut stream, initial_body, (content_len as usize).min(256 * 1024)).await?;
            let v: Value = serde_json::from_slice(&body).unwrap_or(json!({}));
            let req_path = v["path"].as_str().unwrap_or("").to_string();
            let check_p = expand_local_path(&req_path);
            if is_protected_security_path(&check_p) {
                write_peer_json(
                    &mut stream,
                    403,
                    "Forbidden",
                    json!({"ok": false, "code": "PROTECTED_PATH", "error": "Access to protected security/credential path is denied"}),
                )
                .await?;
                return Ok(());
            }
            match tokio::task::spawn_blocking(move || {
                let p = expand_local_path(&req_path);
                std::fs::create_dir_all(&p)?;
                Ok::<String, anyhow::Error>(p.to_string_lossy().into_owned())
            })
            .await?
            {
                Ok(created) => {
                    write_peer_json(&mut stream, 200, "OK", json!({"ok": true, "path": created})).await?;
                }
                Err(e) => {
                    write_peer_json(&mut stream, 400, "Bad Request", json!({"ok": false, "error": e.to_string()})).await?;
                }
            }
        }

        ("POST", "/peer/v1/delete") => {
            let body = read_exact_body(&mut stream, initial_body, (content_len as usize).min(256 * 1024)).await?;
            let v: Value = serde_json::from_slice(&body).unwrap_or(json!({}));
            let req_path = v["path"].as_str().unwrap_or("").to_string();
            let check_p = expand_local_path(&req_path);
            if is_protected_security_path(&check_p) {
                write_peer_json(
                    &mut stream,
                    403,
                    "Forbidden",
                    json!({"ok": false, "code": "PROTECTED_PATH", "error": "Access to protected security/credential path is denied"}),
                )
                .await?;
                return Ok(());
            }
            match tokio::task::spawn_blocking(move || ssh_ops::local_delete(&req_path)).await? {
                Ok(_) => {
                    write_peer_json(&mut stream, 200, "OK", json!({"ok": true})).await?;
                }
                Err(e) => {
                    write_peer_json(&mut stream, 400, "Bad Request", json!({"ok": false, "error": e.to_string()})).await?;
                }
            }
        }

        ("POST", "/peer/v1/stat") => {
            let body = read_exact_body(&mut stream, initial_body, (content_len as usize).min(256 * 1024)).await?;
            let v: Value = serde_json::from_slice(&body).unwrap_or(json!({}));
            let req_path = v["path"].as_str().unwrap_or("").to_string();
            let p = expand_local_path(&req_path);
            if is_protected_security_path(&p) {
                write_peer_json(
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
                write_peer_json(
                    &mut stream,
                    200,
                    "OK",
                    json!({"ok": true, "exists": true, "is_dir": is_dir, "size": size}),
                )
                .await?;
            } else {
                write_peer_json(
                    &mut stream,
                    200,
                    "OK",
                    json!({"ok": true, "exists": false, "is_dir": false, "size": 0}),
                )
                .await?;
            }
        }

        ("POST", "/peer/v1/upload") => {
            let dir_raw = query.get("dir").cloned().unwrap_or_else(|| "~".into());
            let name_raw = query.get("name").cloned().unwrap_or_default().trim().to_string();
            let policy = FileConflictPolicy::from_str_lossy(
                query.get("conflict").map(|s| s.as_str()).unwrap_or("overwrite"),
            );
            if name_raw.is_empty() || name_raw.contains('/') || name_raw.contains('\\') {
                write_peer_json(&mut stream, 400, "Bad Request", json!({"ok": false, "error": "Invalid upload filename"})).await?;
                return Ok(());
            }
            let dir_path = expand_local_path(&dir_raw);
            if is_protected_security_path(&dir_path) || is_protected_security_path(&dir_path.join(&name_raw)) {
                write_peer_json(
                    &mut stream,
                    403,
                    "Forbidden",
                    json!({"ok": false, "code": "PROTECTED_PATH", "error": "Access to protected security/credential path is denied"}),
                )
                .await?;
                return Ok(());
            }
            let _ = std::fs::create_dir_all(&dir_path);

            let mut existing = HashSet::new();
            if let Ok(rd) = std::fs::read_dir(&dir_path) {
                for ent in rd.flatten() {
                    existing.insert(ent.file_name().to_string_lossy().into_owned());
                }
            }
            let mut final_name = name_raw.clone();
            if existing.iter().any(|e| e.eq_ignore_ascii_case(&name_raw)) {
                match policy {
                    FileConflictPolicy::Skip => {
                        let full = dir_path.join(&name_raw).to_string_lossy().into_owned();
                        write_peer_json(
                            &mut stream,
                            200,
                            "OK",
                            json!({"ok": true, "path": full, "bytes": 0, "skipped": true}),
                        )
                        .await?;
                        return Ok(());
                    }
                    FileConflictPolicy::Rename => {
                        final_name = make_non_colliding_name(&name_raw, false, &existing);
                    }
                    FileConflictPolicy::Overwrite => {}
                }
            }

            let final_path = dir_path.join(&final_name);
            let part_path = dir_path.join(format!(".nodedeck-part-{}", rand::random::<u32>()));
            let mut file = match std::fs::File::create(&part_path) {
                Ok(f) => f,
                Err(e) => {
                    write_peer_json(&mut stream, 500, "Internal Server Error", json!({"ok": false, "error": e.to_string()})).await?;
                    return Ok(());
                }
            };

            let mut written: u64 = 0;
            let mut failed = false;
            if !initial_body.is_empty() {
                let take = (initial_body.len() as u64).min(content_len) as usize;
                if take > 0 {
                    if file.write_all(&initial_body[..take]).is_err() {
                        failed = true;
                    } else {
                        written += take as u64;
                    }
                }
            }
            let mut io_buf = vec![0u8; 64 * 1024];
            while !failed && written < content_len {
                let to_read = ((content_len - written) as usize).min(io_buf.len());
                match stream.read(&mut io_buf[..to_read]).await {
                    Ok(0) | Err(_) => {
                        failed = true;
                        break;
                    }
                    Ok(n) => {
                        if file.write_all(&io_buf[..n]).is_err() {
                            failed = true;
                            break;
                        }
                        written += n as u64;
                    }
                }
            }
            drop(file);

            if failed || written != content_len {
                let _ = std::fs::remove_file(&part_path);
                write_peer_json(&mut stream, 400, "Bad Request", json!({"ok": false, "error": "Incomplete upload stream"})).await?;
                return Ok(());
            }

            if final_path.exists() {
                let _ = std::fs::remove_file(&final_path);
            }
            if let Err(e) = std::fs::rename(&part_path, &final_path) {
                let _ = std::fs::remove_file(&part_path);
                write_peer_json(&mut stream, 500, "Internal Server Error", json!({"ok": false, "error": e.to_string()})).await?;
                return Ok(());
            }

            write_peer_json(
                &mut stream,
                200,
                "OK",
                json!({
                    "ok": true,
                    "path": final_path.to_string_lossy(),
                    "bytes": written,
                    "skipped": false
                }),
            )
            .await?;
        }

        ("GET", "/peer/v1/download") => {
            let req_path = query.get("path").cloned().unwrap_or_default();
            let p = expand_local_path(&req_path);
            if is_protected_security_path(&p) {
                write_peer_json(
                    &mut stream,
                    403,
                    "Forbidden",
                    json!({"ok": false, "code": "PROTECTED_PATH", "error": "Access to protected security/credential path is denied"}),
                )
                .await?;
                return Ok(());
            }
            let meta = match std::fs::metadata(&p) {
                Ok(m) if !m.is_dir() => m,
                _ => {
                    write_peer_json(&mut stream, 404, "Not Found", json!({"ok": false, "error": "File not found"})).await?;
                    return Ok(());
                }
            };
            let file_size = meta.len();
            let mut file = match std::fs::File::open(&p) {
                Ok(f) => f,
                Err(e) => {
                    write_peer_json(&mut stream, 500, "Internal Server Error", json!({"ok": false, "error": e.to_string()})).await?;
                    return Ok(());
                }
            };
            let hdr = format!(
                "HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\nContent-Length: {file_size}\r\nConnection: close\r\n\r\n"
            );
            stream.write_all(hdr.as_bytes()).await?;
            let mut buf = vec![0u8; 64 * 1024];
            loop {
                let n = file.read(&mut buf)?;
                if n == 0 {
                    break;
                }
                if stream.write_all(&buf[..n]).await.is_err() {
                    break;
                }
            }
            let _ = stream.flush().await;
        }

        ("GET", "/peer/v1/pty/list") => {
            let sessions = hooks.pty.list_sessions();
            write_peer_json(
                &mut stream,
                200,
                "OK",
                json!({"ok": true, "sessions": sessions}),
            )
            .await?;
        }

        ("POST", "/peer/v1/pty/open") => {
            let body = read_exact_body(&mut stream, initial_body, (content_len as usize).min(64 * 1024)).await?;
            let v: Value = serde_json::from_slice(&body).unwrap_or(json!({}));
            let sid = v["session_id"].as_str().map(|s| s.to_string());
            let cols = v["cols"].as_u64().map(|n| n as u16);
            let rows = v["rows"].as_u64().map(|n| n as u16);
            let cwd = v["cwd"].as_str().map(|s| s.to_string());
            let pty = Arc::clone(&hooks.pty);
            match tokio::task::spawn_blocking(move || {
                pty.open_or_attach(sid.as_deref(), cols, rows, cwd.as_deref())
            })
            .await?
            {
                Ok(res) => {
                    write_peer_json(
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
                    write_peer_json(&mut stream, 400, "Bad Request", json!({"ok": false, "error": e.to_string()})).await?;
                }
            }
        }

        ("POST", "/peer/v1/pty/input") => {
            let body = read_exact_body(&mut stream, initial_body, (content_len as usize).min(512 * 1024)).await?;
            let v: Value = serde_json::from_slice(&body).unwrap_or(json!({}));
            let sid = v["session_id"].as_str().unwrap_or("").to_string();
            let data_b64 = v["data_b64"].as_str().unwrap_or("").to_string();
            let pty = Arc::clone(&hooks.pty);
            match tokio::task::spawn_blocking(move || pty.write_input_b64(&sid, &data_b64)).await? {
                Ok(written) => {
                    write_peer_json(&mut stream, 200, "OK", json!({"ok": true, "written": written})).await?;
                }
                Err(e) => {
                    write_peer_json(&mut stream, 400, "Bad Request", json!({"ok": false, "error": e.to_string()})).await?;
                }
            }
        }

        ("GET", "/peer/v1/pty/poll") => {
            let sid = query.get("session_id").cloned().unwrap_or_default();
            let cursor: u64 = query
                .get("cursor")
                .and_then(|s| s.parse().ok())
                .unwrap_or(0);
            let timeout_ms: u64 = query
                .get("timeout_ms")
                .and_then(|s| s.parse().ok())
                .unwrap_or(crate::pty_terminal::DEFAULT_POLL_TIMEOUT_MS);
            match hooks.pty.poll(&sid, cursor, timeout_ms).await {
                Ok(res) => {
                    write_peer_json(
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
                    write_peer_json(&mut stream, 404, "Not Found", json!({"ok": false, "error": e.to_string()})).await?;
                }
            }
        }

        ("POST", "/peer/v1/pty/resize") => {
            let body = read_exact_body(&mut stream, initial_body, (content_len as usize).min(16 * 1024)).await?;
            let v: Value = serde_json::from_slice(&body).unwrap_or(json!({}));
            let sid = v["session_id"].as_str().unwrap_or("");
            let cols = v["cols"].as_u64().unwrap_or(80) as u16;
            let rows = v["rows"].as_u64().unwrap_or(24) as u16;
            match hooks.pty.resize(sid, cols, rows) {
                Ok((c, r)) => {
                    write_peer_json(
                        &mut stream,
                        200,
                        "OK",
                        json!({"ok": true, "session_id": sid, "cols": c, "rows": r}),
                    )
                    .await?;
                }
                Err(e) => {
                    write_peer_json(&mut stream, 400, "Bad Request", json!({"ok": false, "error": e.to_string()})).await?;
                }
            }
        }

        ("POST", "/peer/v1/pty/close") => {
            let body = read_exact_body(&mut stream, initial_body, (content_len as usize).min(16 * 1024)).await?;
            let v: Value = serde_json::from_slice(&body).unwrap_or(json!({}));
            let sid = v["session_id"].as_str().unwrap_or("").to_string();
            let pty = Arc::clone(&hooks.pty);
            let closed = tokio::task::spawn_blocking(move || pty.close(&sid)).await?;
            write_peer_json(&mut stream, 200, "OK", json!({"ok": true, "closed": closed})).await?;
        }

        // ---- Remote Desktop Microphone Passthrough (Host Receiver Side) ----
        ("POST", "/peer/v1/mic/state") => {
            let body = read_exact_body(&mut stream, initial_body, (content_len as usize).min(16 * 1024)).await?;
            let v: Value = serde_json::from_slice(&body).unwrap_or(json!({}));
            let Some(enabled) = v["enabled"].as_bool() else {
                write_peer_json(
                    &mut stream,
                    400,
                    "Bad Request",
                    json!({"ok": false, "error": "Missing enabled field"}),
                )
                .await?;
                return Ok(());
            };
            let sample_rate = v["sample_rate"]
                .as_u64()
                .unwrap_or(crate::remote_mic::DEFAULT_MIC_SAMPLE_RATE as u64) as u32;
            let channels = v["channels"]
                .as_u64()
                .unwrap_or(crate::remote_mic::DEFAULT_MIC_CHANNELS as u64) as u16;
            let st = hooks
                .remote_mic
                .set_receiver_state(enabled, sample_rate, channels);
            write_peer_json(
                &mut stream,
                200,
                "OK",
                json!({
                    "ok": true,
                    "active": st.active,
                    "sample_rate": st.sample_rate,
                    "channels": st.channels,
                    "packets_rx": st.packets_rx,
                    "bytes_rx": st.bytes_rx,
                    "level": st.level,
                    "sink_name": st.sink_name,
                }),
            )
            .await?;
        }

        ("POST", "/peer/v1/mic/push") => {
            let max_body = (crate::remote_mic::MAX_PCM_B64_LEN + 4096) as u64;
            if content_len > max_body {
                write_peer_json(
                    &mut stream,
                    413,
                    "Payload Too Large",
                    json!({"ok": false, "error": "PCM frame exceeds maximum size"}),
                )
                .await?;
                return Ok(());
            }
            let body = read_exact_body(&mut stream, initial_body, content_len as usize).await?;
            let v: Value = serde_json::from_slice(&body).unwrap_or(json!({}));
            let Some(pcm_b64) = v["pcm_b64"].as_str() else {
                write_peer_json(
                    &mut stream,
                    400,
                    "Bad Request",
                    json!({"ok": false, "error": "Missing pcm_b64 field"}),
                )
                .await?;
                return Ok(());
            };
            let seq = v["seq"].as_u64().unwrap_or(0);
            let sample_rate = v["sample_rate"].as_u64().map(|x| x as u32);
            match hooks.remote_mic.push_receiver_frame(seq, pcm_b64, sample_rate) {
                Ok(res) => {
                    write_peer_json(
                        &mut stream,
                        200,
                        "OK",
                        json!({
                            "ok": true,
                            "packets_rx": res.packets_rx,
                            "bytes_rx": res.bytes_rx,
                            "level": res.level,
                            "buffered_samples": res.buffered_samples,
                        }),
                    )
                    .await?;
                }
                Err(e) => {
                    let msg = e.to_string();
                    let (code, reason) = if msg.contains("not active") {
                        (409, "Conflict")
                    } else {
                        (400, "Bad Request")
                    };
                    write_peer_json(&mut stream, code, reason, json!({"ok": false, "error": msg})).await?;
                }
            }
        }

        ("GET", "/peer/v1/mic/status") => {
            let st = hooks.remote_mic.receiver_status();
            write_peer_json(
                &mut stream,
                200,
                "OK",
                json!({
                    "ok": true,
                    "active": st.active,
                    "packets_rx": st.packets_rx,
                    "bytes_rx": st.bytes_rx,
                    "level": st.level,
                    "sample_rate": st.sample_rate,
                    "channels": st.channels,
                    "buffered_samples": st.buffered_samples,
                    "max_buffer_samples": st.max_buffer_samples,
                    "sink_name": st.sink_name,
                }),
            )
            .await?;
        }

        ("GET", "/peer/v1/update/status") => {
            let local_snap = hooks.updater.snapshot();
            let daemon_snap = nodedeck_core::updater::read_remote_update_status(&hooks.state_dir);
            let upd = match daemon_snap {
                Some(ds)
                    if matches!(
                        ds.state.as_str(),
                        "downloading" | "verifying" | "installing" | "error" | "ready_to_install"
                    ) || !matches!(
                        local_snap.state.as_str(),
                        "downloading" | "verifying" | "installing"
                    ) =>
                {
                    ds
                }
                _ => local_snap,
            };
            write_peer_json(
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
            match hooks.updater.check_latest(true).await {
                Ok(upd) => {
                    write_peer_json(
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
                    write_peer_json(
                        &mut stream,
                        502,
                        "Bad Gateway",
                        json!({
                            "ok": false,
                            "error": e.to_string(),
                            "update": hooks.updater.snapshot(),
                        }),
                    )
                    .await?;
                }
            }
        }

        ("POST", "/peer/v1/update/install") => {
            let mut snap = hooks.updater.snapshot();
            if !matches!(snap.state.as_str(), "downloading" | "verifying" | "installing")
                && (!snap.has_update || snap.download_url.is_empty())
            {
                match hooks.updater.check_latest(true).await {
                    Ok(checked) => snap = checked,
                    Err(e) => {
                        write_peer_json(
                            &mut stream,
                            502,
                            "Bad Gateway",
                            json!({
                                "ok": false,
                                "error": e.to_string(),
                                "update": hooks.updater.snapshot(),
                            }),
                        )
                        .await?;
                        return Ok(());
                    }
                }
            }
            if !snap.has_update || snap.download_url.is_empty() {
                write_peer_json(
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
                return Ok(());
            }

            let is_priv = nodedeck_core::updater::is_privileged_updater_process();
            let delegate_to_daemon = !is_priv && (cfg!(target_os = "windows") || cfg!(target_os = "linux"));
            if delegate_to_daemon {
                if let Err(e) = nodedeck_core::updater::write_remote_update_trigger(&hooks.state_dir) {
                    write_peer_json(
                        &mut stream,
                        500,
                        "Internal Server Error",
                        json!({ "ok": false, "error": e.to_string(), "update": snap }),
                    )
                    .await?;
                    return Ok(());
                }
                let mut seeded = snap.clone();
                seeded.state = "downloading".to_string();
                seeded.bytes_received = 0;
                seeded.message = "已交由后台更新服务静默下载并安装…".to_string();
                let _ = nodedeck_core::updater::write_remote_update_status(&hooks.state_dir, &seeded);

                #[cfg(target_os = "windows")]
                {
                    // Spawn a tiny detached Session-1 relaunch helper so the desktop GUI + Sunshine
                    // come right back silently after the SYSTEM daemon finishes `msiexec /qn`.
                    use std::os::windows::process::CommandExt;
                    const CREATE_NO_WINDOW: u32 = 0x0800_0000;
                    const DETACHED_PROCESS: u32 = 0x0000_0008;
                    let script = r#"
$ErrorActionPreference = 'SilentlyContinue'
Start-Sleep -Seconds 6
for ($i = 0; $i -lt 90; $i++) {
  if (-not (Get-Process -Name msiexec -ErrorAction SilentlyContinue)) { break }
  Start-Sleep -Seconds 2
}
$exe = "$env:ProgramFiles\NodeDeck\NodeDeck.exe"
if ((Test-Path $exe) -and -not (Get-Process -Name NodeDeck -ErrorAction SilentlyContinue)) {
  Start-Process -FilePath $exe -ArgumentList '--silent'
}
"#;
                    let _ = std::process::Command::new("powershell.exe")
                        .args(["-NoProfile", "-NonInteractive", "-WindowStyle", "Hidden", "-Command", script])
                        .creation_flags(CREATE_NO_WINDOW | DETACHED_PROCESS)
                        .stdin(std::process::Stdio::null())
                        .stdout(std::process::Stdio::null())
                        .stderr(std::process::Stdio::null())
                        .spawn();
                }

                write_peer_json(
                    &mut stream,
                    200,
                    "OK",
                    json!({
                        "ok": true,
                        "started": true,
                        "already_up_to_date": false,
                        "delegated_to_daemon": true,
                        "update": seeded,
                    }),
                )
                .await?;
            } else {
                let quit_cb = hooks.quit_trigger.clone();
                match hooks
                    .updater
                    .start_download_and_install_with_mode(
                        nodedeck_core::updater::UpdateInstallMode::Unattended,
                        move || {
                            if let Some(ref f) = quit_cb {
                                f();
                            }
                        },
                    )
                    .await
                {
                    Ok(()) => {
                        write_peer_json(
                            &mut stream,
                            200,
                            "OK",
                            json!({
                                "ok": true,
                                "started": true,
                                "already_up_to_date": false,
                                "delegated_to_daemon": false,
                                "update": hooks.updater.snapshot(),
                            }),
                        )
                        .await?;
                    }
                    Err(e) => {
                        write_peer_json(
                            &mut stream,
                            500,
                            "Internal Server Error",
                            json!({
                                "ok": false,
                                "error": e.to_string(),
                                "update": hooks.updater.snapshot(),
                            }),
                        )
                        .await?;
                    }
                }
            }
        }

        ("POST", "/peer/v1/update/cancel") => {
            hooks.updater.cancel_download();
            write_peer_json(
                &mut stream,
                200,
                "OK",
                json!({
                    "ok": true,
                    "update": hooks.updater.snapshot(),
                }),
            )
            .await?;
        }

        _ => {
            write_peer_json(&mut stream, 404, "Not Found", json!({"ok": false, "error": "Unknown endpoint"})).await?;
        }
    }

    Ok(())
}

// =============================================================================
// 2. Peer File Agent Async Client (Zero-SSH Fast Path)
// =============================================================================

async fn connect_peer(host: &str, port: u16, timeout_ms: u64) -> Result<TcpStream> {
    let addr = format!("{host}:{port}");
    let stream = tokio::time::timeout(Duration::from_millis(timeout_ms), TcpStream::connect(&addr))
        .await
        .map_err(|_| anyhow::anyhow!("Peer File Agent connection timed out ({addr})"))??;
    let _ = stream.set_nodelay(true);
    Ok(stream)
}

async fn read_http_response_headers(stream: &mut TcpStream) -> Result<(u16, Option<u64>, Vec<u8>)> {
    let mut buf = Vec::with_capacity(4096);
    let mut tmp = [0u8; 4096];
    let end = loop {
        let n = stream.read(&mut tmp).await?;
        if n == 0 {
            bail!("Connection closed before HTTP response headers");
        }
        buf.extend_from_slice(&tmp[..n]);
        if let Some(pos) = find_header_end(&buf) {
            break pos;
        }
        if buf.len() > 64 * 1024 {
            bail!("HTTP response header too large");
        }
    };
    let header_str = String::from_utf8_lossy(&buf[..end - 4]);
    let mut lines = header_str.split("\r\n");
    let status_line = lines.next().unwrap_or("");
    let status: u16 = status_line
        .split_whitespace()
        .nth(1)
        .and_then(|s| s.parse().ok())
        .unwrap_or(0);
    let mut cl: Option<u64> = None;
    for line in lines {
        if let Some((k, v)) = line.split_once(':') {
            if k.trim().eq_ignore_ascii_case("content-length") {
                cl = v.trim().parse().ok();
            }
        }
    }
    Ok((status, cl, buf[end..].to_vec()))
}

#[derive(Debug, Clone, Default)]
pub struct PeerPingStatus {
    pub reachable: bool,
    pub auth_required: bool,
    pub authorized: bool,
    pub app_version: String,
    pub remote_update_supported: bool,
}

#[derive(Debug, Clone, Default, Serialize)]
pub struct PeerAuthorizeResult {
    pub ok: bool,
    pub client_token: String,
    pub sunshine_paired: bool,
    pub code: String,
    pub error: String,
}

#[allow(clippy::too_many_arguments)]
async fn peer_json_request_raw_impl(
    host: &str,
    port: u16,
    auth_token: &str,
    client_token: &str,
    allow_unauth: bool,
    method: &str,
    path: &str,
    body: Option<Value>,
    timeout_ms: u64,
) -> Result<(u16, Value)> {
    if host.trim().is_empty() || (!allow_unauth && auth_token.is_empty() && client_token.is_empty()) {
        bail!("Peer File Agent unavailable (missing host or auth token)");
    }
    let mut stream = connect_peer(host, port, timeout_ms).await?;
    let body_bytes = match body {
        Some(v) => serde_json::to_vec(&v)?,
        None => Vec::new(),
    };
    let mut req = format!(
        "{method} {path} HTTP/1.1\r\nHost: {host}:{port}\r\nConnection: close\r\n"
    );
    if !auth_token.is_empty() {
        req.push_str(&format!("X-NodeDeck-Mesh-Auth: {auth_token}\r\n"));
    }
    if !client_token.is_empty() {
        req.push_str(&format!("X-NodeDeck-Client-Token: {client_token}\r\n"));
    }
    if !body_bytes.is_empty() {
        req.push_str(&format!(
            "Content-Type: application/json\r\nContent-Length: {}\r\n",
            body_bytes.len()
        ));
    }
    req.push_str("\r\n");
    stream.write_all(req.as_bytes()).await?;
    if !body_bytes.is_empty() {
        stream.write_all(&body_bytes).await?;
    }
    stream.flush().await?;

    let read_timeout = Duration::from_millis(timeout_ms.max(3000));
    let (status, cl, mut out) = tokio::time::timeout(
        read_timeout,
        read_http_response_headers(&mut stream),
    )
    .await
    .map_err(|_| anyhow::anyhow!("Peer File Agent response timed out"))??;

    let mut tmp = [0u8; 16384];
    tokio::time::timeout(read_timeout, async {
        loop {
            if let Some(expected) = cl {
                if out.len() as u64 >= expected {
                    break;
                }
            }
            let n = stream.read(&mut tmp).await?;
            if n == 0 {
                break;
            }
            out.extend_from_slice(&tmp[..n]);
        }
        Ok::<(), std::io::Error>(())
    })
    .await
    .map_err(|_| anyhow::anyhow!("Peer File Agent response body timed out"))??;

    let val: Value = serde_json::from_slice(&out).unwrap_or_else(|_| json!({"ok": false}));
    Ok((status, val))
}

#[allow(clippy::too_many_arguments)]
async fn peer_json_request_raw(
    host: &str,
    port: u16,
    auth_token: &str,
    client_token: &str,
    method: &str,
    path: &str,
    body: Option<Value>,
    timeout_ms: u64,
) -> Result<(u16, Value)> {
    peer_json_request_raw_impl(
        host,
        port,
        auth_token,
        client_token,
        false,
        method,
        path,
        body,
        timeout_ms,
    )
    .await
}

#[allow(clippy::too_many_arguments)]
async fn peer_json_request(
    host: &str,
    port: u16,
    auth_token: &str,
    client_token: &str,
    method: &str,
    path: &str,
    body: Option<Value>,
    timeout_ms: u64,
) -> Result<Value> {
    let (status, val) =
        peer_json_request_raw(host, port, auth_token, client_token, method, path, body, timeout_ms).await?;
    if status < 200 || status >= 300 || val["ok"].as_bool() == Some(false) {
        let code = val["code"].as_str().unwrap_or("");
        let err = val["error"]
            .as_str()
            .filter(|s| !s.trim().is_empty())
            .or_else(|| val["message"].as_str().filter(|s| !s.trim().is_empty()))
            .unwrap_or("Peer File Agent request failed");
        if code == "MACOS_PERMISSION_DENIED" || code == "PROTECTED_PATH" {
            bail!("[{code}] {err}");
        }
        if (200..300).contains(&status) {
            bail!("{err}");
        }
        bail!("{err} (HTTP {status})");
    }
    Ok(val)
}

pub async fn peer_ping_status_on_port(
    host: &str,
    port: u16,
    auth_token: &str,
    client_token: &str,
) -> PeerPingStatus {
    if host.trim().is_empty() || (auth_token.is_empty() && client_token.is_empty()) {
        return PeerPingStatus::default();
    }
    match peer_json_request(host, port, auth_token, client_token, "GET", "/peer/v1/ping", None, 1000).await {
        Ok(v) => {
            let raw_ver = v["app_version"].as_str().unwrap_or("").trim();
            PeerPingStatus {
                reachable: true,
                auth_required: v["auth_required"].as_bool().unwrap_or(false),
                authorized: v["authorized"].as_bool().unwrap_or(false),
                app_version: if !raw_ver.is_empty() {
                    raw_ver.to_string()
                } else {
                    "<4.0.17".to_string()
                },
                remote_update_supported: v["remote_update_supported"].as_bool().unwrap_or(false),
            }
        }
        Err(_) => PeerPingStatus::default(),
    }
}

pub async fn peer_get_metrics_with_client_on_port(
    host: &str,
    port: u16,
    auth_token: &str,
    client_token: &str,
) -> Result<crate::ssh_ops::FullHostMetrics> {
    let v = peer_json_request(host, port, auth_token, client_token, "GET", "/peer/v1/metrics", None, 2500).await?;
    let os_raw = v["os"].as_str().unwrap_or("");
    let os_ver = v["os_version"].as_str().unwrap_or("");
    let os_name = if !os_ver.trim().is_empty() {
        os_ver.trim().to_string()
    } else if !os_raw.trim().is_empty() {
        os_raw.trim().to_string()
    } else {
        "Unknown".to_string()
    };
    let disk_total_gb = v["disk_total_gb"].as_f64().unwrap_or(0.0).max(0.0);
    let disk_free_gb = v["disk_free_gb"].as_f64().unwrap_or(0.0).max(0.0);
    let disk_used_gb = (disk_total_gb - disk_free_gb).max(0.0);
    let gpus = v["gpus"]
        .as_array()
        .map(|arr| {
            arr.iter()
                .enumerate()
                .map(|(i, g)| {
                    let name = g["name"].as_str().unwrap_or("GPU").to_string();
                    let low = name.to_ascii_lowercase();
                    let vendor = if low.contains("nvidia") || low.contains("geforce") || low.contains("rtx") || low.contains("quadro") {
                        "NVIDIA"
                    } else if low.contains("amd") || low.contains("radeon") {
                        "AMD"
                    } else if low.contains("apple") {
                        "Apple"
                    } else if low.contains("intel") {
                        "Intel"
                    } else {
                        "GPU"
                    }
                    .to_string();
                    crate::ssh_ops::GpuTelemetry {
                        index: g["index"].as_i64().unwrap_or(i as i64) as i32,
                        vendor,
                        name,
                        utilization_pct: g["util_percent"].as_f64().unwrap_or(0.0),
                        memory_used_mb: g["mem_used_mb"].as_f64().unwrap_or(0.0),
                        memory_total_mb: g["mem_total_mb"].as_f64().unwrap_or(0.0),
                        temperature_c: g["temp_c"].as_f64(),
                        power_watts: g["power_watts"].as_f64(),
                        state: "active".to_string(),
                    }
                })
                .collect()
        })
        .unwrap_or_default();

    Ok(crate::ssh_ops::FullHostMetrics {
        os_name,
        kernel: v["kernel"].as_str().unwrap_or("").to_string(),
        arch: v["arch"].as_str().unwrap_or("").to_string(),
        uptime_text: v["uptime"].as_str().unwrap_or("").to_string(),
        cpu_model: v["cpu_model"].as_str().unwrap_or("").to_string(),
        cpu_cores: v["cpu_cores"].as_i64().unwrap_or(0) as i32,
        cpu_pct: v["cpu_percent"].as_f64().unwrap_or(0.0),
        load_1m: v["load_1m"].as_f64().unwrap_or(0.0),
        load_5m: v["load_5m"].as_f64().unwrap_or(0.0),
        load_15m: v["load_15m"].as_f64().unwrap_or(0.0),
        mem_used_mb: v["mem_used_mb"].as_f64().unwrap_or(0.0),
        mem_total_mb: v["mem_total_mb"].as_f64().unwrap_or(0.0),
        swap_used_mb: 0.0,
        swap_total_mb: 0.0,
        disk_used_gb,
        disk_total_gb,
        disk_pct: v["disk_used_pct"].as_f64().unwrap_or(0.0),
        gpus,
        slurm_nodes: Vec::new(),
        top_processes: Vec::new(),
        sunshine_running: false,
        sunshine_port: 0,
    })
}

pub async fn peer_get_metrics_on_port(
    host: &str,
    port: u16,
    auth_token: &str,
) -> Result<crate::ssh_ops::FullHostMetrics> {
    peer_get_metrics_with_client_on_port(host, port, auth_token, "").await
}

pub async fn peer_get_metrics(host: &str, auth_token: &str) -> Result<crate::ssh_ops::FullHostMetrics> {
    peer_get_metrics_on_port(host, PEER_FILE_AGENT_PORT, auth_token).await
}

pub async fn peer_get_metrics_with_client(
    host: &str,
    auth_token: &str,
    client_token: &str,
) -> Result<crate::ssh_ops::FullHostMetrics> {
    peer_get_metrics_with_client_on_port(host, PEER_FILE_AGENT_PORT, auth_token, client_token).await
}

pub async fn peer_ping_status(host: &str, auth_token: &str, client_token: &str) -> PeerPingStatus {
    peer_ping_status_on_port(host, PEER_FILE_AGENT_PORT, auth_token, client_token).await
}

pub async fn peer_ping(host: &str, auth_token: &str, client_token: &str) -> bool {
    let st = peer_ping_status(host, auth_token, client_token).await;
    st.reachable && (!st.auth_required || st.authorized)
}

#[allow(clippy::too_many_arguments)]
pub async fn peer_authorize_on_port(
    host: &str,
    port: u16,
    auth_token: &str,
    password: &str,
    client_id: &str,
    device_name: &str,
    unique_id: &str,
    cert_pem: &str,
    remember: bool,
) -> PeerAuthorizeResult {
    match peer_json_request_raw(
        host,
        port,
        auth_token,
        "",
        "POST",
        "/peer/v1/authorize",
        Some(json!({
            "password": password,
            "client_id": client_id,
            "device_name": device_name,
            "unique_id": unique_id,
            "cert_pem": cert_pem,
            "remember": remember,
        })),
        12000,
    )
    .await
    {
        Ok((status, v)) => {
            let ok = (200..300).contains(&status) && v["ok"].as_bool() == Some(true);
            PeerAuthorizeResult {
                ok,
                client_token: v["client_token"].as_str().unwrap_or("").to_string(),
                sunshine_paired: v["sunshine_paired"].as_bool().unwrap_or(false),
                code: v["code"].as_str().unwrap_or("").to_string(),
                error: v["error"]
                    .as_str()
                    .map(|s| s.to_string())
                    .unwrap_or_else(|| if ok { String::new() } else { format!("HTTP {status}") }),
            }
        }
        Err(e) => PeerAuthorizeResult {
            ok: false,
            code: "UNREACHABLE".into(),
            error: format!("无法连接远端主机验证服务: {e}"),
            ..Default::default()
        },
    }
}

#[allow(clippy::too_many_arguments)]
pub async fn peer_authorize(
    host: &str,
    auth_token: &str,
    password: &str,
    client_id: &str,
    device_name: &str,
    unique_id: &str,
    cert_pem: &str,
    remember: bool,
) -> PeerAuthorizeResult {
    peer_authorize_on_port(
        host,
        PEER_FILE_AGENT_PORT,
        auth_token,
        password,
        client_id,
        device_name,
        unique_id,
        cert_pem,
        remember,
    )
    .await
}

pub async fn peer_remember_session_on_port(host: &str, port: u16, auth_token: &str, client_token: &str) -> bool {
    peer_json_request(
        host,
        port,
        auth_token,
        client_token,
        "POST",
        "/peer/v1/remember",
        Some(json!({})),
        2500,
    )
    .await
    .is_ok()
}

pub async fn peer_remember_session(host: &str, auth_token: &str, client_token: &str) -> bool {
    peer_remember_session_on_port(host, PEER_FILE_AGENT_PORT, auth_token, client_token).await
}

pub async fn peer_revoke_self_on_port(host: &str, port: u16, auth_token: &str, client_token: &str) -> bool {
    peer_json_request(
        host,
        port,
        auth_token,
        client_token,
        "POST",
        "/peer/v1/revoke_self",
        Some(json!({})),
        2500,
    )
    .await
    .is_ok()
}

pub async fn peer_revoke_self(host: &str, auth_token: &str, client_token: &str) -> bool {
    peer_revoke_self_on_port(host, PEER_FILE_AGENT_PORT, auth_token, client_token).await
}

pub async fn peer_get_clipboard_on_port(
    host: &str,
    port: u16,
    auth_token: &str,
    client_token: &str,
    since_hash: Option<&str>,
) -> Result<PeerClipboardSnapshot> {
    let path = match since_hash.filter(|s| !s.is_empty()) {
        Some(h) => format!("/peer/v1/clipboard?since={h}"),
        None => "/peer/v1/clipboard".to_string(),
    };
    let v = peer_json_request(host, port, auth_token, client_token, "GET", &path, None, 1200).await?;
    Ok(PeerClipboardSnapshot {
        changed: v["changed"].as_bool().unwrap_or(false),
        text: v["text"].as_str().map(|s| s.to_string()),
        hash: v["hash"].as_str().unwrap_or("").to_string(),
        empty: v["empty"].as_bool().unwrap_or(false),
    })
}

pub async fn peer_get_clipboard(
    host: &str,
    auth_token: &str,
    client_token: &str,
    since_hash: Option<&str>,
) -> Result<PeerClipboardSnapshot> {
    peer_get_clipboard_on_port(host, PEER_FILE_AGENT_PORT, auth_token, client_token, since_hash).await
}

pub async fn peer_set_clipboard_on_port(
    host: &str,
    port: u16,
    auth_token: &str,
    client_token: &str,
    text: &str,
) -> Result<String> {
    if text.len() > MAX_CLIPBOARD_BYTES {
        bail!("Clipboard text exceeds 256 KB limit");
    }
    let v = peer_json_request(
        host,
        port,
        auth_token,
        client_token,
        "POST",
        "/peer/v1/clipboard",
        Some(json!({"text": text})),
        1800,
    )
    .await?;
    Ok(v["hash"]
        .as_str()
        .map(|s| s.to_string())
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| clipboard_hash(text)))
}

pub async fn peer_set_clipboard(host: &str, auth_token: &str, client_token: &str, text: &str) -> Result<String> {
    peer_set_clipboard_on_port(host, PEER_FILE_AGENT_PORT, auth_token, client_token, text).await
}

pub async fn peer_lock_screen_on_port(
    host: &str,
    port: u16,
    auth_token: &str,
    client_token: &str,
) -> Result<String> {
    let v = peer_json_request(
        host,
        port,
        auth_token,
        client_token,
        "POST",
        "/peer/v1/lock-screen",
        Some(json!({})),
        4000,
    )
    .await?;
    Ok(v["method"]
        .as_str()
        .unwrap_or("remote_locked")
        .to_string())
}

pub async fn peer_lock_screen(host: &str, auth_token: &str, client_token: &str) -> Result<String> {
    peer_lock_screen_on_port(host, PEER_FILE_AGENT_PORT, auth_token, client_token).await
}

const REMOTE_UPDATE_UNSUPPORTED_MSG: &str = "[REMOTE_UPDATE_UNSUPPORTED] 该被控端版本过旧，暂不支持一键远程更新。请先在该设备升级一次至 v4.0.17 或更新版本，此后即可永久支持远程一键更新。";

async fn peer_update_request_on_port(
    host: &str,
    port: u16,
    auth_token: &str,
    client_token: &str,
    method: &str,
    path: &str,
    body: Option<Value>,
    timeout_ms: u64,
) -> Result<Value> {
    let (status, val) = peer_json_request_raw(
        host,
        port,
        auth_token,
        client_token,
        method,
        path,
        body,
        timeout_ms,
    )
    .await?;
    if status == 404 {
        bail!("{REMOTE_UPDATE_UNSUPPORTED_MSG}");
    }
    if !(200..300).contains(&status) || val["ok"].as_bool() == Some(false) {
        let code = val["code"].as_str().unwrap_or("");
        let err = val["error"]
            .as_str()
            .filter(|s| !s.trim().is_empty())
            .or_else(|| val["message"].as_str().filter(|s| !s.trim().is_empty()))
            .unwrap_or("Remote update request failed");
        if !code.is_empty() {
            bail!("[{code}] {err}");
        }
        bail!("{err} (HTTP {status})");
    }
    Ok(val)
}

pub async fn peer_update_status_on_port(
    host: &str,
    port: u16,
    auth_token: &str,
    client_token: &str,
) -> Result<Value> {
    peer_update_request_on_port(
        host,
        port,
        auth_token,
        client_token,
        "GET",
        "/peer/v1/update/status",
        None,
        5000,
    )
    .await
}

pub async fn peer_update_status(host: &str, auth_token: &str, client_token: &str) -> Result<Value> {
    peer_update_status_on_port(host, PEER_FILE_AGENT_PORT, auth_token, client_token).await
}

pub async fn peer_update_check_on_port(
    host: &str,
    port: u16,
    auth_token: &str,
    client_token: &str,
) -> Result<Value> {
    peer_update_request_on_port(
        host,
        port,
        auth_token,
        client_token,
        "POST",
        "/peer/v1/update/check",
        Some(json!({})),
        20000,
    )
    .await
}

pub async fn peer_update_check(host: &str, auth_token: &str, client_token: &str) -> Result<Value> {
    peer_update_check_on_port(host, PEER_FILE_AGENT_PORT, auth_token, client_token).await
}

pub async fn peer_update_install_on_port(
    host: &str,
    port: u16,
    auth_token: &str,
    client_token: &str,
) -> Result<Value> {
    peer_update_request_on_port(
        host,
        port,
        auth_token,
        client_token,
        "POST",
        "/peer/v1/update/install",
        Some(json!({})),
        25000,
    )
    .await
}

pub async fn peer_update_install(host: &str, auth_token: &str, client_token: &str) -> Result<Value> {
    peer_update_install_on_port(host, PEER_FILE_AGENT_PORT, auth_token, client_token).await
}

pub async fn peer_update_cancel_on_port(
    host: &str,
    port: u16,
    auth_token: &str,
    client_token: &str,
) -> Result<Value> {
    peer_update_request_on_port(
        host,
        port,
        auth_token,
        client_token,
        "POST",
        "/peer/v1/update/cancel",
        Some(json!({})),
        5000,
    )
    .await
}

pub async fn peer_update_cancel(host: &str, auth_token: &str, client_token: &str) -> Result<Value> {
    peer_update_cancel_on_port(host, PEER_FILE_AGENT_PORT, auth_token, client_token).await
}

pub async fn peer_set_privacy_screen(
    host: &str,
    auth_token: &str,
    client_token: &str,
    enabled: bool,
) -> Result<crate::display_privacy::DisplayPrivacyStatus> {
    let v = peer_json_request(
        host,
        PEER_FILE_AGENT_PORT,
        auth_token,
        client_token,
        "POST",
        "/peer/v1/privacy",
        Some(json!({"enabled": enabled})),
        4000,
    )
    .await?;
    Ok(serde_json::from_value(v)?)
}

pub async fn peer_get_display_privacy(
    host: &str,
    auth_token: &str,
    client_token: &str,
) -> Result<crate::display_privacy::DisplayPrivacyStatus> {
    let v = peer_json_request(
        host,
        PEER_FILE_AGENT_PORT,
        auth_token,
        client_token,
        "GET",
        "/peer/v1/display-privacy",
        None,
        2000,
    )
    .await?;
    Ok(serde_json::from_value(v)?)
}

pub async fn peer_select_display(
    host: &str,
    auth_token: &str,
    client_token: &str,
    display_id: &str,
) -> Result<crate::display_privacy::DisplayPrivacyStatus> {
    let v = peer_json_request(
        host,
        PEER_FILE_AGENT_PORT,
        auth_token,
        client_token,
        "POST",
        "/peer/v1/select-display",
        Some(json!({"display_id": display_id})),
        15000,
    )
    .await?;
    Ok(serde_json::from_value(v)?)
}

pub async fn peer_set_virtual_display(
    host: &str,
    auth_token: &str,
    client_token: &str,
    enabled: bool,
    width: u32,
    height: u32,
    fps: u32,
    mode: &str,
    placement: &str,
    hidpi: bool,
) -> Result<crate::display_privacy::DisplayPrivacyStatus> {
    let v = peer_json_request(
        host,
        PEER_FILE_AGENT_PORT,
        auth_token,
        client_token,
        "POST",
        "/peer/v1/virtual-display",
        Some(json!({
            "enabled": enabled,
            "mode": mode,
            "placement": placement,
            "width": width,
            "height": height,
            "fps": fps,
            "hidpi": hidpi
        })),
        30000,
    )
    .await?;
    Ok(serde_json::from_value(v)?)
}

pub async fn peer_list_dir(
    host: &str,
    auth_token: &str,
    client_token: &str,
    path: &str,
) -> Result<(String, Vec<SftpEntry>)> {
    let v = peer_json_request(
        host,
        PEER_FILE_AGENT_PORT,
        auth_token,
        client_token,
        "POST",
        "/peer/v1/list",
        Some(json!({"path": path})),
        3500,
    )
    .await?;
    let cwd = v["cwd"].as_str().unwrap_or(path).to_string();
    let entries: Vec<SftpEntry> = serde_json::from_value(v["entries"].clone()).unwrap_or_default();
    Ok((cwd, entries))
}

pub async fn peer_mkdir(host: &str, auth_token: &str, client_token: &str, path: &str) -> Result<()> {
    let _ = peer_json_request(
        host,
        PEER_FILE_AGENT_PORT,
        auth_token,
        client_token,
        "POST",
        "/peer/v1/mkdir",
        Some(json!({"path": path})),
        3500,
    )
    .await?;
    Ok(())
}

pub async fn peer_delete(host: &str, auth_token: &str, client_token: &str, path: &str) -> Result<()> {
    let _ = peer_json_request(
        host,
        PEER_FILE_AGENT_PORT,
        auth_token,
        client_token,
        "POST",
        "/peer/v1/delete",
        Some(json!({"path": path})),
        5000,
    )
    .await?;
    Ok(())
}

// ---- LAN 6-Digit Pairing & Zero-SSH Persistent PTY Client Helpers ----

#[allow(clippy::too_many_arguments)]
pub async fn peer_lan_pair_request(
    host: &str,
    port: u16,
    requester_device_id: &str,
    requester_name: &str,
    requester_os: &str,
    requester_cert_pem: &str,
    requester_unique_id: &str,
) -> Result<Value> {
    let (status, val) = peer_json_request_raw_impl(
        host,
        port,
        "",
        "",
        true,
        "POST",
        "/peer/v1/lan-pair/request",
        Some(json!({
            "requester_device_id": requester_device_id,
            "requester_name": requester_name,
            "requester_os": requester_os,
            "requester_cert_pem": requester_cert_pem,
            "requester_unique_id": requester_unique_id,
        })),
        5000,
    )
    .await?;
    if !(200..300).contains(&status) || val["ok"].as_bool() == Some(false) {
        let err = val["error"]
            .as_str()
            .filter(|s| !s.trim().is_empty())
            .unwrap_or("LAN pairing request failed");
        bail!("{err} (HTTP {status})");
    }
    Ok(val)
}

pub async fn peer_lan_pair_status(host: &str, port: u16, request_id: &str) -> Result<Value> {
    let path = format!(
        "/peer/v1/lan-pair/status?request_id={}",
        percent_encode_query(request_id)
    );
    let (status, val) = peer_json_request_raw_impl(
        host,
        port,
        "",
        "",
        true,
        "GET",
        &path,
        None,
        5000,
    )
    .await?;
    if !(200..300).contains(&status) || val["ok"].as_bool() == Some(false) {
        let err = val["error"]
            .as_str()
            .filter(|s| !s.trim().is_empty())
            .unwrap_or("LAN pairing status poll failed");
        bail!("{err} (HTTP {status})");
    }
    Ok(val)
}

pub async fn peer_pty_list_on_port(
    host: &str,
    port: u16,
    auth_token: &str,
    client_token: &str,
) -> Result<Value> {
    peer_json_request(host, port, auth_token, client_token, "GET", "/peer/v1/pty/list", None, 4000).await
}

pub async fn peer_pty_list(host: &str, auth_token: &str, client_token: &str) -> Result<Value> {
    peer_pty_list_on_port(host, PEER_FILE_AGENT_PORT, auth_token, client_token).await
}

#[allow(clippy::too_many_arguments)]
pub async fn peer_pty_open_on_port(
    host: &str,
    port: u16,
    auth_token: &str,
    client_token: &str,
    session_id: Option<&str>,
    cols: Option<u16>,
    rows: Option<u16>,
    cwd: Option<&str>,
) -> Result<Value> {
    let mut body = serde_json::Map::new();
    if let Some(sid) = session_id.filter(|s| !s.trim().is_empty()) {
        body.insert("session_id".into(), json!(sid));
    }
    if let Some(c) = cols {
        body.insert("cols".into(), json!(c));
    }
    if let Some(r) = rows {
        body.insert("rows".into(), json!(r));
    }
    if let Some(dir) = cwd.filter(|s| !s.trim().is_empty()) {
        body.insert("cwd".into(), json!(dir));
    }
    peer_json_request(
        host,
        port,
        auth_token,
        client_token,
        "POST",
        "/peer/v1/pty/open",
        Some(Value::Object(body)),
        5000,
    )
    .await
}

pub async fn peer_pty_open(
    host: &str,
    auth_token: &str,
    client_token: &str,
    session_id: Option<&str>,
    cols: Option<u16>,
    rows: Option<u16>,
    cwd: Option<&str>,
) -> Result<Value> {
    peer_pty_open_on_port(
        host,
        PEER_FILE_AGENT_PORT,
        auth_token,
        client_token,
        session_id,
        cols,
        rows,
        cwd,
    )
    .await
}

pub async fn peer_pty_input_on_port(
    host: &str,
    port: u16,
    auth_token: &str,
    client_token: &str,
    session_id: &str,
    data_b64: &str,
) -> Result<Value> {
    peer_json_request(
        host,
        port,
        auth_token,
        client_token,
        "POST",
        "/peer/v1/pty/input",
        Some(json!({ "session_id": session_id, "data_b64": data_b64 })),
        4000,
    )
    .await
}

pub async fn peer_pty_input(
    host: &str,
    auth_token: &str,
    client_token: &str,
    session_id: &str,
    data_b64: &str,
) -> Result<Value> {
    peer_pty_input_on_port(
        host,
        PEER_FILE_AGENT_PORT,
        auth_token,
        client_token,
        session_id,
        data_b64,
    )
    .await
}

pub async fn peer_pty_poll_on_port(
    host: &str,
    port: u16,
    auth_token: &str,
    client_token: &str,
    session_id: &str,
    cursor: u64,
) -> Result<Value> {
    let path = format!(
        "/peer/v1/pty/poll?session_id={}&cursor={cursor}",
        percent_encode_query(session_id)
    );
    peer_json_request(host, port, auth_token, client_token, "GET", &path, None, 5000).await
}

pub async fn peer_pty_poll(
    host: &str,
    auth_token: &str,
    client_token: &str,
    session_id: &str,
    cursor: u64,
) -> Result<Value> {
    peer_pty_poll_on_port(
        host,
        PEER_FILE_AGENT_PORT,
        auth_token,
        client_token,
        session_id,
        cursor,
    )
    .await
}

pub async fn peer_pty_resize_on_port(
    host: &str,
    port: u16,
    auth_token: &str,
    client_token: &str,
    session_id: &str,
    cols: u16,
    rows: u16,
) -> Result<Value> {
    peer_json_request(
        host,
        port,
        auth_token,
        client_token,
        "POST",
        "/peer/v1/pty/resize",
        Some(json!({ "session_id": session_id, "cols": cols, "rows": rows })),
        4000,
    )
    .await
}

pub async fn peer_pty_resize(
    host: &str,
    auth_token: &str,
    client_token: &str,
    session_id: &str,
    cols: u16,
    rows: u16,
) -> Result<Value> {
    peer_pty_resize_on_port(
        host,
        PEER_FILE_AGENT_PORT,
        auth_token,
        client_token,
        session_id,
        cols,
        rows,
    )
    .await
}

pub async fn peer_pty_close_on_port(
    host: &str,
    port: u16,
    auth_token: &str,
    client_token: &str,
    session_id: &str,
) -> Result<Value> {
    peer_json_request(
        host,
        port,
        auth_token,
        client_token,
        "POST",
        "/peer/v1/pty/close",
        Some(json!({ "session_id": session_id })),
        4000,
    )
    .await
}

pub async fn peer_pty_close(
    host: &str,
    auth_token: &str,
    client_token: &str,
    session_id: &str,
) -> Result<Value> {
    peer_pty_close_on_port(
        host,
        PEER_FILE_AGENT_PORT,
        auth_token,
        client_token,
        session_id,
    )
    .await
}

// ---- Remote Desktop Microphone Passthrough PeerFS Client Helpers ----

#[allow(clippy::too_many_arguments)]
pub async fn peer_mic_set_state_on_port(
    host: &str,
    port: u16,
    auth_token: &str,
    client_token: &str,
    enabled: bool,
    sample_rate: u32,
    channels: u16,
) -> Result<Value> {
    peer_json_request(
        host,
        port,
        auth_token,
        client_token,
        "POST",
        "/peer/v1/mic/state",
        Some(json!({
            "enabled": enabled,
            "sample_rate": sample_rate,
            "channels": channels,
        })),
        4000,
    )
    .await
}

pub async fn peer_mic_set_state(
    host: &str,
    auth_token: &str,
    client_token: &str,
    enabled: bool,
    sample_rate: u32,
    channels: u16,
) -> Result<Value> {
    peer_mic_set_state_on_port(
        host,
        PEER_FILE_AGENT_PORT,
        auth_token,
        client_token,
        enabled,
        sample_rate,
        channels,
    )
    .await
}

#[allow(clippy::too_many_arguments)]
pub async fn peer_mic_push_on_port(
    host: &str,
    port: u16,
    auth_token: &str,
    client_token: &str,
    seq: u64,
    pcm_b64: &str,
    sample_rate: u32,
) -> Result<Value> {
    peer_json_request(
        host,
        port,
        auth_token,
        client_token,
        "POST",
        "/peer/v1/mic/push",
        Some(json!({
            "seq": seq,
            "pcm_b64": pcm_b64,
            "sample_rate": sample_rate,
        })),
        3000,
    )
    .await
}

pub async fn peer_mic_push(
    host: &str,
    auth_token: &str,
    client_token: &str,
    seq: u64,
    pcm_b64: &str,
    sample_rate: u32,
) -> Result<Value> {
    peer_mic_push_on_port(
        host,
        PEER_FILE_AGENT_PORT,
        auth_token,
        client_token,
        seq,
        pcm_b64,
        sample_rate,
    )
    .await
}

pub async fn peer_mic_status_on_port(
    host: &str,
    port: u16,
    auth_token: &str,
    client_token: &str,
) -> Result<Value> {
    peer_json_request(
        host,
        port,
        auth_token,
        client_token,
        "GET",
        "/peer/v1/mic/status",
        None,
        3000,
    )
    .await
}

pub async fn peer_mic_status(
    host: &str,
    auth_token: &str,
    client_token: &str,
) -> Result<Value> {
    peer_mic_status_on_port(host, PEER_FILE_AGENT_PORT, auth_token, client_token).await
}

// =============================================================================
// 3. Background Transfer Queue Manager (Progress + Speed + Cancel + Conflicts)
// =============================================================================

#[derive(Debug, Clone, Serialize)]
pub struct TransferTaskSnapshot {
    pub id: String,
    pub host_id: String,
    pub name: String,
    pub is_dir: bool,
    pub direction: String,
    pub local_path: String,
    pub remote_path: String,
    pub conflict_policy: String,
    pub transport: String,
    pub bytes_transferred: u64,
    pub total_bytes: u64,
    pub speed_bps: f64,
    pub status: String, // queued | transferring | completed | skipped | cancelled | failed
    pub error: String,
}

struct ManagedTask {
    snap: TransferTaskSnapshot,
    cancel_flag: Arc<AtomicBool>,
    child_pid: Arc<Mutex<Option<u32>>>,
}

#[derive(Default)]
pub struct TransferManager {
    tasks: Mutex<Vec<ManagedTask>>,
    events_tx: Mutex<Option<tokio::sync::broadcast::Sender<Value>>>,
}

impl TransferManager {
    pub fn set_event_sender(&self, tx: tokio::sync::broadcast::Sender<Value>) {
        if let Ok(mut g) = self.events_tx.lock() {
            *g = Some(tx);
        }
    }

    fn emit_task_event(&self, snap: &TransferTaskSnapshot) {
        if let Ok(g) = self.events_tx.lock() {
            if let Some(ref tx) = *g {
                let ts = std::time::SystemTime::now()
                    .duration_since(std::time::UNIX_EPOCH)
                    .map(|d| d.as_millis() as u64)
                    .unwrap_or(0);
                let _ = tx.send(json!({
                    "type": "transfer_progress",
                    "data": snap,
                    "ts": ts,
                }));
            }
        }
    }

    pub fn list_tasks(&self) -> Vec<TransferTaskSnapshot> {
        self.tasks
            .lock()
            .map(|g| g.iter().map(|t| t.snap.clone()).collect())
            .unwrap_or_default()
    }

    pub fn clear_finished(&self) {
        if let Ok(mut g) = self.tasks.lock() {
            g.retain(|t| t.snap.status == "queued" || t.snap.status == "transferring");
        }
    }

    pub fn cancel_task(&self, task_id: &str) -> bool {
        let mut pid_to_kill: Option<u32> = None;
        let mut found = false;
        if let Ok(mut g) = self.tasks.lock() {
            if let Some(t) = g.iter_mut().find(|x| x.snap.id == task_id) {
                found = true;
                t.cancel_flag.store(true, Ordering::SeqCst);
                if t.snap.status == "queued" || t.snap.status == "transferring" {
                    t.snap.status = "cancelled".into();
                    t.snap.speed_bps = 0.0;
                }
                if let Ok(p) = t.child_pid.lock() {
                    pid_to_kill = *p;
                }
            }
        }
        if let Some(pid) = pid_to_kill {
            kill_process_by_pid(pid);
        }
        found
    }

    pub fn has_active_transfers_for_host(&self, host_id: &str) -> bool {
        if host_id.trim().is_empty() {
            return false;
        }
        self.tasks
            .lock()
            .map(|g| {
                g.iter().any(|t| {
                    t.snap.host_id == host_id
                        && (t.snap.status == "queued" || t.snap.status == "transferring")
                })
            })
            .unwrap_or(false)
    }

    pub fn cancel_all(&self) {
        let mut pids: Vec<u32> = Vec::new();
        if let Ok(mut g) = self.tasks.lock() {
            for t in g.iter_mut() {
                if t.snap.status == "queued" || t.snap.status == "transferring" {
                    t.cancel_flag.store(true, Ordering::SeqCst);
                    t.snap.status = "cancelled".into();
                    t.snap.speed_bps = 0.0;
                    if let Ok(p) = t.child_pid.lock() {
                        if let Some(pid) = *p {
                            pids.push(pid);
                        }
                    }
                }
            }
        }
        for pid in pids {
            kill_process_by_pid(pid);
        }
    }

    #[allow(clippy::too_many_arguments)]
    pub fn start_task(
        self: &Arc<Self>,
        host_id: String,
        direction: String,
        local_path: String,
        remote_path: String,
        target_dir: String,
        is_dir: bool,
        size_hint: u64,
        conflict_policy: FileConflictPolicy,
        peer_host: Option<String>,
        peer_auth_token: String,
        peer_client_token: String,
        ssh_target: Option<SshTarget>,
    ) -> String {
        let id = format!("ft-{}", rand::random::<u64>());
        let name = if direction == "upload" {
            base_name(&local_path)
        } else {
            base_name(&remote_path)
        };
        let transport = if peer_host.is_some() && (!peer_auth_token.is_empty() || !peer_client_token.is_empty()) {
            "peer_agent"
        } else {
            "ssh"
        };
        let snap = TransferTaskSnapshot {
            id: id.clone(),
            host_id,
            name,
            is_dir,
            direction: direction.clone(),
            local_path: local_path.clone(),
            remote_path: remote_path.clone(),
            conflict_policy: conflict_policy.as_str().to_string(),
            transport: transport.to_string(),
            bytes_transferred: 0,
            total_bytes: size_hint,
            speed_bps: 0.0,
            status: "transferring".into(),
            error: String::new(),
        };
        let cancel_flag = Arc::new(AtomicBool::new(false));
        let child_pid = Arc::new(Mutex::new(None));
        let mut final_snap: Option<TransferTaskSnapshot> = None;
        if let Ok(mut g) = self.tasks.lock() {
            g.insert(
                0,
                ManagedTask {
                    snap: snap.clone(),
                    cancel_flag: Arc::clone(&cancel_flag),
                    child_pid: Arc::clone(&child_pid),
                },
            );
            if g.len() > 200 {
                g.truncate(200);
            }
            final_snap = Some(snap);
        }
        if let Some(ref s) = final_snap {
            self.emit_task_event(s);
        }

        let mgr = Arc::clone(self);
        let task_id = id.clone();
        tokio::spawn(async move {
            let res = run_transfer_task(
                &mgr,
                &task_id,
                &direction,
                &local_path,
                &remote_path,
                &target_dir,
                conflict_policy,
                peer_host.as_deref(),
                &peer_auth_token,
                &peer_client_token,
                ssh_target.as_ref(),
                &cancel_flag,
                &child_pid,
            )
            .await;

            let mut done_snap: Option<TransferTaskSnapshot> = None;
            if let Ok(mut g) = mgr.tasks.lock() {
                if let Some(t) = g.iter_mut().find(|x| x.snap.id == task_id) {
                    if cancel_flag.load(Ordering::SeqCst) {
                        t.snap.status = "cancelled".into();
                        t.snap.speed_bps = 0.0;
                    } else {
                        match res {
                            Ok((final_path, bytes, skipped)) => {
                                if direction == "upload" {
                                    t.snap.remote_path = final_path;
                                } else {
                                    t.snap.local_path = final_path;
                                }
                                if skipped {
                                    t.snap.status = "skipped".into();
                                } else {
                                    t.snap.bytes_transferred = bytes.max(t.snap.bytes_transferred);
                                    t.snap.total_bytes = t.snap.total_bytes.max(t.snap.bytes_transferred);
                                    t.snap.status = "completed".into();
                                }
                                t.snap.speed_bps = 0.0;
                            }
                            Err(e) => {
                                t.snap.status = "failed".into();
                                t.snap.error = e.to_string();
                                t.snap.speed_bps = 0.0;
                            }
                        }
                    }
                    done_snap = Some(t.snap.clone());
                }
            }
            if let Some(ref s) = done_snap {
                mgr.emit_task_event(s);
            }
        });

        id
    }

    fn update_progress(&self, task_id: &str, bytes: u64, total: u64, speed_bps: f64, transport: Option<&str>) {
        let mut updated_snap: Option<TransferTaskSnapshot> = None;
        if let Ok(mut g) = self.tasks.lock() {
            if let Some(t) = g.iter_mut().find(|x| x.snap.id == task_id) {
                t.snap.bytes_transferred = bytes;
                if total > 0 {
                    t.snap.total_bytes = total.max(bytes);
                }
                t.snap.speed_bps = speed_bps;
                if let Some(tr) = transport {
                    t.snap.transport = tr.to_string();
                }
                updated_snap = Some(t.snap.clone());
            }
        }
        if let Some(ref s) = updated_snap {
            self.emit_task_event(s);
        }
    }
}

fn kill_process_by_pid(pid: u32) {
    #[cfg(target_os = "windows")]
    {
        use std::os::windows::process::CommandExt;
        const CREATE_NO_WINDOW: u32 = 0x08000000;
        let _ = std::process::Command::new("taskkill")
            .args(["/F", "/T", "/PID", &pid.to_string()])
            .creation_flags(CREATE_NO_WINDOW)
            .output();
    }
    #[cfg(not(target_os = "windows"))]
    {
        let _ = std::process::Command::new("kill")
            .args(["-TERM", &pid.to_string()])
            .output();
    }
}

#[allow(clippy::too_many_arguments)]
async fn run_transfer_task(
    mgr: &Arc<TransferManager>,
    task_id: &str,
    direction: &str,
    local_path: &str,
    remote_path: &str,
    target_dir: &str,
    conflict: FileConflictPolicy,
    peer_host: Option<&str>,
    peer_auth_token: &str,
    peer_client_token: &str,
    ssh_target: Option<&SshTarget>,
    cancel_flag: &Arc<AtomicBool>,
    child_pid: &Arc<Mutex<Option<u32>>>,
) -> Result<(String, u64, bool)> {
    // Prefer Zero-SSH Peer File Agent when reachable and authorized
    if let Some(phost) = peer_host {
        if (!peer_auth_token.is_empty() || !peer_client_token.is_empty())
            && peer_ping(phost, peer_auth_token, peer_client_token).await
        {
            mgr.update_progress(task_id, 0, 0, 0.0, Some("peer_agent"));
            let peer_res = if direction == "upload" {
                peer_upload_item(
                    mgr, task_id, phost, peer_auth_token, peer_client_token, local_path, target_dir, conflict, cancel_flag,
                )
                .await
            } else {
                peer_download_item(
                    mgr, task_id, phost, peer_auth_token, peer_client_token, remote_path, target_dir, conflict, cancel_flag,
                )
                .await
            };
            match peer_res {
                Ok(ok) => return Ok(ok),
                Err(e) => {
                    // Headless Linux mesh daemon answers /peer/v1/ping (for metrics/privacy/vdisplay)
                    // without exposing file-transfer endpoints; fall back cleanly to SSH/SFTP when available.
                    let msg = e.to_string();
                    let peer_fs_unsupported = msg.contains("Endpoint not available")
                        || msg.contains("headless mesh daemon")
                        || msg.contains("HTTP 404");
                    if !(peer_fs_unsupported && ssh_target.is_some()) {
                        return Err(e);
                    }
                }
            }
        }
    }

    let target = ssh_target.ok_or_else(|| {
        anyhow::anyhow!("目标主机未开启 SSH 且 NodeDeck 直传服务不可达")
    })?;
    mgr.update_progress(task_id, 0, 0, 0.0, Some("ssh"));

    if direction == "upload" {
        ssh_upload_with_progress(mgr, task_id, target, local_path, target_dir, conflict, cancel_flag, child_pid).await
    } else {
        ssh_download_with_progress(mgr, task_id, target, remote_path, target_dir, conflict, cancel_flag, child_pid).await
    }
}

#[allow(clippy::too_many_arguments)]
async fn peer_upload_single(
    mgr: &Arc<TransferManager>,
    task_id: &str,
    host: &str,
    auth_token: &str,
    client_token: &str,
    local_file: &Path,
    remote_dir: &str,
    remote_name: &str,
    conflict: FileConflictPolicy,
    base_offset: u64,
    agg_total: u64,
    started_at: Instant,
    cancel_flag: &Arc<AtomicBool>,
) -> Result<(String, u64, bool)> {
    if cancel_flag.load(Ordering::SeqCst) {
        bail!("Cancelled");
    }
    if conflict == FileConflictPolicy::Skip {
        let dest_path = join_remote_path(remote_dir, remote_name);
        if let Ok(st) = peer_json_request(
            host,
            PEER_FILE_AGENT_PORT,
            auth_token,
            client_token,
            "POST",
            "/peer/v1/stat",
            Some(json!({"path": dest_path})),
            3000,
        )
        .await
        {
            if st["exists"].as_bool() == Some(true) {
                return Ok((dest_path, 0, true));
            }
        }
    }
    let file_size = std::fs::metadata(local_file)?.len();
    let mut f = std::fs::File::open(local_file)?;
    let mut stream = connect_peer(host, PEER_FILE_AGENT_PORT, 4000).await?;

    let target = format!(
        "/peer/v1/upload?dir={}&name={}&conflict={}",
        percent_encode_query(remote_dir),
        percent_encode_query(remote_name),
        conflict.as_str()
    );
    let auth_hdr = if auth_token.is_empty() {
        String::new()
    } else {
        format!("X-NodeDeck-Mesh-Auth: {auth_token}\r\n")
    };
    let client_hdr = if client_token.is_empty() {
        String::new()
    } else {
        format!("X-NodeDeck-Client-Token: {client_token}\r\n")
    };
    let hdr = format!(
        "POST {target} HTTP/1.1\r\nHost: {host}:{PEER_FILE_AGENT_PORT}\r\n{auth_hdr}{client_hdr}Content-Type: application/octet-stream\r\nContent-Length: {file_size}\r\nConnection: close\r\n\r\n"
    );
    stream.write_all(hdr.as_bytes()).await?;

    let mut sent: u64 = 0;
    let mut buf = vec![0u8; 64 * 1024];
    let mut last_report = Instant::now() - Duration::from_secs(1);
    while sent < file_size {
        if cancel_flag.load(Ordering::SeqCst) {
            bail!("Cancelled");
        }
        let n = f.read(&mut buf)?;
        if n == 0 {
            break;
        }
        stream.write_all(&buf[..n]).await?;
        sent += n as u64;
        if last_report.elapsed() >= Duration::from_millis(80) || sent >= file_size {
            last_report = Instant::now();
            let elapsed = started_at.elapsed().as_secs_f64().max(0.05);
            let agg = base_offset + sent;
            mgr.update_progress(task_id, agg, agg_total.max(agg), agg as f64 / elapsed, None);
        }
    }
    stream.flush().await?;

    let (status, cl, mut out) = read_http_response_headers(&mut stream).await?;
    let mut tmp = [0u8; 4096];
    loop {
        if let Some(expected) = cl {
            if out.len() as u64 >= expected {
                break;
            }
        }
        let n = stream.read(&mut tmp).await?;
        if n == 0 {
            break;
        }
        out.extend_from_slice(&tmp[..n]);
    }
    let v: Value = serde_json::from_slice(&out).unwrap_or_else(|_| json!({"ok": false}));
    if status < 200 || status >= 300 || v["ok"].as_bool() != Some(true) {
        bail!("{}", v["error"].as_str().unwrap_or("Peer upload failed"));
    }
    let final_path = v["path"].as_str().unwrap_or(remote_dir).to_string();
    let skipped = v["skipped"].as_bool().unwrap_or(false);
    let bytes = v["bytes"].as_u64().unwrap_or(sent);
    Ok((final_path, bytes, skipped))
}

#[allow(clippy::too_many_arguments)]
async fn peer_upload_item(
    mgr: &Arc<TransferManager>,
    task_id: &str,
    host: &str,
    auth_token: &str,
    client_token: &str,
    local_path: &str,
    remote_dir: &str,
    conflict: FileConflictPolicy,
    cancel_flag: &Arc<AtomicBool>,
) -> Result<(String, u64, bool)> {
    let started_at = Instant::now();
    let src = PathBuf::from(local_path);
    let meta = std::fs::metadata(&src)?;
    let item_name = base_name(local_path);
    if !meta.is_dir() {
        return peer_upload_single(
            mgr, task_id, host, auth_token, client_token, &src, remote_dir, &item_name, conflict, 0, meta.len(), started_at, cancel_flag,
        )
        .await;
    }

    let (_, remote_entries) = peer_list_dir(host, auth_token, client_token, remote_dir).await?;
    let existing: HashSet<String> = remote_entries.into_iter().map(|e| e.name).collect();
    let mut folder_name = item_name.clone();
    if existing.iter().any(|e| e.eq_ignore_ascii_case(&item_name)) {
        match conflict {
            FileConflictPolicy::Skip => {
                return Ok((join_remote_path(remote_dir, &item_name), 0, true));
            }
            FileConflictPolicy::Rename => {
                folder_name = make_non_colliding_name(&item_name, true, &existing);
            }
            FileConflictPolicy::Overwrite => {}
        }
    }
    let root_remote = join_remote_path(remote_dir, &folder_name);
    peer_mkdir(host, auth_token, client_token, &root_remote).await?;

    let mut stack = vec![(src.clone(), root_remote.clone())];
    let mut files: Vec<(PathBuf, String, String, u64)> = Vec::new();
    while let Some((cur_local, cur_remote)) = stack.pop() {
        if cancel_flag.load(Ordering::SeqCst) {
            bail!("Cancelled");
        }
        for ent in std::fs::read_dir(&cur_local)?.flatten() {
            let p = ent.path();
            let nm = ent.file_name().to_string_lossy().into_owned();
            if p.is_dir() {
                let sub_remote = join_remote_path(&cur_remote, &nm);
                peer_mkdir(host, auth_token, client_token, &sub_remote).await?;
                stack.push((p, sub_remote));
            } else if let Ok(m) = ent.metadata() {
                files.push((p, cur_remote.clone(), nm, m.len()));
            }
        }
    }
    let total: u64 = files.iter().map(|f| f.3).sum();
    let mut offset: u64 = 0;
    for (p, rdir, nm, sz) in files {
        let (_, _, _) = peer_upload_single(
            mgr, task_id, host, auth_token, client_token, &p, &rdir, &nm, FileConflictPolicy::Overwrite, offset, total, started_at, cancel_flag,
        )
        .await?;
        offset += sz;
    }
    Ok((root_remote, offset, false))
}

#[allow(clippy::too_many_arguments)]
async fn peer_download_single(
    mgr: &Arc<TransferManager>,
    task_id: &str,
    host: &str,
    auth_token: &str,
    client_token: &str,
    remote_path: &str,
    local_dir: &Path,
    local_name: &str,
    conflict: FileConflictPolicy,
    base_offset: u64,
    agg_total: u64,
    started_at: Instant,
    cancel_flag: &Arc<AtomicBool>,
) -> Result<(String, u64, bool)> {
    if cancel_flag.load(Ordering::SeqCst) {
        bail!("Cancelled");
    }
    std::fs::create_dir_all(local_dir)?;
    let mut existing = HashSet::new();
    if let Ok(rd) = std::fs::read_dir(local_dir) {
        for ent in rd.flatten() {
            existing.insert(ent.file_name().to_string_lossy().into_owned());
        }
    }
    let mut final_name = local_name.to_string();
    if existing.iter().any(|e| e.eq_ignore_ascii_case(local_name)) {
        match conflict {
            FileConflictPolicy::Skip => {
                return Ok((local_dir.join(local_name).to_string_lossy().into_owned(), 0, true));
            }
            FileConflictPolicy::Rename => {
                final_name = make_non_colliding_name(local_name, false, &existing);
            }
            FileConflictPolicy::Overwrite => {}
        }
    }
    let final_path = local_dir.join(&final_name);
    let part_path = local_dir.join(format!(".nodedeck-dl-{}", rand::random::<u32>()));

    let mut stream = connect_peer(host, PEER_FILE_AGENT_PORT, 4000).await?;
    let target = format!("/peer/v1/download?path={}", percent_encode_query(remote_path));
    let auth_hdr = if auth_token.is_empty() {
        String::new()
    } else {
        format!("X-NodeDeck-Mesh-Auth: {auth_token}\r\n")
    };
    let client_hdr = if client_token.is_empty() {
        String::new()
    } else {
        format!("X-NodeDeck-Client-Token: {client_token}\r\n")
    };
    let hdr = format!(
        "GET {target} HTTP/1.1\r\nHost: {host}:{PEER_FILE_AGENT_PORT}\r\n{auth_hdr}{client_hdr}Connection: close\r\n\r\n"
    );
    stream.write_all(hdr.as_bytes()).await?;
    stream.flush().await?;

    let (status, cl, initial) = read_http_response_headers(&mut stream).await?;
    if status < 200 || status >= 300 {
        let mut err_buf = initial;
        let mut tmp = [0u8; 4096];
        while err_buf.len() < 64 * 1024 {
            if let Some(expected) = cl {
                if err_buf.len() as u64 >= expected {
                    break;
                }
            }
            match stream.read(&mut tmp).await {
                Ok(0) | Err(_) => break,
                Ok(n) => err_buf.extend_from_slice(&tmp[..n]),
            }
        }
        if let Ok(v) = serde_json::from_slice::<Value>(&err_buf) {
            let code = v["code"].as_str().unwrap_or("");
            if let Some(err) = v["error"].as_str() {
                if !code.is_empty() {
                    bail!("[{code}] {err}");
                }
                bail!("{err}");
            }
        }
        bail!("Peer download failed (HTTP {status})");
    }
    let expected_total = agg_total.max(base_offset + cl.unwrap_or(0));

    let mut file = std::fs::File::create(&part_path)?;
    let mut received: u64 = 0;
    if !initial.is_empty() {
        file.write_all(&initial)?;
        received += initial.len() as u64;
    }
    let mut buf = vec![0u8; 64 * 1024];
    let mut last_report = Instant::now() - Duration::from_secs(1);
    loop {
        if let Some(expected) = cl {
            if received >= expected {
                break;
            }
        }
        if cancel_flag.load(Ordering::SeqCst) {
            drop(file);
            let _ = std::fs::remove_file(&part_path);
            bail!("Cancelled");
        }
        let n = stream.read(&mut buf).await?;
        if n == 0 {
            break;
        }
        file.write_all(&buf[..n])?;
        received += n as u64;
        if last_report.elapsed() >= Duration::from_millis(80) {
            last_report = Instant::now();
            let elapsed = started_at.elapsed().as_secs_f64().max(0.05);
            let agg = base_offset + received;
            mgr.update_progress(task_id, agg, expected_total.max(agg), agg as f64 / elapsed, None);
        }
    }
    drop(file);
    if let Some(expected) = cl {
        if received != expected {
            let _ = std::fs::remove_file(&part_path);
            bail!("Incomplete peer download stream ({received}/{expected})");
        }
    }
    if final_path.exists() {
        let _ = std::fs::remove_file(&final_path);
    }
    std::fs::rename(&part_path, &final_path)?;
    let elapsed = started_at.elapsed().as_secs_f64().max(0.05);
    let agg = base_offset + received;
    mgr.update_progress(task_id, agg, expected_total.max(agg), agg as f64 / elapsed, None);
    Ok((final_path.to_string_lossy().into_owned(), received, false))
}

#[allow(clippy::too_many_arguments)]
async fn peer_download_item(
    mgr: &Arc<TransferManager>,
    task_id: &str,
    host: &str,
    auth_token: &str,
    client_token: &str,
    remote_path: &str,
    local_dir: &str,
    conflict: FileConflictPolicy,
    cancel_flag: &Arc<AtomicBool>,
) -> Result<(String, u64, bool)> {
    let started_at = Instant::now();
    let st = peer_json_request(
        host,
        PEER_FILE_AGENT_PORT,
        auth_token,
        client_token,
        "POST",
        "/peer/v1/stat",
        Some(json!({"path": remote_path})),
        3500,
    )
    .await?;
    if st["exists"].as_bool() != Some(true) {
        bail!("远端文件不存在: {remote_path}");
    }
    let is_dir = st["is_dir"].as_bool().unwrap_or(false);
    let size = st["size"].as_u64().unwrap_or(0);
    let item_name = base_name(remote_path);
    let dst_dir = expand_local_path(local_dir);

    if !is_dir {
        return peer_download_single(
            mgr, task_id, host, auth_token, client_token, remote_path, &dst_dir, &item_name, conflict, 0, size, started_at, cancel_flag,
        )
        .await;
    }

    std::fs::create_dir_all(&dst_dir)?;
    let mut existing = HashSet::new();
    if let Ok(rd) = std::fs::read_dir(&dst_dir) {
        for ent in rd.flatten() {
            existing.insert(ent.file_name().to_string_lossy().into_owned());
        }
    }
    let mut folder_name = item_name.clone();
    if existing.iter().any(|e| e.eq_ignore_ascii_case(&item_name)) {
        match conflict {
            FileConflictPolicy::Skip => {
                return Ok((dst_dir.join(&item_name).to_string_lossy().into_owned(), 0, true));
            }
            FileConflictPolicy::Rename => {
                folder_name = make_non_colliding_name(&item_name, true, &existing);
            }
            FileConflictPolicy::Overwrite => {}
        }
    }
    let root_local = dst_dir.join(&folder_name);
    std::fs::create_dir_all(&root_local)?;

    let mut queue = vec![(remote_path.to_string(), root_local.clone())];
    let mut files: Vec<(String, PathBuf, String, u64)> = Vec::new();
    while let Some((cur_remote, cur_local)) = queue.pop() {
        if cancel_flag.load(Ordering::SeqCst) {
            bail!("Cancelled");
        }
        let (_, entries) = peer_list_dir(host, auth_token, client_token, &cur_remote).await?;
        for e in entries {
            if e.is_dir {
                let sub = cur_local.join(&e.name);
                std::fs::create_dir_all(&sub)?;
                queue.push((e.path, sub));
            } else {
                files.push((e.path, cur_local.clone(), e.name, e.size));
            }
        }
    }
    let total: u64 = files.iter().map(|f| f.3).sum();
    let mut offset: u64 = 0;
    for (rpath, ldir, nm, _sz) in files {
        let (_, bytes, _) = peer_download_single(
            mgr, task_id, host, auth_token, client_token, &rpath, &ldir, &nm, FileConflictPolicy::Overwrite, offset, total, started_at, cancel_flag,
        )
        .await?;
        offset += bytes;
    }
    Ok((root_local.to_string_lossy().into_owned(), offset, false))
}

// =============================================================================
// 4. SSH Streaming Fallback with Real-Time Byte Progress, Cancel & Conflicts
// =============================================================================

#[allow(clippy::too_many_arguments)]
async fn ssh_upload_with_progress(
    mgr: &Arc<TransferManager>,
    task_id: &str,
    target: &SshTarget,
    local_path: &str,
    remote_dir: &str,
    conflict: FileConflictPolicy,
    cancel_flag: &Arc<AtomicBool>,
    child_pid: &Arc<Mutex<Option<u32>>>,
) -> Result<(String, u64, bool)> {
    let started_at = Instant::now();
    let src = PathBuf::from(local_path);
    let meta = std::fs::metadata(&src)?;
    let item_name = base_name(local_path);

    // Check remote conflict policy via listing destination directory
    let (_, remote_entries) = ssh_ops::sftp_list_dir(target, remote_dir).await.unwrap_or_default();
    let existing: HashSet<String> = remote_entries.into_iter().map(|e| e.name).collect();
    let mut final_name = item_name.clone();
    if existing.iter().any(|e| e.eq_ignore_ascii_case(&item_name)) {
        match conflict {
            FileConflictPolicy::Skip => {
                return Ok((join_remote_path(remote_dir, &item_name), 0, true));
            }
            FileConflictPolicy::Rename => {
                final_name = make_non_colliding_name(&item_name, meta.is_dir(), &existing);
            }
            FileConflictPolicy::Overwrite => {}
        }
    }
    let remote_full = join_remote_path(remote_dir, &final_name);

    // For POSIX single files, stream raw 64 KiB chunks over SSH stdin for exact live progress & instant cancel.
    // For Windows OpenSSH remotes (or directories), use native SFTP/SCP (avoids Windows PowerShell ConPTY stdin stalls).
    let is_win_remote = remote_dir.contains('\\') || (remote_dir.len() >= 2 && remote_dir.as_bytes()[1] == b':');
    if !meta.is_dir() && !is_win_remote {
        let file_size = meta.len();
        mgr.update_progress(task_id, 0, file_size, 0.0, Some("ssh"));
        let bytes = ssh_ops::stream_upload_single_file(
            target,
            &src,
            &remote_full,
            false,
            cancel_flag,
            child_pid,
            |sent| {
                let elapsed = started_at.elapsed().as_secs_f64().max(0.05);
                mgr.update_progress(task_id, sent, file_size, sent as f64 / elapsed, None);
            },
        )
        .await?;
        return Ok((remote_full, bytes, false));
    }

    let total = if meta.is_dir() { compute_local_dir_size(&src) } else { meta.len() };
    mgr.update_progress(task_id, 0, total, 0.0, Some("ssh"));
    let final_dest = ssh_ops::scp_upload_cancellable(target, local_path, remote_dir, &final_name, cancel_flag, child_pid).await?;
    let elapsed = started_at.elapsed().as_secs_f64().max(0.05);
    mgr.update_progress(task_id, total, total, total as f64 / elapsed, None);
    Ok((final_dest, total, false))
}

#[allow(clippy::too_many_arguments)]
async fn ssh_download_with_progress(
    mgr: &Arc<TransferManager>,
    task_id: &str,
    target: &SshTarget,
    remote_path: &str,
    local_dir: &str,
    conflict: FileConflictPolicy,
    cancel_flag: &Arc<AtomicBool>,
    child_pid: &Arc<Mutex<Option<u32>>>,
) -> Result<(String, u64, bool)> {
    let started_at = Instant::now();
    let item_name = base_name(remote_path);
    let dst_dir = expand_local_path(local_dir);
    std::fs::create_dir_all(&dst_dir)?;

    let mut existing = HashSet::new();
    if let Ok(rd) = std::fs::read_dir(&dst_dir) {
        for ent in rd.flatten() {
            existing.insert(ent.file_name().to_string_lossy().into_owned());
        }
    }

    // Inspect remote parent listing to check is_dir & exact file size
    let parent_remote = {
        let t = remote_path.trim().trim_end_matches(|c| c == '/' || c == '\\');
        match t.rfind(|c| c == '/' || c == '\\') {
            Some(0) => "/".to_string(),
            Some(pos) => t[..pos].to_string(),
            None => "~".to_string(),
        }
    };
    let (_, parent_entries) = ssh_ops::sftp_list_dir(target, &parent_remote).await.unwrap_or_default();
    let matched = parent_entries.iter().find(|e| e.name.eq_ignore_ascii_case(&item_name));
    let is_dir = matched.map(|e| e.is_dir).unwrap_or(false);
    let size_hint = matched.map(|e| e.size).unwrap_or(0);

    let mut final_name = item_name.clone();
    if existing.iter().any(|e| e.eq_ignore_ascii_case(&item_name)) {
        match conflict {
            FileConflictPolicy::Skip => {
                return Ok((dst_dir.join(&item_name).to_string_lossy().into_owned(), 0, true));
            }
            FileConflictPolicy::Rename => {
                final_name = make_non_colliding_name(&item_name, is_dir, &existing);
            }
            FileConflictPolicy::Overwrite => {}
        }
    }
    let final_local = dst_dir.join(&final_name);

    let is_win_remote = remote_path.contains('\\') || (remote_path.len() >= 2 && remote_path.as_bytes()[1] == b':');
    if !is_dir && !is_win_remote {
        mgr.update_progress(task_id, 0, size_hint, 0.0, Some("ssh"));
        let bytes = ssh_ops::stream_download_single_file(
            target,
            remote_path,
            &final_local,
            false,
            cancel_flag,
            child_pid,
            |recvd| {
                let elapsed = started_at.elapsed().as_secs_f64().max(0.05);
                mgr.update_progress(task_id, recvd, size_hint.max(recvd), recvd as f64 / elapsed, None);
            },
        )
        .await?;
        return Ok((final_local.to_string_lossy().into_owned(), bytes, false));
    }

    let local_dst = ssh_ops::scp_download_cancellable(target, remote_path, &dst_dir, &final_name, cancel_flag, child_pid).await?;
    let total = if is_dir {
        compute_local_dir_size(&local_dst)
    } else {
        std::fs::metadata(&local_dst).map(|m| m.len()).unwrap_or(size_hint)
    };
    let elapsed = started_at.elapsed().as_secs_f64().max(0.05);
    mgr.update_progress(task_id, total, size_hint.max(total), total as f64 / elapsed, None);
    Ok((local_dst.to_string_lossy().into_owned(), total, false))
}

fn compute_local_dir_size(path: &Path) -> u64 {
    let mut total = 0u64;
    let mut stack = vec![path.to_path_buf()];
    while let Some(cur) = stack.pop() {
        if let Ok(rd) = std::fs::read_dir(&cur) {
            for ent in rd.flatten() {
                let p = ent.path();
                if p.is_dir() {
                    stack.push(p);
                } else if let Ok(m) = ent.metadata() {
                    total = total.saturating_add(m.len());
                }
            }
        }
    }
    total
}

#[cfg(test)]
pub async fn spawn_test_peer_server(
    auth_token: String,
    remote_mic: Arc<crate::remote_mic::RemoteMicManager>,
    state_dir: PathBuf,
) -> (u16, tokio::task::JoinHandle<()>) {
    let listener = TcpListener::bind("127.0.0.1:0").await.expect("bind test peer server");
    let port = listener.local_addr().unwrap().port();
    let store = Arc::new(HostAccessStore::load_or_create(state_dir.join("host_access.json")));
    store.set_require_same_account_password(false);
    let hooks = PeerServerHooks {
        host_access: store,
        state_dir,
        cert_authorizer: None,
        cert_revoker: None,
        lan_discovery: None,
        pty: Arc::new(crate::pty_terminal::PtyManager::new()),
        remote_mic,
        updater: nodedeck_core::updater::UpdateManager::new(),
        quit_trigger: None,
        host_name_provider: None,
    };
    let tok_srv = Arc::new(Mutex::new(auth_token));
    let handle = tokio::spawn(async move {
        loop {
            let Ok((stream, peer_addr)) = listener.accept().await else {
                break;
            };
            let t = Arc::clone(&tok_srv);
            let hk = hooks.clone();
            tokio::spawn(async move {
                let _ = handle_peer_conn(stream, peer_addr, t, hk).await;
            });
        }
    });
    (port, handle)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parity_auth_token_derivation_matches_swift_spec() {
        // Must match NodeDeckCoreTests.testPeerFileAgentProtocolParity
        let tok = derive_auth_token("nodedeck-demo", "s3cr3t-mesh-key");
        assert_eq!(tok.len(), 64);
        assert!(constant_time_eq(tok.as_bytes(), tok.as_bytes()));
        assert!(!constant_time_eq(tok.as_bytes(), b"0000"));
        assert_eq!(derive_auth_token("", "abc"), "");
        assert_eq!(derive_auth_token("abc", ""), "");
    }

    #[test]
    fn parity_conflict_non_colliding_name_matches_swift_spec() {
        let mut set = HashSet::new();
        set.insert("photo.png".to_string());
        set.insert("photo (1).png".to_string());
        set.insert("docs".to_string());
        set.insert(".env".to_string());

        assert_eq!(make_non_colliding_name("photo.png", false, &set), "photo (2).png");
        assert_eq!(make_non_colliding_name("docs", true, &set), "docs (1)");
        assert_eq!(make_non_colliding_name(".env", false, &set), ".env (1)");
        assert_eq!(make_non_colliding_name("fresh.txt", false, &set), "fresh.txt");
    }

    #[test]
    fn mesh_only_ip_filter_allows_10_99_and_loopback_and_rejects_lan_and_coop() {
        assert!(is_allowed_mesh_or_loopback_ip("127.0.0.1".parse().unwrap()));
        assert!(is_allowed_mesh_or_loopback_ip("::1".parse().unwrap()));
        assert!(is_allowed_mesh_or_loopback_ip("10.99.0.8".parse().unwrap()));
        assert!(is_allowed_mesh_or_loopback_ip("10.99.42.1".parse().unwrap()));
        // Plaintext LAN, cross-user 10.100 co-op rooms, CGNAT, and WAN MUST all be rejected!
        assert!(!is_allowed_mesh_or_loopback_ip("10.100.1.2".parse().unwrap()));
        assert!(!is_allowed_mesh_or_loopback_ip("10.211.55.3".parse().unwrap()));
        assert!(!is_allowed_mesh_or_loopback_ip("192.168.1.3".parse().unwrap()));
        assert!(!is_allowed_mesh_or_loopback_ip("172.16.0.5".parse().unwrap()));
        assert!(!is_allowed_mesh_or_loopback_ip("100.64.1.2".parse().unwrap()));
        assert!(!is_allowed_mesh_or_loopback_ip("8.8.8.8".parse().unwrap()));
        assert!(!is_allowed_mesh_or_loopback_ip("198.51.100.10".parse().unwrap()));
    }

    #[test]
    fn protected_security_path_blocks_credentials_and_ssh_keys() {
        assert!(is_protected_security_path(Path::new("/home/alice/.config/nodedeck/host_access.json")));
        assert!(is_protected_security_path(Path::new("/home/alice/.config/nodedeck/sunshine_api_auth.json")));
        assert!(is_protected_security_path(Path::new("/home/alice/.config/nodedeck/ui-token.txt")));
        assert!(is_protected_security_path(Path::new(r"C:\Users\alice\AppData\Roaming\nodedeck\account.json")));
        assert!(is_protected_security_path(Path::new("/Users/alice/Library/Application Support/NodeDeck/client.p12")));
        assert!(is_protected_security_path(Path::new("/home/alice/.ssh/authorized_keys")));
        assert!(is_protected_security_path(Path::new("/home/alice/.ssh/id_ed25519")));
        assert!(is_protected_security_path(Path::new("/home/alice/Documents/../.ssh/id_rsa")));
        // Normal user files & public keys remain allowed
        assert!(!is_protected_security_path(Path::new("/home/alice/Documents/report.pdf")));
        assert!(!is_protected_security_path(Path::new("/home/alice/.ssh/id_ed25519.pub")));
    }

    #[test]
    fn clipboard_hash_parity_matches_swift_and_kotlin() {
        assert_eq!(clipboard_hash(""), "");
        let h = clipboard_hash("NodeDeck 无感剪贴板同步 🚀\nLine 2\tOK");
        assert_eq!(h.len(), 64);
        assert_eq!(h, clipboard_hash("NodeDeck 无感剪贴板同步 🚀\nLine 2\tOK"));
        assert_ne!(h, clipboard_hash("different"));
    }

    #[tokio::test]
    async fn peer_clipboard_endpoint_auth_round_trip_and_since_hash() {
        let tok = derive_auth_token("clip-rust-net", "clip-rust-sec");
        let tmp = std::env::temp_dir().join(format!("nd-rust-clip-{}", rand::random::<u64>()));
        let access_file = tmp.join("host_access.json");
        let host_access = Arc::new(HostAccessStore::load_or_create(access_file));
        host_access.set_require_same_account_password(true);
        let pwd = host_access.current_password();

        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let port = listener.local_addr().unwrap().port();
        let tok_srv = Arc::new(Mutex::new(tok.clone()));
        let hooks = PeerServerHooks {
            host_access: Arc::clone(&host_access),
            state_dir: tmp.clone(),
            cert_authorizer: Some(Arc::new(|_, _, _| true)),
            cert_revoker: Some(Arc::new(|_| {})),
            lan_discovery: None,
            pty: Arc::new(crate::pty_terminal::PtyManager::new()),
            remote_mic: Arc::new(crate::remote_mic::RemoteMicManager::new()),
            updater: nodedeck_core::updater::UpdateManager::new(),
        quit_trigger: None,
        host_name_provider: None,
        };
        let srv = tokio::spawn(async move {
            loop {
                let Ok((stream, peer_addr)) = listener.accept().await else { break };
                let t = Arc::clone(&tok_srv);
                let hk = hooks.clone();
                tokio::spawn(async move {
                    let _ = handle_peer_conn(stream, peer_addr, t, hk).await;
                });
            }
        });

        let saved_clip = ssh_ops::get_windows_clipboard_text();
        let sample = "Rust 无感剪贴板端到端测试 🎉\nSecond line";
        let expected_hash = clipboard_hash(sample);

        // 0. Same-account peer WITHOUT host password MUST be rejected (HTTP 403)
        let ping_unauth = peer_ping_status_on_port("127.0.0.1", port, &tok, "").await;
        assert!(ping_unauth.reachable);
        assert!(ping_unauth.auth_required);
        assert!(!ping_unauth.authorized);
        assert!(peer_get_clipboard_on_port("127.0.0.1", port, &tok, "", None).await.is_err());

        // Authorize with correct password
        let auth = peer_authorize_on_port(
            "127.0.0.1", port, &tok, &pwd, "rust-cli", "RustPC", "uid-r", "PEM", false,
        )
        .await;
        assert!(auth.ok);
        let ctok = auth.client_token;
        assert!(!ctok.is_empty());

        // 1. Wrong mesh token must fail
        assert!(peer_get_clipboard_on_port("127.0.0.1", port, "wrong-token", &ctok, None).await.is_err());

        // 2. Oversized must fail
        let huge = "A".repeat(MAX_CLIPBOARD_BYTES + 32);
        assert!(peer_set_clipboard_on_port("127.0.0.1", port, &tok, &ctok, &huge).await.is_err());

        // 3. Round-trip POST -> GET -> GET?since=<hash>
        let set_hash = peer_set_clipboard_on_port("127.0.0.1", port, &tok, &ctok, sample).await.unwrap();
        assert_eq!(set_hash, expected_hash);

        let full = peer_get_clipboard_on_port("127.0.0.1", port, &tok, &ctok, None).await.unwrap();
        assert!(!full.empty);
        assert!(full.changed);
        assert_eq!(full.text.as_deref(), Some(sample));
        assert_eq!(full.hash, expected_hash);

        let unchanged = peer_get_clipboard_on_port("127.0.0.1", port, &tok, &ctok, Some(&expected_hash)).await.unwrap();
        assert!(!unchanged.empty);
        assert!(!unchanged.changed);
        assert!(unchanged.text.is_none());
        assert_eq!(unchanged.hash, expected_hash);

        // 4. Remember -> survives reload -> password reset revokes access!
        assert!(peer_remember_session_on_port("127.0.0.1", port, &tok, &ctok).await);
        assert!(peer_ping_status_on_port("127.0.0.1", port, &tok, &ctok).await.authorized);
        let _ = host_access.regenerate_password(true);
        assert!(!peer_ping_status_on_port("127.0.0.1", port, &tok, &ctok).await.authorized);
        assert!(peer_get_clipboard_on_port("127.0.0.1", port, &tok, &ctok, None).await.is_err());

        // Restore prior clipboard
        if let Some(prev) = saved_clip {
            let _ = ssh_ops::set_local_clipboard_text_checked(&prev);
        }
        let _ = std::fs::remove_dir_all(&tmp);
        srv.abort();
    }

    #[tokio::test]
    async fn host_access_rate_limit_and_ephemeral_revoke_lifecycle() {
        let tok = derive_auth_token("mc-coop-net", "mc-coop-sec");
        let tmp = std::env::temp_dir().join(format!("nd-rust-auth-{}", rand::random::<u64>()));
        let host_access = Arc::new(HostAccessStore::load_or_create(tmp.join("host_access.json")));
        host_access.set_require_same_account_password(true);
        assert!(host_access.set_password("PZ-2026!", true));
        let paired_certs = Arc::new(Mutex::new(Vec::<String>::new()));
        let revoked_certs = Arc::new(Mutex::new(Vec::<String>::new()));
        let pc = Arc::clone(&paired_certs);
        let rc = Arc::clone(&revoked_certs);

        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let port = listener.local_addr().unwrap().port();
        let tok_srv = Arc::new(Mutex::new(tok.clone()));
        let hooks = PeerServerHooks {
            host_access: Arc::clone(&host_access),
            state_dir: tmp.clone(),
            cert_authorizer: Some(Arc::new(move |_, _, pem| {
                pc.lock().unwrap().push(pem.to_string());
                true
            })),
            cert_revoker: Some(Arc::new(move |pem| {
                rc.lock().unwrap().push(pem.to_string());
            })),
            lan_discovery: None,
            pty: Arc::new(crate::pty_terminal::PtyManager::new()),
            remote_mic: Arc::new(crate::remote_mic::RemoteMicManager::new()),
            updater: nodedeck_core::updater::UpdateManager::new(),
        quit_trigger: None,
        host_name_provider: None,
        };
        let srv = tokio::spawn(async move {
            loop {
                let Ok((stream, peer_addr)) = listener.accept().await else { break };
                let t = Arc::clone(&tok_srv);
                let hk = hooks.clone();
                tokio::spawn(async move {
                    let _ = handle_peer_conn(stream, peer_addr, t, hk).await;
                });
            }
        });

        // 5 wrong attempts -> 6th returns RATE_LIMITED even with correct password
        for _ in 0..5 {
            let bad = peer_authorize_on_port("127.0.0.1", port, &tok, "wrong", "c1", "Friend", "u1", "P1", false).await;
            assert!(!bad.ok);
            assert_eq!(bad.code, "WRONG_PASSWORD");
        }
        let limited = peer_authorize_on_port("127.0.0.1", port, &tok, "PZ-2026!", "c1", "Friend", "u1", "P1", false).await;
        assert!(!limited.ok);
        assert_eq!(limited.code, "RATE_LIMITED");

        // Fresh store -> ephemeral connect -> revoke_self removes token AND Sunshine cert
        let host_access2 = Arc::new(HostAccessStore::load_or_create(tmp.join("host_access.json")));
        let listener2 = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let port2 = listener2.local_addr().unwrap().port();
        let pc2 = Arc::clone(&paired_certs);
        let rc2 = Arc::clone(&revoked_certs);
        let hooks2 = PeerServerHooks {
            host_access: Arc::clone(&host_access2),
            state_dir: tmp.clone(),
            cert_authorizer: Some(Arc::new(move |_, _, pem| {
                pc2.lock().unwrap().push(pem.to_string());
                true
            })),
            cert_revoker: Some(Arc::new(move |pem| {
                rc2.lock().unwrap().push(pem.to_string());
            })),
            lan_discovery: None,
            pty: Arc::new(crate::pty_terminal::PtyManager::new()),
            remote_mic: Arc::new(crate::remote_mic::RemoteMicManager::new()),
            updater: nodedeck_core::updater::UpdateManager::new(),
        quit_trigger: None,
        host_name_provider: None,
        };
        let tok_srv2 = Arc::new(Mutex::new(tok.clone()));
        let srv2 = tokio::spawn(async move {
            loop {
                let Ok((stream, peer_addr)) = listener2.accept().await else { break };
                let t = Arc::clone(&tok_srv2);
                let hk = hooks2.clone();
                tokio::spawn(async move {
                    let _ = handle_peer_conn(stream, peer_addr, t, hk).await;
                });
            }
        });

        let ok = peer_authorize_on_port("127.0.0.1", port2, &tok, "PZ-2026!", "c2", "MyPC", "u2", "CERT_EPHEM", false).await;
        assert!(ok.ok);
        assert!(ok.sunshine_paired);
        assert_eq!(*paired_certs.lock().unwrap(), vec!["CERT_EPHEM".to_string()]);
        assert!(peer_revoke_self_on_port("127.0.0.1", port2, &tok, &ok.client_token).await);
        assert_eq!(*revoked_certs.lock().unwrap(), vec!["CERT_EPHEM".to_string()]);
        assert!(!peer_ping_status_on_port("127.0.0.1", port2, &tok, &ok.client_token).await.authorized);

        let _ = std::fs::remove_dir_all(&tmp);
        srv.abort();
        srv2.abort();
    }

    #[tokio::test]
    async fn same_account_auto_trust_and_metrics_work_without_secondary_password() {
        let tok = derive_auth_token("auto-trust-net", "auto-trust-sec");
        let tmp = std::env::temp_dir().join(format!("nd-rust-autotrust-{}", rand::random::<u64>()));
        let host_access = Arc::new(HostAccessStore::load_or_create(tmp.join("host_access.json")));
        assert!(!host_access.require_same_account_password());

        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let port = listener.local_addr().unwrap().port();
        let tok_srv = Arc::new(Mutex::new(tok.clone()));
        let hooks = PeerServerHooks {
            host_access: Arc::clone(&host_access),
            state_dir: tmp.clone(),
            cert_authorizer: Some(Arc::new(|_, _, _| true)),
            cert_revoker: Some(Arc::new(|_| {})),
            lan_discovery: None,
            pty: Arc::new(crate::pty_terminal::PtyManager::new()),
            remote_mic: Arc::new(crate::remote_mic::RemoteMicManager::new()),
            updater: nodedeck_core::updater::UpdateManager::new(),
        quit_trigger: None,
        host_name_provider: None,
        };
        let srv = tokio::spawn(async move {
            loop {
                let Ok((stream, peer_addr)) = listener.accept().await else { break };
                let t = Arc::clone(&tok_srv);
                let hk = hooks.clone();
                tokio::spawn(async move {
                    let _ = handle_peer_conn(stream, peer_addr, t, hk).await;
                });
            }
        });

        let ping = peer_ping_status_on_port("127.0.0.1", port, &tok, "").await;
        assert!(ping.reachable);
        assert!(!ping.auth_required);
        assert!(ping.authorized);

        // Authorize with EMPTY password succeeds & pairs Sunshine cert
        let auth = peer_authorize_on_port("127.0.0.1", port, &tok, "", "c-self", "MyWin", "u-self", "PEM_SELF", true).await;
        assert!(auth.ok);
        assert!(auth.sunshine_paired);
        assert!(!auth.client_token.is_empty());

        // GET /peer/v1/metrics works even when secondary password IS enabled (only mesh auth required)
        host_access.set_require_same_account_password(true);
        let metrics = peer_get_metrics_on_port("127.0.0.1", port, &tok).await.unwrap();
        assert!(metrics.cpu_cores >= 1);

        let _ = std::fs::remove_dir_all(&tmp);
        srv.abort();
    }

    #[tokio::test]
    async fn lan_six_digit_pairing_loopback_zero_account_authenticates_pty_list() {
        let tmp = std::env::temp_dir().join(format!("nd-lan-pair-test-{}", rand::random::<u64>()));
        std::fs::create_dir_all(&tmp).unwrap();
        let host_access = Arc::new(HostAccessStore::load_or_create(tmp.join("host_access.json")));
        let (events_tx, mut events_rx) = tokio::sync::broadcast::channel(32);
        let lan_peer_token = crate::lan_discovery::load_or_create_lan_peer_token(&tmp);
        let lan_discovery = Arc::new(crate::lan_discovery::LanDiscoveryManager::new(
            lan_peer_token.clone(),
            events_tx,
        ));
        let pty = Arc::new(crate::pty_terminal::PtyManager::new());

        // ZERO cloud account -> mesh auth_token is completely empty!
        let tok_srv = Arc::new(Mutex::new(String::new()));
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let port = listener.local_addr().unwrap().port();
        let hooks = PeerServerHooks {
            host_access: Arc::clone(&host_access),
            state_dir: tmp.clone(),
            cert_authorizer: Some(Arc::new(|_, _, _| true)),
            cert_revoker: Some(Arc::new(|_| {})),
            lan_discovery: Some(Arc::clone(&lan_discovery)),
            pty: Arc::clone(&pty),
            remote_mic: Arc::new(crate::remote_mic::RemoteMicManager::new()),
            updater: nodedeck_core::updater::UpdateManager::new(),
            quit_trigger: None,
            host_name_provider: Some(Arc::new(|| "Studio-Mac".to_string())),
        };
        let srv = tokio::spawn(async move {
            loop {
                let Ok((stream, peer_addr)) = listener.accept().await else { break };
                let t = Arc::clone(&tok_srv);
                let hk = hooks.clone();
                tokio::spawn(async move {
                    let _ = handle_peer_conn(stream, peer_addr, t, hk).await;
                });
            }
        });

        // 0. Unauthenticated PTY list MUST fail when zero cloud account & unpaired
        assert!(peer_pty_list_on_port("127.0.0.1", port, "", "").await.is_err());

        // 1. Requester sends unauthenticated LAN pairing request
        let req_resp = peer_lan_pair_request(
            "127.0.0.1",
            port,
            "client-dev-01",
            "Laptop-Client",
            "linux",
            "FAKE_CERT_PEM",
            "uid1234567890ab",
        )
        .await
        .expect("peer_lan_pair_request");
        assert_eq!(req_resp["ok"].as_bool(), Some(true));
        let request_id = req_resp["request_id"].as_str().expect("request_id").to_string();
        let code = req_resp["code"].as_str().expect("code").to_string();
        assert_eq!(request_id.len(), 16);
        assert_eq!(code.len(), 6);
        assert!(code.bytes().all(|b| b.is_ascii_digit()));
        assert_eq!(req_resp["host_name"].as_str(), Some("Studio-Mac"));

        // Verify SSE event was emitted with matching 6-digit code
        let sse_evt = events_rx.try_recv().expect("SSE lan_pair_request event");
        assert_eq!(sse_evt["type"].as_str(), Some("lan_pair_request"));
        assert_eq!(sse_evt["request"]["request_id"].as_str(), Some(request_id.as_str()));
        assert_eq!(sse_evt["request"]["code"].as_str(), Some(code.as_str()));

        // 2. Poll before approval returns "pending"
        let pending = peer_lan_pair_status("127.0.0.1", port, &request_id)
            .await
            .expect("poll pending");
        assert_eq!(pending["status"].as_str(), Some("pending"));

        // 3. Host approves request (issues persistent client_token + returns local lan_peer_token)
        let details = lan_discovery
            .get_pending_request_details(&request_id)
            .expect("pending details");
        let issued_client_token = host_access.issue_client_token(
            &details.requester_device_id,
            &details.requester_name,
            &details.requester_cert_pem,
            true,
        );
        lan_discovery
            .complete_request_decision(
                &request_id,
                crate::lan_discovery::LanPairStatus::Approved(
                    crate::lan_discovery::ApprovedLanPairBundle {
                        peer_token: lan_peer_token.clone(),
                        client_token: issued_client_token.clone(),
                        host_device_id: "lan-host-01".into(),
                        host_name: "Studio-Mac".into(),
                        host_os: nodedeck_core::platform::current_platform_name().into(),
                        sunshine_port: 47989,
                    },
                ),
            )
            .expect("complete approval");

        // 4. Poll returns "approved" + credentials ONCE, then consumed!
        let approved = peer_lan_pair_status("127.0.0.1", port, &request_id)
            .await
            .expect("poll approved");
        assert_eq!(approved["status"].as_str(), Some("approved"));
        let got_client_token = approved["client_token"].as_str().unwrap().to_string();
        let got_peer_token = approved["peer_token"].as_str().unwrap().to_string();
        assert_eq!(got_client_token, issued_client_token);
        assert_eq!(got_peer_token, lan_peer_token);

        let second_poll = peer_lan_pair_status("127.0.0.1", port, &request_id)
            .await
            .expect("poll consumed");
        assert_eq!(second_poll["status"].as_str(), Some("expired"));

        // 5. Authenticate GET /peer/v1/pty/list with ZERO cloud account using ONLY LAN client_token
        let list_client_only = peer_pty_list_on_port("127.0.0.1", port, "", &got_client_token)
            .await
            .expect("pty/list with client_token only");
        assert_eq!(list_client_only["ok"].as_bool(), Some(true));
        assert!(list_client_only["sessions"].is_array());

        // 6. Also authenticates with both LAN peer_token + client_token!
        let list_both = peer_pty_list_on_port("127.0.0.1", port, &got_peer_token, &got_client_token)
            .await
            .expect("pty/list with peer_token + client_token");
        assert_eq!(list_both["ok"].as_bool(), Some(true));

        let _ = std::fs::remove_dir_all(&tmp);
        srv.abort();
    }

    #[tokio::test]
    async fn peer_lock_screen_requires_auth_and_succeeds_in_dry_run() {
        std::env::set_var("NODEDECK_TEST_DRY_RUN_LOCK", "1");
        let listener = TcpListener::bind("127.0.0.1:0").await.expect("bind");
        let port = listener.local_addr().unwrap().port();
        let tok = derive_auth_token("nd-lock-test", "lock-secret-123");
        let tmp = std::env::temp_dir().join(format!("nd-peer-lock-{}", rand::random::<u32>()));
        let store = Arc::new(HostAccessStore::load_or_create(tmp.join("host_access.json")));
        store.set_require_same_account_password(false);
        let hooks = PeerServerHooks {
            host_access: store,
            state_dir: tmp.clone(),
            cert_authorizer: None,
            cert_revoker: None,
            lan_discovery: None,
            pty: Arc::new(crate::pty_terminal::PtyManager::new()),
            remote_mic: Arc::new(crate::remote_mic::RemoteMicManager::new()),
            updater: nodedeck_core::updater::UpdateManager::new(),
        quit_trigger: None,
        host_name_provider: None,
        };
        let auth_ref = Arc::new(Mutex::new(tok.clone()));
        let srv = tokio::spawn(async move {
            loop {
                let Ok((s, addr)) = listener.accept().await else { break };
                let t = Arc::clone(&auth_ref);
                let hk = hooks.clone();
                tokio::spawn(async move {
                    let _ = handle_peer_conn(s, addr, t, hk).await;
                });
            }
        });

        // Wrong token must fail
        assert!(peer_lock_screen_on_port("127.0.0.1", port, "wrong-token", "").await.is_err());

        // Valid mesh auth succeeds and invokes dry-run lock
        let method = peer_lock_screen_on_port("127.0.0.1", port, &tok, "")
            .await
            .expect("peer_lock_screen_on_port");
        assert_eq!(method, "dry_run");

        let _ = std::fs::remove_dir_all(&tmp);
        srv.abort();
    }

    #[tokio::test]
    async fn peer_mic_state_push_status_authenticated_loopback_roundtrip() {
        use base64::Engine;

        let listener = TcpListener::bind("127.0.0.1:0").await.expect("bind");
        let port = listener.local_addr().unwrap().port();
        let tok = derive_auth_token("nd-mic-test", "mic-secret-456");
        let tmp = std::env::temp_dir().join(format!("nd-peer-mic-{}", rand::random::<u32>()));
        let store = Arc::new(HostAccessStore::load_or_create(tmp.join("host_access.json")));
        store.set_require_same_account_password(false);
        let remote_mic = Arc::new(crate::remote_mic::RemoteMicManager::new());

        let hooks = PeerServerHooks {
            host_access: store,
            state_dir: tmp.clone(),
            cert_authorizer: None,
            cert_revoker: None,
            lan_discovery: None,
            pty: Arc::new(crate::pty_terminal::PtyManager::new()),
            remote_mic: Arc::clone(&remote_mic),
            updater: nodedeck_core::updater::UpdateManager::new(),
        quit_trigger: None,
        host_name_provider: None,
        };
        let auth_ref = Arc::new(Mutex::new(tok.clone()));
        let srv = tokio::spawn(async move {
            loop {
                let Ok((s, addr)) = listener.accept().await else { break };
                let t = Arc::clone(&auth_ref);
                let hk = hooks.clone();
                tokio::spawn(async move {
                    let _ = handle_peer_conn(s, addr, t, hk).await;
                });
            }
        });

        // 1. Wrong auth token must be rejected
        assert!(peer_mic_status_on_port("127.0.0.1", port, "bad-token", "").await.is_err());

        // 2. Initial status is inactive
        let st0 = peer_mic_status_on_port("127.0.0.1", port, &tok, "").await.unwrap();
        assert_eq!(st0["ok"].as_bool(), Some(true));
        assert_eq!(st0["active"].as_bool(), Some(false));
        assert_eq!(st0["packets_rx"].as_u64(), Some(0));

        // 3. Pushing while inactive must fail cleanly (409)
        let pcm = crate::remote_mic::generate_test_sine_pcm16le(48_000, 20, 440.0, 0.5);
        let pcm_b64 = base64::engine::general_purpose::STANDARD.encode(&pcm);
        assert!(peer_mic_push_on_port("127.0.0.1", port, &tok, "", 1, &pcm_b64, 48_000).await.is_err());

        // 4. Enable receiver via POST /peer/v1/mic/state
        let opened = peer_mic_set_state_on_port("127.0.0.1", port, &tok, "", true, 48_000, 1)
            .await
            .expect("mic state enable");
        assert_eq!(opened["ok"].as_bool(), Some(true));
        assert_eq!(opened["active"].as_bool(), Some(true));
        assert_eq!(opened["sample_rate"].as_u64(), Some(48_000));
        assert_eq!(opened["sink_name"].as_str(), Some("buffer"));

        // 5. Push two authenticated PCM16LE frames and verify level + counters
        let p1 = peer_mic_push_on_port("127.0.0.1", port, &tok, "", 1, &pcm_b64, 48_000)
            .await
            .expect("push 1");
        assert_eq!(p1["ok"].as_bool(), Some(true));
        assert_eq!(p1["packets_rx"].as_u64(), Some(1));
        let lvl1 = p1["level"].as_f64().unwrap();
        assert!(lvl1 > 0.30 && lvl1 < 0.40, "unexpected RMS level: {lvl1}");

        let p2 = peer_mic_push_on_port("127.0.0.1", port, &tok, "", 2, &pcm_b64, 48_000)
            .await
            .expect("push 2");
        assert_eq!(p2["packets_rx"].as_u64(), Some(2));
        assert_eq!(p2["bytes_rx"].as_u64(), Some((pcm.len() * 2) as u64));

        // 6. GET /peer/v1/mic/status reflects live counters & buffered samples
        let st1 = peer_mic_status_on_port("127.0.0.1", port, &tok, "").await.unwrap();
        assert_eq!(st1["active"].as_bool(), Some(true));
        assert_eq!(st1["packets_rx"].as_u64(), Some(2));
        assert_eq!(st1["bytes_rx"].as_u64(), Some((pcm.len() * 2) as u64));
        assert_eq!(st1["buffered_samples"].as_u64(), Some(960 * 2));

        // 7. Close receiver via POST /peer/v1/mic/state (enabled: false)
        let closed = peer_mic_set_state_on_port("127.0.0.1", port, &tok, "", false, 48_000, 1)
            .await
            .expect("mic state disable");
        assert_eq!(closed["active"].as_bool(), Some(false));

        let _ = std::fs::remove_dir_all(&tmp);
        srv.abort();
    }

    #[tokio::test]
    async fn peer_remote_update_endpoints_enforce_auth_and_report_version() {
        let tok = derive_auth_token("upd-rust-net", "upd-rust-sec");
        let tmp = std::env::temp_dir().join(format!("nd-rust-upd-{}", rand::random::<u64>()));
        let host_access = Arc::new(HostAccessStore::load_or_create(tmp.join("host_access.json")));
        host_access.set_require_same_account_password(true);
        let pwd = host_access.current_password();

        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let port = listener.local_addr().unwrap().port();
        let tok_srv = Arc::new(Mutex::new(tok.clone()));
        let hooks = PeerServerHooks {
            host_access: Arc::clone(&host_access),
            state_dir: tmp.clone(),
            cert_authorizer: Some(Arc::new(|_, _, _| true)),
            cert_revoker: Some(Arc::new(|_| {})),
            lan_discovery: None,
            pty: Arc::new(crate::pty_terminal::PtyManager::new()),
            remote_mic: Arc::new(crate::remote_mic::RemoteMicManager::new()),
            updater: nodedeck_core::updater::UpdateManager::new(),
            quit_trigger: None,
            host_name_provider: None,
        };
        let srv = tokio::spawn(async move {
            loop {
                let Ok((stream, peer_addr)) = listener.accept().await else { break };
                let t = Arc::clone(&tok_srv);
                let hk = hooks.clone();
                tokio::spawn(async move {
                    let _ = handle_peer_conn(stream, peer_addr, t, hk).await;
                });
            }
        });

        let ping = peer_ping_status_on_port("127.0.0.1", port, &tok, "").await;
        assert!(ping.reachable);
        assert!(ping.remote_update_supported);
        assert!(!ping.app_version.is_empty());

        // Unauthorized call must fail
        assert!(peer_update_status_on_port("127.0.0.1", port, &tok, "").await.is_err());

        // Authorize with password and query status + cancel
        let auth = peer_authorize_on_port(
            "127.0.0.1", port, &tok, &pwd, "upd-cli", "UpdPC", "uid-u", "PEM", false,
        )
        .await;
        assert!(auth.ok);
        let st = peer_update_status_on_port("127.0.0.1", port, &tok, &auth.client_token)
            .await
            .expect("authorized update status");
        assert_eq!(st["ok"].as_bool(), Some(true));
        assert!(st["update"]["current_version"].as_str().map(|s| !s.is_empty()).unwrap_or(false));

        let cancelled = peer_update_cancel_on_port("127.0.0.1", port, &tok, &auth.client_token)
            .await
            .expect("authorized update cancel");
        assert_eq!(cancelled["ok"].as_bool(), Some(true));

        let _ = std::fs::remove_dir_all(&tmp);
        srv.abort();
    }
}
