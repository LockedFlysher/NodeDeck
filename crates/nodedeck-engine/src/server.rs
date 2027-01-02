use anyhow::Result;
use serde_json::{json, Value};
use std::sync::Arc;
use std::time::Duration;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpListener, TcpStream};

use crate::app_state::{AppState, HostRecord};
use crate::display_privacy::{self, VirtualDisplayRequest};
use crate::mounts::{self, FolderMountConfig};
use crate::ssh_ops::{self, PortForwardRule, RemoteEncoderProfile};

const HEADLESS_INDEX_HTML: &str = "<!doctype html><html><head><meta charset=\"utf-8\"><title>NodeDeck Engine</title></head><body><h1>NodeDeck Engine Running</h1><p>Use the NodeDeck desktop UI or authenticated /api/* endpoints.</p></body></html>";

async fn handle_host_update_api(
    state: &Arc<AppState>,
    action: &str,
    host_id: String,
) -> Result<Value> {
    if host_id.is_empty() {
        anyhow::bail!("host_id is required");
    }
    if is_self_pty_target(state, &host_id) {
        return match action {
            "status" => {
                let upd = state.updater.snapshot();
                Ok(json!({
                    "ok": true, "local": true, "host_id": host_id,
                    "host_version": upd.current_version, "platform": upd.platform, "update": upd,
                }))
            }
            "check" => {
                let upd = state.updater.check_latest(true).await?;
                Ok(json!({
                    "ok": true, "local": true, "host_id": host_id,
                    "host_version": upd.current_version, "platform": upd.platform, "update": upd,
                }))
            }
            "install" => {
                let st_quit = Arc::clone(state);
                state
                    .updater
                    .start_download_and_install(move || st_quit.trigger_app_quit())
                    .await?;
                let upd = state.updater.snapshot();
                Ok(json!({
                    "ok": true, "local": true, "host_id": host_id, "started": true, "update": upd,
                }))
            }
            "cancel" => {
                state.updater.cancel_download();
                let upd = state.updater.snapshot();
                Ok(json!({ "ok": true, "local": true, "host_id": host_id, "update": upd }))
            }
            _ => anyhow::bail!("Unknown update action: {action}"),
        };
    }
    let peer_ip = state
        .resolved_peer_address(&host_id)
        .ok_or_else(|| anyhow::anyhow!("找不到目标主机地址"))?;
    let peer_tok = state.peer_auth_token_for_host(&host_id, &peer_ip);
    let mut client_tok = state.client_token_for_host(&host_id, &peer_ip);
    if !peer_tok.is_empty() && client_tok.is_empty() {
        if let Some((tok, _)) = state
            .ensure_same_account_auto_auth(&host_id, &peer_ip, &peer_tok)
            .await
        {
            client_tok = tok;
        }
    }
    let res = match action {
        "status" => crate::peer_fs::peer_update_status(&peer_ip, &peer_tok, &client_tok).await,
        "check" => crate::peer_fs::peer_update_check(&peer_ip, &peer_tok, &client_tok).await,
        "install" => crate::peer_fs::peer_update_install(&peer_ip, &peer_tok, &client_tok).await,
        "cancel" => crate::peer_fs::peer_update_cancel(&peer_ip, &peer_tok, &client_tok).await,
        _ => anyhow::bail!("Unknown update action: {action}"),
    };
    match res {
        Ok(val) => Ok(val),
        Err(e) => {
            let msg = e.to_string();
            if let Some(rest) = msg.strip_prefix("[REMOTE_UPDATE_UNSUPPORTED] ") {
                return Ok(json!({
                    "ok": false,
                    "code": "REMOTE_UPDATE_UNSUPPORTED",
                    "error": rest,
                }));
            }
            Err(e)
        }
    }
}

pub async fn start_http_api(state: Arc<AppState>) -> Result<u16> {
    let (port, _token) = start_http_api_with_options(state, 0, None).await?;
    Ok(port)
}

pub async fn start_http_api_with_options(
    state: Arc<AppState>,
    bind_port: u16,
    legacy_index_html: Option<&'static str>,
) -> Result<(u16, String)> {
    let listener = TcpListener::bind(("127.0.0.1", bind_port)).await?;
    let port = listener.local_addr()?.port();
    let ui_token = Arc::new(nodedeck_core::platform::generate_secure_hex_token(32));
    let token_path = state.state_dir.join("ui-token.txt");
    let _ = nodedeck_core::platform::secure_write_file(&token_path, ui_token.as_bytes());
    let token_ret = (*ui_token).clone();

    tokio::spawn(async move {
        loop {
            let Ok((stream, _)) = listener.accept().await else {
                continue;
            };
            let st = Arc::clone(&state);
            let tok = Arc::clone(&ui_token);
            tokio::spawn(async move {
                let _ = handle_conn(stream, st, port, tok, legacy_index_html).await;
            });
        }
    });

    Ok((port, token_ret))
}

fn is_allowed_loopback_host(host: &str, port: u16) -> bool {
    let h = host.trim().to_ascii_lowercase();
    if h.is_empty() {
        return false;
    }
    h == format!("127.0.0.1:{port}")
        || h == format!("localhost:{port}")
        || h == format!("[::1]:{port}")
        || h == "127.0.0.1"
        || h == "localhost"
        || h == "[::1]"
}

fn is_allowed_loopback_origin(origin: &str, port: u16) -> bool {
    let o = origin.trim().trim_end_matches('/').to_ascii_lowercase();
    o == format!("http://127.0.0.1:{port}")
        || o == format!("http://localhost:{port}")
        || o == format!("http://[::1]:{port}")
}

fn is_allowed_loopback_referer(referer: &str, port: u16) -> bool {
    let r = referer.trim().to_ascii_lowercase();
    r == format!("http://127.0.0.1:{port}")
        || r.starts_with(&format!("http://127.0.0.1:{port}/"))
        || r == format!("http://localhost:{port}")
        || r.starts_with(&format!("http://localhost:{port}/"))
        || r == format!("http://[::1]:{port}")
        || r.starts_with(&format!("http://[::1]:{port}/"))
}

fn extract_query_param(query: &str, key: &str) -> Option<String> {
    for pair in query.split('&') {
        if pair.is_empty() {
            continue;
        }
        let (k, v) = pair.split_once('=').unwrap_or((pair, ""));
        if k == key {
            return Some(percent_decode_query(v));
        }
    }
    None
}

fn percent_decode_query(input: &str) -> String {
    let bytes = input.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%' && i + 2 < bytes.len() {
            if let (Some(a), Some(b)) = (
                (bytes[i + 1] as char).to_digit(16),
                (bytes[i + 2] as char).to_digit(16),
            ) {
                out.push(((a << 4) | b) as u8);
                i += 3;
                continue;
            }
        } else if bytes[i] == b'+' {
            out.push(b' ');
            i += 1;
            continue;
        }
        out.push(bytes[i]);
        i += 1;
    }
    String::from_utf8(out).unwrap_or_else(|_| input.to_string())
}

fn render_authenticated_index_html(base_html: &str, ui_token: &str) -> String {
    let bootstrap = format!(
        "<script>(function(){{const t={:?};window.__NODEDECK_UI_TOKEN__=t;const origFetch=window.fetch.bind(window);window.fetch=function(input,init){{try{{const u=typeof input==='string'?input:(input&&input.url?input.url:'');if(u.startsWith('/api/')||u.startsWith(window.location.origin+'/api/')){{init=Object.assign({{}},init||{{}});const h=new Headers(init.headers||(typeof Request!=='undefined'&&input instanceof Request?input.headers:undefined));h.set('X-NodeDeck-UI-Token',t);init.headers=h;}}}}catch(_){{}}return origFetch(input,init);}};}})();</script>",
        ui_token
    );
    if let Some(idx) = base_html.find("<head>") {
        let insert_at = idx + "<head>".len();
        let mut out = String::with_capacity(base_html.len() + bootstrap.len() + 2);
        out.push_str(&base_html[..insert_at]);
        out.push('\n');
        out.push_str(&bootstrap);
        out.push_str(&base_html[insert_at..]);
        out
    } else {
        format!("{bootstrap}{base_html}")
    }
}

async fn handle_conn(
    mut stream: TcpStream,
    state: Arc<AppState>,
    bound_port: u16,
    ui_token: Arc<String>,
    legacy_index_html: Option<&'static str>,
) -> Result<()> {
    let mut buf = Vec::with_capacity(8192);
    let mut tmp = [0u8; 4096];
    let header_end;
    loop {
        let n = stream.read(&mut tmp).await?;
        if n == 0 {
            return Ok(());
        }
        buf.extend_from_slice(&tmp[..n]);
        if let Some(pos) = find_subsequence(&buf, b"\r\n\r\n") {
            header_end = pos + 4;
            break;
        }
        if buf.len() > 64 * 1024 {
            return Ok(());
        }
    }

    let header_str = String::from_utf8_lossy(&buf[..header_end]);
    let mut lines = header_str.lines();
    let req_line = lines.next().unwrap_or("");
    let mut parts = req_line.split_whitespace();
    let method = parts.next().unwrap_or("GET");
    let raw_path = parts.next().unwrap_or("/");
    let (path, query) = raw_path.split_once('?').unwrap_or((raw_path, ""));

    let mut content_len: usize = 0;
    let mut host_hdr: Option<String> = None;
    let mut origin_hdr: Option<String> = None;
    let mut referer_hdr: Option<String> = None;
    let mut token_hdr: Option<String> = None;
    for line in lines {
        if let Some((k, v)) = line.split_once(':') {
            let key = k.trim();
            let val = v.trim();
            if key.eq_ignore_ascii_case("content-length") {
                content_len = val.parse().unwrap_or(0);
            } else if key.eq_ignore_ascii_case("host") {
                host_hdr = Some(val.to_string());
            } else if key.eq_ignore_ascii_case("origin") {
                origin_hdr = Some(val.to_string());
            } else if key.eq_ignore_ascii_case("referer") {
                referer_hdr = Some(val.to_string());
            } else if key.eq_ignore_ascii_case("x-nodedeck-ui-token") {
                token_hdr = Some(val.to_string());
            }
        }
    }
    content_len = content_len.min(32 * 1024 * 1024);

    // Tailscale LocalAPI pattern: strict Host + Origin/Referer validation blocks DNS rebinding & cross-site CSRF.
    if !is_allowed_loopback_host(host_hdr.as_deref().unwrap_or(""), bound_port) {
        let bytes = serde_json::to_vec(&json!({ "ok": false, "error": "Forbidden: invalid Host header" }))?;
        write_response(&mut stream, 403, "application/json; charset=utf-8", &bytes).await?;
        return Ok(());
    }
    if let Some(ref origin) = origin_hdr {
        if !is_allowed_loopback_origin(origin, bound_port) {
            let bytes = serde_json::to_vec(&json!({ "ok": false, "error": "Forbidden: cross-origin request rejected" }))?;
            write_response(&mut stream, 403, "application/json; charset=utf-8", &bytes).await?;
            return Ok(());
        }
    }
    if let Some(ref referer) = referer_hdr {
        if !is_allowed_loopback_referer(referer, bound_port) {
            let bytes = serde_json::to_vec(&json!({ "ok": false, "error": "Forbidden: external Referer rejected" }))?;
            write_response(&mut stream, 403, "application/json; charset=utf-8", &bytes).await?;
            return Ok(());
        }
    }
    if method.eq_ignore_ascii_case("OPTIONS") {
        let bytes = serde_json::to_vec(&json!({ "ok": false, "error": "Forbidden: CORS preflight not allowed" }))?;
        write_response(&mut stream, 403, "application/json; charset=utf-8", &bytes).await?;
        return Ok(());
    }

    let mut body = buf[header_end..].to_vec();
    while body.len() < content_len {
        let n = stream.read(&mut tmp).await?;
        if n == 0 {
            break;
        }
        body.extend_from_slice(&tmp[..n]);
    }
    body.truncate(content_len);

    if method == "GET" && (path == "/" || path == "/index.html") {
        let html = render_authenticated_index_html(
            legacy_index_html.unwrap_or(HEADLESS_INDEX_HTML),
            &ui_token,
        );
        write_response(&mut stream, 200, "text/html; charset=utf-8", html.as_bytes()).await?;
        return Ok(());
    }

    // Syncthing CSRF/API-Key pattern: every /api/* endpoint requires the per-launch CSPRNG token.
    // SSE (`GET /api/events`) additionally accepts `?token=` query param because browser EventSource cannot set headers.
    let query_tok = if method == "GET" && path == "/api/events" {
        extract_query_param(query, "token")
    } else {
        None
    };
    let provided = token_hdr
        .as_deref()
        .filter(|s| !s.is_empty())
        .or(query_tok.as_deref())
        .unwrap_or("");
    if !nodedeck_core::platform::constant_time_eq(provided.as_bytes(), ui_token.as_bytes()) {
        let bytes = serde_json::to_vec(&json!({ "ok": false, "error": "Unauthorized: missing or invalid X-NodeDeck-UI-Token" }))?;
        write_response(&mut stream, 401, "application/json; charset=utf-8", &bytes).await?;
        return Ok(());
    }

    // Real-time Server-Sent Events stream for Flutter Desktop / Web UI
    if method == "GET" && path == "/api/events" {
        return handle_sse_stream(stream, state).await;
    }

    let req_json: Value = if body.is_empty() {
        Value::Object(Default::default())
    } else {
        serde_json::from_slice(&body).unwrap_or_else(|_| Value::Object(Default::default()))
    };

    let res = if path.starts_with("/api/lan/") {
        Box::pin(dispatch_lan_api(method, path, req_json, &state)).await
    } else if path.starts_with("/api/pty/") {
        Box::pin(dispatch_pty_api(method, path, req_json, &state)).await
    } else if path.starts_with("/api/stream/") {
        Box::pin(dispatch_stream_api(method, path, req_json, &state)).await
    } else if path.starts_with("/api/hosts/update/") {
        let action = path.strip_prefix("/api/hosts/update/").unwrap_or("");
        let host_id = if action == "status" {
            extract_query_param(query, "host_id")
                .unwrap_or_default()
                .trim()
                .to_string()
        } else {
            req_json["host_id"].as_str().unwrap_or("").trim().to_string()
        };
        Box::pin(handle_host_update_api(&state, action, host_id)).await
    } else {
        Box::pin(dispatch_api(method, path, query, req_json, &state)).await
    };
    match res {
        Ok(val) => {
            let bytes = serde_json::to_vec(&val)?;
            write_response(&mut stream, 200, "application/json; charset=utf-8", &bytes).await?;
        }
        Err(err) => {
            let bytes = serde_json::to_vec(&json!({ "ok": false, "error": err.to_string() }))?;
            write_response(&mut stream, 400, "application/json; charset=utf-8", &bytes).await?;
        }
    }
    Ok(())
}

async fn handle_sse_stream(mut stream: TcpStream, state: Arc<AppState>) -> Result<()> {
    let header = "HTTP/1.1 200 OK\r\n\
                  Content-Type: text/event-stream; charset=utf-8\r\n\
                  Cache-Control: no-cache, no-store\r\n\
                  X-Frame-Options: DENY\r\n\
                  X-Content-Type-Options: nosniff\r\n\
                  X-Accel-Buffering: no\r\n\
                  Connection: keep-alive\r\n\r\n";
    stream.write_all(header.as_bytes()).await?;
    stream.write_all(b": connected\n\n").await?;
    stream.flush().await?;

    let mut rx = state.events_tx.subscribe();
    let mut keepalive = tokio::time::interval(Duration::from_secs(15));
    keepalive.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
    // Skip immediate first tick
    keepalive.tick().await;

    loop {
        if state.is_shutting_down() {
            break;
        }
        tokio::select! {
            evt = rx.recv() => {
                match evt {
                    Ok(val) => {
                        let event_name = val
                            .get("type")
                            .and_then(|v| v.as_str())
                            .unwrap_or("message");
                        let payload = serde_json::to_string(&val).unwrap_or_else(|_| "{}".to_string());
                        let frame = format!("event: {event_name}\ndata: {payload}\n\n");
                        if stream.write_all(frame.as_bytes()).await.is_err() {
                            break;
                        }
                        if stream.flush().await.is_err() {
                            break;
                        }
                    }
                    Err(tokio::sync::broadcast::error::RecvError::Lagged(_)) => {
                        let frame = "event: state_changed\ndata: {\"type\":\"state_changed\",\"data\":{\"lagged\":true}}\n\n";
                        if stream.write_all(frame.as_bytes()).await.is_err() {
                            break;
                        }
                        let _ = stream.flush().await;
                    }
                    Err(tokio::sync::broadcast::error::RecvError::Closed) => break,
                }
            }
            _ = keepalive.tick() => {
                if stream.write_all(b": ping\n\n").await.is_err() {
                    break;
                }
                if stream.flush().await.is_err() {
                    break;
                }
            }
        }
    }
    Ok(())
}

fn optional_account_creds(state: &AppState) -> Option<(String, String)> {
    let acct = state.account.lock().unwrap();
    acct.as_ref()
        .filter(|a| !a.token.is_empty())
        .map(|a| (a.server_url.clone(), a.token.clone()))
}

fn require_account_creds(state: &AppState, err_msg: &str) -> Result<(String, String)> {
    optional_account_creds(state).ok_or_else(|| anyhow::anyhow!("{err_msg}"))
}

fn inspect_local_permissions(state: &AppState) -> Value {
    #[cfg(target_os = "macos")]
    {
        let _ = state;
        let screen_ok = unsafe { crate::macos_native::nd_macos_check_screen_recording() };
        let ax_ok = unsafe { crate::macos_native::nd_macos_check_accessibility() };
        let ssh_ok = nodedeck_core::platform::macos::is_local_port_open(22);
        let mut last_log_hint: Option<&'static str> = None;
        if let Ok(raw) = std::fs::read_to_string(nodedeck_core::platform::macos::host_log_path()) {
            let tail = if raw.len() > 8192 {
                let mut start = raw.len() - 8192;
                while start < raw.len() && !raw.is_char_boundary(start) {
                    start += 1;
                }
                &raw[start..]
            } else {
                &raw
            };
            if tail.contains("Found H.264 encoder") || tail.contains("Found HEVC encoder") {
                last_log_hint = None;
            } else if tail.contains("No screen capture permission") || tail.contains("TCC") {
                last_log_hint = Some("TCC_DENIED");
            } else if tail.contains("Unable to find display or encoder") {
                last_log_hint = Some("ENCODER_FAILED");
            }
        }
        return json!({
            "ok": true,
            "platform": "macos",
            "screen_recording": screen_ok,
            "accessibility": ax_ok,
            "ssh_remote_login": ssh_ok,
            "last_log_hint": last_log_hint,
        });
    }
    #[cfg(any(target_os = "android", target_os = "ios"))]
    {
        let _ = state;
        return json!({
            "ok": true,
            "supported": false,
            "platform": nodedeck_core::platform::current_platform_name(),
            "screen_recording": false,
            "accessibility": false,
            "ssh_remote_login": false,
            "all_granted": false,
            "last_log_hint": Value::Null,
        });
    }
    #[cfg(not(any(target_os = "macos", target_os = "android", target_os = "ios")))]
    {
        let lh = state.inspect_local_host();
        json!({
            "ok": true,
            "platform": nodedeck_core::platform::current_platform_name(),
            "screen_recording": true,
            "accessibility": true,
            "ssh_remote_login": lh.ssh_running,
            "last_log_hint": Value::Null,
        })
    }
}

async fn dispatch_stream_api(method: &str, path: &str, body: Value, state: &Arc<AppState>) -> Result<Value> {
    match (method, path) {
        ("POST", "/api/stream/start") => {
            let host_id = body["host_id"].as_str().unwrap_or("");
            let app_title = body["app_title"].as_str();
            let force_takeover = body["force_takeover"].as_bool().unwrap_or(false);
            let secondary_display = body["secondary_display"].as_bool().unwrap_or(false);
            let placement = body["placement"].as_str();
            match Box::pin(state.start_stream(host_id, app_title, force_takeover, secondary_display, placement)).await {
                Ok(msg) => {
                    let peer_ip = state.resolved_peer_address(host_id).unwrap_or_default();
                    let keys = state.host_auth_keys(host_id, &peer_ip);
                    let refs: Vec<&str> = keys.iter().map(|s| s.as_str()).collect();
                    let prompt_remember = state.remembered_auth.is_ephemeral_only(&refs);
                    Ok(json!({ "ok": true, "message": msg, "prompt_remember": prompt_remember }))
                }
                Err(e) => {
                    let s = e.to_string();
                    if s.contains("HOST_AUTH_REQUIRED") {
                        Ok(json!({
                            "ok": false,
                            "code": "HOST_AUTH_REQUIRED",
                            "error": "需要输入此主机的访问密码后才能远程控制"
                        }))
                    } else if s.contains("HOST_STREAM_BUSY") {
                        Ok(json!({
                            "ok": false,
                            "code": "HOST_STREAM_BUSY",
                            "error": "该主机当前已有其他设备正在远程控制。同一主机不支持多人同时控制，继续连接将接管当前会话并断开原控制端。"
                        }))
                    } else {
                        Err(e)
                    }
                }
            }
        }

        ("POST", "/api/stream/stop") => {
            state.stop_active_stream().await;
            state.emit_state_changed();
            Ok(json!({ "ok": true, "stopped": true }))
        }

        ("POST", "/api/stream/prepare") => {
            let host_id = body["host_id"].as_str().unwrap_or("").trim();
            if host_id.is_empty() {
                anyhow::bail!("host_id is required");
            }
            let app_title = body["app_title"].as_str();
            let force_takeover = body["force_takeover"].as_bool().unwrap_or(false);
            let secondary_display = body["secondary_display"].as_bool().unwrap_or(false);
            let placement = body["placement"].as_str();
            let display_mode = body["display_mode"].as_str();
            let texture_port = body["texture_port"]
                .as_u64()
                .and_then(|p| u16::try_from(p).ok())
                .filter(|&p| p > 0);
            let texture_token = body["texture_token"]
                .as_str()
                .map(str::trim)
                .filter(|s| !s.is_empty());
            match Box::pin(state.prepare_texture_stream(
                host_id,
                app_title,
                force_takeover,
                secondary_display,
                placement,
                display_mode,
                texture_port,
                texture_token,
            ))
            .await
            {
                Ok(sess) => {
                    state.emit_state_changed();
                    Ok(serde_json::to_value(sess)?)
                }
                Err(e) => {
                    let s = e.to_string();
                    if s.contains("HOST_AUTH_REQUIRED") {
                        Ok(json!({
                            "ok": false,
                            "code": "HOST_AUTH_REQUIRED",
                            "error": "需要输入此主机的访问密码后才能远程控制"
                        }))
                    } else if s.contains("HOST_STREAM_BUSY") {
                        Ok(json!({
                            "ok": false,
                            "code": "HOST_STREAM_BUSY",
                            "error": "该主机当前已有其他设备正在远程控制。同一主机不支持多人同时控制，继续连接将接管当前会话并断开原控制端。"
                        }))
                    } else {
                        Err(e)
                    }
                }
            }
        }

        ("POST", "/api/stream/teardown") => {
            let req_host_id = body["host_id"]
                .as_str()
                .map(str::trim)
                .filter(|s| !s.is_empty());
            let should_stop_stream = match req_host_id {
                None => true,
                Some(hid) => {
                    let active_id = state
                        .active_stream_session
                        .lock()
                        .unwrap()
                        .as_ref()
                        .map(|s| s.host_id.clone());
                    active_id.is_none() || active_id.as_deref() == Some(hid)
                }
            };
            if should_stop_stream {
                state.stop_active_stream().await;
                state.emit_state_changed();
                Ok(json!({ "ok": true, "stopped": true }))
            } else {
                if let Some(hid) = req_host_id {
                    let mic_matches = state
                        .remote_mic
                        .active_sender_target()
                        .map(|t| t.host_id == hid)
                        .unwrap_or(false);
                    if mic_matches {
                        let _ = state.remote_mic.stop().await;
                        state.emit_state_changed();
                    }
                }
                Ok(json!({ "ok": true, "stopped": false }))
            }
        }

        ("POST", "/api/stream/switch-display") => {
            let host_id = body["host_id"].as_str().unwrap_or("");
            let mode = body["mode"].as_str().unwrap_or("");
            let display_id = body["display_id"].as_str();
            let width = body["width"].as_u64().map(|v| v as u32);
            let height = body["height"].as_u64().map(|v| v as u32);
            let fps = body["fps"].as_u64().map(|v| v as u32);
            Box::pin(state.switch_stream_display(host_id, mode, display_id, width, height, fps)).await
        }

        ("POST", "/api/stream/mic/start") => {
            let host_id = body["host_id"].as_str().unwrap_or("");
            let sample_rate = body["sample_rate"]
                .as_u64()
                .unwrap_or(crate::remote_mic::DEFAULT_MIC_SAMPLE_RATE as u64) as u32;
            let channels = body["channels"]
                .as_u64()
                .unwrap_or(crate::remote_mic::DEFAULT_MIC_CHANNELS as u64) as u16;
            let peer_port = body["peer_port"]
                .as_u64()
                .and_then(|p| u16::try_from(p).ok())
                .filter(|&p| p > 0);
            let target = Box::pin(state.resolve_remote_mic_target(
                host_id,
                sample_rate,
                channels,
                peer_port,
            ))
            .await?;
            let st = state.remote_mic.start_sender(target).await?;
            state.emit_state_changed();
            Ok(json!({
                "ok": true,
                "active": st.active,
                "host_id": st.host_id,
                "level": st.level,
                "packets_tx": st.packets_tx,
                "sink_name": st.sink_name,
                "sample_rate": st.sample_rate,
                "channels": st.channels,
                "error": st.error,
            }))
        }

        ("POST", "/api/stream/mic/stop") => {
            let st = state.remote_mic.stop().await;
            state.emit_state_changed();
            Ok(json!({
                "ok": true,
                "active": st.active,
                "host_id": st.host_id,
                "level": st.level,
                "packets_tx": st.packets_tx,
                "sink_name": st.sink_name,
                "error": st.error,
            }))
        }

        ("GET", "/api/stream/mic/status") => {
            let st = state.remote_mic.sender_status();
            Ok(json!({
                "ok": true,
                "active": st.active,
                "host_id": st.host_id,
                "level": st.level,
                "packets_tx": st.packets_tx,
                "sink_name": st.sink_name,
                "error": st.error,
            }))
        }

        #[cfg(any(test, debug_assertions))]
        ("POST", "/api/stream/mic/push-test") => {
            use base64::Engine;
            let sample_rate = crate::remote_mic::clamp_sample_rate(
                body["sample_rate"]
                    .as_u64()
                    .unwrap_or(crate::remote_mic::DEFAULT_MIC_SAMPLE_RATE as u64) as u32,
            );
            let channels = crate::remote_mic::clamp_channels(
                body["channels"]
                    .as_u64()
                    .unwrap_or(crate::remote_mic::DEFAULT_MIC_CHANNELS as u64) as u16,
            );
            let seq = body["seq"].as_u64();
            let pcm_b64 = body["pcm_b64"]
                .as_str()
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(ToString::to_string)
                .unwrap_or_else(|| {
                    let raw = crate::remote_mic::generate_test_sine_pcm16le(sample_rate, 20, 440.0, 0.5);
                    base64::engine::general_purpose::STANDARD.encode(raw)
                });

            let target = if let Some(ip) = body["peer_ip"]
                .as_str()
                .map(str::trim)
                .filter(|s| !s.is_empty())
            {
                let peer_port = body["peer_port"]
                    .as_u64()
                    .and_then(|p| u16::try_from(p).ok())
                    .filter(|&p| p > 0)
                    .unwrap_or(crate::peer_fs::PEER_FILE_AGENT_PORT);
                crate::remote_mic::RemoteMicTarget {
                    host_id: body["host_id"].as_str().unwrap_or("test").to_string(),
                    peer_ip: ip.to_string(),
                    peer_port,
                    peer_token: body["auth_token"].as_str().unwrap_or("").to_string(),
                    client_token: body["client_token"].as_str().unwrap_or("").to_string(),
                    sample_rate,
                    channels,
                }
            } else if let Some(active) = state.remote_mic.active_sender_target() {
                active
            } else {
                let host_id = body["host_id"].as_str().unwrap_or("");
                let peer_port = body["peer_port"]
                    .as_u64()
                    .and_then(|p| u16::try_from(p).ok())
                    .filter(|&p| p > 0);
                Box::pin(state.resolve_remote_mic_target(
                    host_id,
                    sample_rate,
                    channels,
                    peer_port,
                ))
                .await?
            };

            state
                .remote_mic
                .push_test_frame(&target, &pcm_b64, seq)
                .await
        }

        ("POST", "/api/stream/reconnect") => {
            let host_id = body["host_id"].as_str();
            match Box::pin(state.reconnect_stream(host_id)).await {
                Ok((resolved_host_id, msg)) => Ok(json!({
                    "ok": true,
                    "host_id": resolved_host_id,
                    "message": msg,
                })),
                Err(e) => {
                    let s = e.to_string();
                    if s.contains("HOST_AUTH_REQUIRED") {
                        Ok(json!({
                            "ok": false,
                            "code": "HOST_AUTH_REQUIRED",
                            "error": "需要输入此主机的访问密码后才能远程控制"
                        }))
                    } else {
                        Err(e)
                    }
                }
            }
        }

        _ => anyhow::bail!("Unknown API route: {method} {path}"),
    }
}

async fn dispatch_api(method: &str, path: &str, query: &str, body: Value, state: &Arc<AppState>) -> Result<Value> {
    match (method, path) {
        ("GET", "/api/state") => Ok(serde_json::to_value(state.snapshot())?),

        ("GET", "/api/mesh/runtime-config") => Ok(state.mesh_runtime_config()),

        ("POST", "/api/mesh/mobile-status") => {
            let running = body["running"].as_bool().unwrap_or(false);
            let peers: Vec<nodedeck_core::MeshPeerTransport> = body
                .get("peers")
                .cloned()
                .and_then(|v| serde_json::from_value(v).ok())
                .unwrap_or_default();
            let count = peers.len();
            let should_probe = state.update_mobile_mesh_status(running, peers);
            if should_probe {
                let st = Arc::clone(state);
                tokio::spawn(async move {
                    st.probe_all_hosts().await;
                });
            }
            Ok(json!({ "ok": true, "running": running, "peers_count": count, "probe_triggered": should_probe }))
        }

        ("POST", "/api/probe") => {
            let host_id = body["host_id"].as_str().unwrap_or("");
            let snap = Box::pin(state.probe_host(host_id)).await?;
            Ok(json!({ "ok": true, "probe": snap, "state": state.snapshot() }))
        }

        ("POST", "/api/probe_all") => {
            Box::pin(state.probe_all_hosts()).await;
            Ok(json!({ "ok": true, "state": state.snapshot() }))
        }

        ("POST", "/api/hosts/upsert") => {
            let rec: HostRecord = serde_json::from_value(body["host"].clone())?;
            let write_ssh = body["write_ssh_config"].as_bool().unwrap_or(true);
            let saved = state.upsert_host_record(rec, write_ssh);
            state.emit_state_changed();
            Ok(json!({ "ok": true, "host": saved, "state": state.snapshot() }))
        }

        ("POST", "/api/hosts/delete") => {
            let host_id = body["host_id"].as_str().unwrap_or("");
            let cloud_deleted = state.delete_host_with_cloud_sync(host_id).await?;
            state.emit_state_changed();
            Ok(json!({ "ok": true, "cloud_deleted": cloud_deleted, "state": state.snapshot() }))
        }

        ("POST", "/api/hosts/pin") => {
            let host_id = body["host_id"].as_str().unwrap_or("").trim();
            let found = {
                let mut hs = state.hosts.lock().unwrap();
                if let Some(h) = hs.iter_mut().find(|x| x.id == host_id) {
                    h.pinned = !h.pinned;
                    true
                } else {
                    false
                }
            };
            if !found {
                anyhow::bail!("Host not found");
            }
            state.save_hosts();
            state.emit_state_changed();
            Ok(json!({ "ok": true, "state": state.snapshot() }))
        }

        ("POST", "/api/hosts/prefs") => {
            let host_id = body["host_id"].as_str().unwrap_or("").trim();
            let found = {
                let mut hs = state.hosts.lock().unwrap();
                if let Some(h) = hs.iter_mut().find(|x| x.id == host_id) {
                    if let Some(v) = body["resolution"].as_str() { h.resolution = v.into(); }
                    if let Some(v) = body["fps"].as_u64() { h.fps = (v as u32).clamp(30, 240); }
                    if let Some(v) = body["codec"].as_str() { h.codec = v.into(); }
                    if let Some(v) = body["hwaccel"].as_str() { h.hwaccel = v.into(); }
                    if let Some(v) = body["auto_bitrate"].as_bool() { h.auto_bitrate = v; }
                    if let Some(v) = body["custom_bitrate_kbps"].as_u64() { h.custom_bitrate_kbps = (v as u32).clamp(2_000, 150_000); }
                    if let Some(v) = body["clipboard_sync"].as_bool() { h.clipboard_sync = v; }
                    if let Some(v) = body["privacy_screen"].as_bool() { h.privacy_screen = v; }
                    if let Some(v) = body["virtual_display"].as_bool() { h.virtual_display = v; }
                    if let Some(v) = body["match_client_aspect"].as_bool() { h.match_client_aspect = v; }
                    if let Some(v) = body["extend_placement"].as_str() { h.extend_placement = v.into(); }
                    true
                } else {
                    false
                }
            };
            if !found {
                anyhow::bail!("Host not found");
            }
            state.save_hosts();
            state.emit_state_changed();
            Ok(json!({ "ok": true, "state": state.snapshot() }))
        }

        ("GET", "/api/local-host/access-password") => {
            let clients = state.host_access.authorized_clients();
            let list: Vec<Value> = clients
                .iter()
                .map(|c| json!({ "client_id": c.client_id, "device_name": c.device_name, "authorized_at": c.authorized_at }))
                .collect();
            Ok(json!({
                "ok": true,
                "password": state.host_access.current_password(),
                "require_same_account_password": state.host_access.require_same_account_password(),
                "authorized_count": clients.len(),
                "authorized_clients": list,
            }))
        }

        ("POST", "/api/local-host/access-password") => {
            let action = body["action"].as_str().unwrap_or("set");
            let revoke_sunshine_all = || async {
                let api_port = state.inspect_local_host().port.saturating_add(1);
                if nodedeck_core::unpair_all_clients_live(&state.state_dir, api_port).await.is_some() {
                    return;
                }
                let state_file = crate::peer_fs::default_sunshine_state_path(&state.state_dir);
                if let Ok(true) = nodedeck_core::sunshine::revoke_client_certs_from_state(&state_file, None) {
                    let sd = state.state_dir.clone();
                    let _ = tokio::task::spawn_blocking(move || {
                        crate::peer_fs::reload_local_sunshine_if_idle(&sd);
                    })
                    .await;
                }
            };
            match action {
                "set_policy" => {
                    let req = body["require_same_account_password"].as_bool().unwrap_or(false);
                    state.host_access.set_require_same_account_password(req);
                    let clients = state.host_access.authorized_clients();
                    let list: Vec<Value> = clients
                        .iter()
                        .map(|c| {
                            json!({
                                "client_id": c.client_id,
                                "device_name": c.device_name,
                                "authorized_at": c.authorized_at,
                            })
                        })
                        .collect();
                    Ok(json!({
                        "ok": true,
                        "password": state.host_access.current_password(),
                        "require_same_account_password": req,
                        "authorized_count": clients.len(),
                        "authorized_clients": list,
                    }))
                }
                "regenerate" => {
                    let pwd = state.host_access.regenerate_password(true);
                    revoke_sunshine_all().await;
                    Ok(json!({
                        "ok": true,
                        "password": pwd,
                        "require_same_account_password": state.host_access.require_same_account_password(),
                        "authorized_count": 0
                    }))
                }
                "revoke_all" => {
                    state.host_access.revoke_all_clients();
                    revoke_sunshine_all().await;
                    Ok(json!({
                        "ok": true,
                        "password": state.host_access.current_password(),
                        "require_same_account_password": state.host_access.require_same_account_password(),
                        "authorized_count": 0
                    }))
                }
                _ => {
                    let new_pwd = body["password"].as_str().unwrap_or("");
                    if !state.host_access.set_password(new_pwd, true) {
                        anyhow::bail!("密码长度需为 4~64 位");
                    }
                    revoke_sunshine_all().await;
                    Ok(json!({
                        "ok": true,
                        "password": state.host_access.current_password(),
                        "require_same_account_password": state.host_access.require_same_account_password(),
                        "authorized_count": 0
                    }))
                }
            }
        }

        ("POST", "/api/hosts/authorize") => {
            let host_id = body["host_id"].as_str().unwrap_or("");
            let password = body["password"].as_str().unwrap_or("");
            let remember = body["remember"].as_bool().unwrap_or(true);
            let peer_ip = state
                .resolved_peer_address(host_id)
                .ok_or_else(|| anyhow::anyhow!("找不到目标主机地址"))?;
            let peer_tok = state.peer_auth_token_for_host(host_id, &peer_ip);
            let (client_id, device_name) = {
                let acct = state.account.lock().unwrap();
                if let Some(ref a) = *acct {
                    (a.device.device_id.clone(), a.device.device_name.clone())
                } else {
                    let hn = hostname::get()
                        .ok()
                        .and_then(|s| s.into_string().ok())
                        .unwrap_or_else(|| "NodeDeck".into());
                    (hn.clone(), hn)
                }
            };
            let res = crate::peer_fs::peer_authorize(
                &peer_ip,
                &peer_tok,
                password,
                &client_id,
                &device_name,
                &state.identity.unique_id,
                &state.identity.cert_pem,
                remember,
            )
            .await;
            if res.ok && !res.client_token.is_empty() {
                let keys = state.host_auth_keys(host_id, &peer_ip);
                let refs: Vec<&str> = keys.iter().map(|s| s.as_str()).collect();
                if remember {
                    state.remembered_auth.save_remembered(&res.client_token, &refs);
                } else {
                    state.remembered_auth.save_ephemeral(&res.client_token, &refs);
                }
                if res.sunshine_paired {
                    tokio::time::sleep(std::time::Duration::from_millis(350)).await;
                }
            }
            Ok(json!({
                "ok": res.ok,
                "sunshine_paired": res.sunshine_paired,
                "code": res.code,
                "error": res.error,
            }))
        }

        ("POST", "/api/hosts/remember-auth") => {
            let host_id = body["host_id"].as_str().unwrap_or("");
            let peer_ip = state.resolved_peer_address(host_id).unwrap_or_default();
            let peer_tok = state.peer_auth_token_for_host(host_id, &peer_ip);
            let client_tok = state.client_token_for_host(host_id, &peer_ip);
            if client_tok.is_empty() {
                anyhow::bail!("当前没有可记住的已验证会话");
            }
            let promoted = crate::peer_fs::peer_remember_session(&peer_ip, &peer_tok, &client_tok).await;
            let keys = state.host_auth_keys(host_id, &peer_ip);
            let refs: Vec<&str> = keys.iter().map(|s| s.as_str()).collect();
            state.remembered_auth.save_remembered(&client_tok, &refs);
            Ok(json!({ "ok": true, "promoted": promoted }))
        }

        ("POST", "/api/hosts/revoke-session") => {
            let host_id = body["host_id"].as_str().unwrap_or("");
            // Refuse/defer revocation while an active stream or file transfer targets this host
            // so closing File Transfer cannot 403-break stream virtual display teardown.
            if state.has_active_stream_for_host(host_id)
                || state.transfers.has_active_transfers_for_host(host_id)
            {
                return Ok(json!({ "ok": true, "deferred": true }));
            }
            let peer_ip = state.resolved_peer_address(host_id).unwrap_or_default();
            let peer_tok = state.peer_auth_token_for_host(host_id, &peer_ip);
            let keys = state.host_auth_keys(host_id, &peer_ip);
            let refs: Vec<&str> = keys.iter().map(|s| s.as_str()).collect();
            if state.remembered_auth.is_ephemeral_only(&refs) {
                let client_tok = state.client_token_for_host(host_id, &peer_ip);
                state.remembered_auth.remove_all(&refs);
                if !peer_tok.is_empty() && !client_tok.is_empty() {
                    let _ = crate::peer_fs::peer_revoke_self(&peer_ip, &peer_tok, &client_tok).await;
                }
            }
            Ok(json!({ "ok": true }))
        }

        ("POST", "/api/encoder/read") => {
            let host_id = body["host_id"].as_str().unwrap_or("");
            let status = state.read_remote_encoder(host_id).await?;
            Ok(json!({ "ok": true, "status": status }))
        }

        ("POST", "/api/encoder/save") => {
            let host_id = body["host_id"].as_str().unwrap_or("");
            let profile: RemoteEncoderProfile = serde_json::from_value(body["profile"].clone())?;
            let status = state.save_remote_encoder(host_id, &profile).await?;
            let _ = state.probe_host(host_id).await;
            Ok(json!({ "ok": true, "status": status, "state": state.snapshot() }))
        }

        ("POST", "/api/account/login") => {
            Box::pin(state.account_auth(
                false,
                body["server_url"].as_str().unwrap_or(""),
                body["username"].as_str().unwrap_or(""),
                body["password"].as_str().unwrap_or(""),
                "",
                body["device_name"].as_str().unwrap_or(""),
            ))
            .await?;
            Ok(json!({ "ok": true, "state": state.snapshot() }))
        }

        ("POST", "/api/account/register") => {
            Box::pin(state.account_auth(
                true,
                body["server_url"].as_str().unwrap_or(""),
                body["username"].as_str().unwrap_or(""),
                body["password"].as_str().unwrap_or(""),
                body["invite_code"].as_str().unwrap_or(""),
                body["device_name"].as_str().unwrap_or(""),
            ))
            .await?;
            Ok(json!({ "ok": true, "state": state.snapshot() }))
        }

        ("POST", "/api/account/logout") => {
            Box::pin(state.logout()).await;
            Ok(json!({ "ok": true, "state": state.snapshot() }))
        }

        ("POST", "/api/account/sync") => {
            Box::pin(state.sync_account_now()).await?;
            Ok(json!({ "ok": true, "state": state.snapshot() }))
        }

        // Cross-user secure Co-op Gaming Rooms & Remote Collaboration (works for both logged-in users and accountless Guests!)
        ("GET", "/api/rooms") => {
            let acct_opt = optional_account_creds(state);

            // Refresh accountless guest session (if any) & account room list FIRST — never block on
            // spawning easytier-cli against an idle/closed room portal (15889) before contacting server!
            let mut guest_room_out: Option<nodedeck_core::CoopRoom> = None;
            if let Some(mut guest) = state.load_guest_room() {
                match state.cp.guest_get_room(&guest.server_url, &guest.guest_token).await {
                    Ok(resp) => {
                        if let Some(r) = resp.room {
                            if r.status == "ended" {
                                state.clear_guest_room();
                            } else {
                                guest.room = r.clone();
                                let _ = state.save_guest_room(&guest);
                                guest_room_out = Some(r);
                            }
                        } else {
                            state.clear_guest_room();
                        }
                    }
                    Err(e) => {
                        let msg = e.to_string();
                        if msg.contains("401") || msg.contains("404") || msg.contains("410") {
                            state.clear_guest_room();
                        } else {
                            guest_room_out = Some(guest.room);
                        }
                    }
                }
            }

            let (logged_in, rooms) = if let Some((server_url, token)) = acct_opt {
                let resp = state.cp.list_rooms(&server_url, &token).await?;
                (true, resp.rooms)
            } else {
                (false, Vec::new())
            };

            let has_active_room = guest_room_out.is_some() || !rooms.is_empty();
            let room_peers = if has_active_room {
                tokio::task::spawn_blocking(|| {
                    // Direct in-process TCP RPC to room EasyTier portal (15889), zero easytier-cli spawn.
                    let portal_open = std::net::TcpStream::connect_timeout(
                        &std::net::SocketAddr::from(([127, 0, 0, 1], 15889)),
                        Duration::from_millis(40),
                    )
                    .is_ok();
                    if !portal_open {
                        return Vec::new();
                    }
                    nodedeck_core::fetch_live_peer_transports_direct(Some(
                        nodedeck_core::ROOM_EASYTIER_RPC_PORTAL,
                    ))
                })
                .await
                .unwrap_or_default()
            } else {
                Vec::new()
            };

            Ok(json!({
                "ok": true,
                "logged_in": logged_in,
                "rooms": rooms,
                "guest_room": guest_room_out,
                "room_peers": room_peers,
            }))
        }

        ("POST", "/api/rooms/create") => {
            let (server_url, token) = require_account_creds(state, "请先登录 NodeDeck 账号后再创建联机房间")?;
            let name = body["name"].as_str().unwrap_or("").trim();
            let game_name = body["game_name"].as_str().unwrap_or("Minecraft").trim();
            let password = body["password"].as_str().unwrap_or("");
            let ports: Vec<nodedeck_core::RoomPortRule> = serde_json::from_value(
                body.get("exposed_ports").cloned().unwrap_or_else(|| json!([])),
            )
            .unwrap_or_default();
            let res = state
                .cp
                .create_room(&server_url, &token, name, game_name, password, &ports)
                .await?;
            let _ = state.sync_account_now().await;
            state.ensure_mesh_daemon_running();
            Ok(json!({ "ok": true, "room": res.room }))
        }

        ("POST", "/api/rooms/join") => {
            let (server_url, token) = require_account_creds(state, "请先登录 NodeDeck 账号后再加入联机房间")?;
            let raw_input = body["room_code"].as_str().unwrap_or("").trim();
            let parsed = nodedeck_core::parse_nodedeck_invite(raw_input);
            let room_code = parsed
                .as_ref()
                .map(|p| p.code.as_str())
                .unwrap_or(raw_input);
            let password = body["password"].as_str().unwrap_or("");
            let res = state.cp.join_room(&server_url, &token, room_code, password).await?;
            let _ = state.sync_account_now().await;
            state.ensure_mesh_daemon_running();
            Ok(json!({ "ok": true, "room": res.room }))
        }

        ("POST", "/api/rooms/activate") => {
            let (server_url, token) = require_account_creds(state, "未登录账号")?;
            let room_id = body["room_id"].as_str().unwrap_or("");
            let res = state.cp.activate_room(&server_url, &token, room_id).await?;
            let _ = state.sync_account_now().await;
            state.ensure_mesh_daemon_running();
            Ok(json!({ "ok": true, "room": res.room }))
        }

        ("POST", "/api/rooms/deactivate") => {
            let (server_url, token) = require_account_creds(state, "未登录账号")?;
            let room_id = body["room_id"].as_str().unwrap_or("");
            state.room_voice.stop();
            let res = state.cp.deactivate_room(&server_url, &token, room_id).await?;
            let _ = state.sync_account_now().await;
            Ok(json!({ "ok": true, "room": res.room }))
        }

        ("POST", "/api/rooms/ports") => {
            let (server_url, token) = require_account_creds(state, "未登录账号")?;
            let room_id = body["room_id"].as_str().unwrap_or("");
            let game_name = body["game_name"].as_str();
            let ports: Vec<nodedeck_core::RoomPortRule> = serde_json::from_value(
                body.get("exposed_ports").cloned().unwrap_or_else(|| json!([])),
            )
            .map_err(|e| anyhow::anyhow!("Invalid exposed_ports payload: {e}"))?;
            let res = state
                .cp
                .update_room_ports(&server_url, &token, room_id, game_name, &ports)
                .await?;
            let _ = state.sync_account_now().await;
            Ok(json!({ "ok": true, "room": res.room }))
        }

        ("POST", "/api/rooms/transfer-host") => {
            let (server_url, token) = require_account_creds(state, "未登录账号")?;
            let room_id = body["room_id"].as_str().unwrap_or("");
            let user_id = body["user_id"].as_i64().unwrap_or(0);
            let device_id = body["device_id"].as_str().unwrap_or("");
            let res = state
                .cp
                .transfer_room_host(&server_url, &token, room_id, user_id, device_id)
                .await?;
            Ok(json!({ "ok": true, "room": res.room }))
        }

        ("POST", "/api/rooms/kick") => {
            let (server_url, token) = require_account_creds(state, "未登录账号")?;
            let room_id = body["room_id"].as_str().unwrap_or("");
            let user_id = body["user_id"].as_i64().unwrap_or(0);
            let device_id = body["device_id"].as_str().unwrap_or("");
            let guest_id = body["guest_id"].as_i64().unwrap_or(0);
            let res = state
                .cp
                .kick_room_member(&server_url, &token, room_id, user_id, guest_id, device_id)
                .await?;
            Ok(json!({ "ok": true, "secret_rotated": res.secret_rotated, "room": res.room }))
        }

        ("POST", "/api/rooms/leave") => {
            let (server_url, token) = require_account_creds(state, "未登录账号")?;
            let room_id = body["room_id"].as_str().unwrap_or("");
            state.room_voice.stop();
            let res = state.cp.leave_room(&server_url, &token, room_id).await?;
            let _ = state.sync_account_now().await;
            Ok(res)
        }

        ("POST", "/api/rooms/delete") => {
            let (server_url, token) = require_account_creds(state, "未登录账号")?;
            let room_id = body["room_id"].as_str().unwrap_or("");
            state.room_voice.stop();
            let res = state.cp.delete_room(&server_url, &token, room_id).await?;
            let _ = state.sync_account_now().await;
            Ok(res)
        }

        // Deep link handler (`nodedeck://collab?...`, `nodedeck://room?...`, or `[nodedeck][...]` text)
        ("POST", "/api/deeplink") => {
            let raw = body["url"].as_str().unwrap_or("").trim();
            if let Some(parsed) = state.enqueue_deeplink(raw) {
                Ok(json!({ "ok": true, "invite": parsed }))
            } else {
                state.trigger_window_show();
                anyhow::bail!("无法识别 NodeDeck 邀请链接或邀请码")
            }
        }

        ("GET", "/api/deeplink/pending") => {
            let invite = state.take_pending_deeplink();
            Ok(json!({ "ok": true, "invite": invite }))
        }

        // Accountless Guest Join for Cross-User Multiplayer Co-op Game Rooms
        ("POST", "/api/rooms/guest-join") => {
            let raw_code = body["room_code"].as_str().unwrap_or("").trim();
            let parsed = nodedeck_core::parse_nodedeck_invite(raw_code);
            let room_code = parsed
                .as_ref()
                .map(|p| p.code.clone())
                .unwrap_or_else(|| raw_code.to_ascii_uppercase());
            let server_url = body["server_url"]
                .as_str()
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(ToString::to_string)
                .or_else(|| parsed.as_ref().map(|p| p.server_url.clone()).filter(|s| !s.is_empty()))
                .unwrap_or_else(|| state.default_control_plane_url());
            let password = body["password"].as_str().unwrap_or("");
            let guest_name = body["guest_name"]
                .as_str()
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .unwrap_or("访客");
            let device_name = state.local_device_name();
            let device_id = format!("guest-{}", state.identity.unique_id);
            let res = state
                .cp
                .guest_join_room(
                    &server_url,
                    &room_code,
                    password,
                    guest_name,
                    &device_id,
                    &device_name,
                    nodedeck_core::platform::current_platform_name(),
                )
                .await?;
            let room = res.room.ok_or_else(|| anyhow::anyhow!("服务器未返回房间信息"))?;
            let guest_sess = nodedeck_core::GuestRoomSession {
                server_url: server_url.clone(),
                guest_token: res.guest_token.clone(),
                device_name,
                room: room.clone(),
            };
            state.save_guest_room(&guest_sess)?;
            state.ensure_mesh_daemon_running();
            Ok(json!({ "ok": true, "guest_token": res.guest_token, "room": room }))
        }

        ("POST", "/api/guest/room/leave") => {
            state.room_voice.stop();
            if let Some(guest) = state.load_guest_room() {
                let _ = state
                    .cp
                    .guest_leave_room(&guest.server_url, &guest.guest_token)
                    .await;
            }
            state.clear_guest_room();
            Ok(json!({ "ok": true }))
        }

        // Cross-User Remote Collaboration (Initiator MUST be logged in; Collaborator can be Guest or Logged-in!)
        ("POST", "/api/collab/create") => {
            #[cfg(any(target_os = "android", target_os = "ios"))]
            {
                anyhow::bail!("Remote Assist hosting is only supported on Desktop (macOS / Windows / Linux)");
            }
            let (server_url, token) = require_account_creds(state, "发起远程协作必须先登录 NodeDeck 账号")?;
            let title = body["title"].as_str().unwrap_or("").trim();
            let http_port = state.ensure_local_host_for_collab();
            let res = state
                .cp
                .create_collab(&server_url, &token, title, http_port)
                .await?;
            let _ = state.sync_account_now().await;
            state.ensure_mesh_daemon_running();
            Ok(json!({
                "ok": true,
                "invite_code": res.invite_code,
                "share_url": res.share_url,
                "share_text": res.share_text,
                "room": res.room,
            }))
        }

        ("POST", "/api/collab/inspect") => {
            let raw = body["input"]
                .as_str()
                .or_else(|| body["code"].as_str())
                .unwrap_or("")
                .trim();
            let parsed = nodedeck_core::parse_nodedeck_invite(raw)
                .ok_or_else(|| anyhow::anyhow!("无法解析邀请内容，请粘贴好友分享的链接、协作口令（如 C-XXXXXXXX）或房间码"))?;
            let server_url = body["server_url"]
                .as_str()
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(ToString::to_string)
                .or_else(|| if parsed.server_url.is_empty() { None } else { Some(parsed.server_url.clone()) })
                .unwrap_or_else(|| state.default_control_plane_url());
            let info = state.cp.inspect_collab(&server_url, &parsed.code).await?;
            Ok(json!({
                "ok": true,
                "parsed": parsed,
                "server_url": server_url,
                "info": info,
            }))
        }

        ("POST", "/api/collab/accept") => {
            let raw = body["input"]
                .as_str()
                .or_else(|| body["invite_code"].as_str())
                .unwrap_or("")
                .trim();
            let parsed = nodedeck_core::parse_nodedeck_invite(raw);
            let invite_code = parsed
                .as_ref()
                .map(|p| p.code.clone())
                .unwrap_or_else(|| raw.to_ascii_uppercase());
            let acct_opt = optional_account_creds(state);
            let server_url = body["server_url"]
                .as_str()
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(ToString::to_string)
                .or_else(|| parsed.as_ref().map(|p| p.server_url.clone()).filter(|s| !s.is_empty()))
                .or_else(|| acct_opt.as_ref().map(|(s, _)| s.clone()))
                .unwrap_or_else(|| state.default_control_plane_url());
            let bearer = acct_opt.as_ref().map(|(_, t)| t.as_str());
            let guest_name = body["guest_name"]
                .as_str()
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .unwrap_or("协作者");
            let device_name = state.local_device_name();
            let device_id = format!("collab-{}", state.identity.unique_id);
            let res = state
                .cp
                .accept_collab(
                    &server_url,
                    bearer,
                    &invite_code,
                    guest_name,
                    &device_id,
                    &device_name,
                    nodedeck_core::platform::current_platform_name(),
                    &state.identity.unique_id,
                    &state.identity.cert_pem,
                )
                .await?;
            let room = res.room.ok_or_else(|| anyhow::anyhow!("服务器未返回协作会话信息"))?;
            if !res.guest_token.is_empty() {
                let guest_sess = nodedeck_core::GuestRoomSession {
                    server_url: server_url.clone(),
                    guest_token: res.guest_token.clone(),
                    device_name,
                    room: room.clone(),
                };
                state.save_guest_room(&guest_sess)?;
            } else {
                let _ = state.sync_account_now().await;
            }
            state.ensure_mesh_daemon_running();
            Ok(json!({
                "ok": true,
                "server_url": server_url,
                "guest_token": res.guest_token,
                "room": room,
            }))
        }

        ("POST", "/api/collab/stream") => {
            // Find the active collab room (either logged-in active_room or guest_room.json)
            let (server_url, bearer_opt, guest_opt, room) = {
                if let Some(guest) = state.load_guest_room() {
                    if guest.room.is_collab() {
                        (
                            guest.server_url.clone(),
                            None,
                            Some(guest.guest_token.clone()),
                            guest.room.clone(),
                        )
                    } else {
                        anyhow::bail!("当前访客会话不是远程协作会话");
                    }
                } else {
                    let acct = state.account.lock().unwrap().clone();
                    let Some(a) = acct.filter(|a| !a.token.is_empty()) else {
                        anyhow::bail!("当前没有已加入的远程协作会话");
                    };
                    let Some(r) = a.active_room.filter(|r| r.is_collab()) else {
                        anyhow::bail!("当前没有活跃的远程协作会话");
                    };
                    (a.server_url, Some(a.token), None, r)
                }
            };
            let msg = state
                .start_collab_stream(&room, server_url, bearer_opt, guest_opt)
                .await?;
            Ok(json!({ "ok": true, "message": msg }))
        }

        ("POST", "/api/collab/end") => {
            let room_id_arg = body["room_id"].as_str().unwrap_or("").trim().to_string();
            // FIRST: stop any active stream and cancel the remote Sunshine session BEFORE
            // tearing down the isolated collab room tunnel!
            state.stop_active_stream().await;
            // Also best-effort cancel Sunshine on the collab host if no local stream session was tracked
            // (e.g. collaborator clicked Disconnect right after window exited).
            if let Some(guest) = state.load_guest_room() {
                if guest.room.is_collab() {
                    let host_ip = guest
                        .room
                        .host
                        .as_ref()
                        .map(|h| h.virtual_ip.clone())
                        .filter(|s| !s.is_empty())
                        .unwrap_or_else(|| {
                            let prefix = guest.room.mesh.subnet.trim_end_matches(".0/24");
                            format!("{prefix}.1")
                        });
                    let http_port = if guest.room.host_sunshine_http_port > 0 {
                        guest.room.host_sunshine_http_port
                    } else {
                        47989
                    };
                    let https_port = http_port.saturating_sub(5).max(1);
                    crate::sunshine::cancel_session(&state.identity, &host_ip, https_port).await;
                }
                let rid = if room_id_arg.is_empty() {
                    guest.room.id.clone()
                } else {
                    room_id_arg.clone()
                };
                let _ = state
                    .cp
                    .end_collab(&guest.server_url, None, Some(&guest.guest_token), &rid)
                    .await;
                state.clear_guest_room();
            }
            // Also try logged-in session if present
            let acct_opt = {
                let acct = state.account.lock().unwrap();
                acct.as_ref()
                    .filter(|a| !a.token.is_empty())
                    .map(|a| {
                        (
                            a.server_url.clone(),
                            a.token.clone(),
                            a.active_room.clone(),
                        )
                    })
            };
            if let Some((server_url, token, active_room)) = acct_opt {
                if let Some(ref ar) = active_room {
                    if ar.is_collab() && ar.my_role != "host" {
                        let host_ip = ar
                            .host
                            .as_ref()
                            .map(|h| h.virtual_ip.clone())
                            .filter(|s| !s.is_empty())
                            .unwrap_or_else(|| {
                                let prefix = ar.mesh.subnet.trim_end_matches(".0/24");
                                format!("{prefix}.1")
                            });
                        let http_port = if ar.host_sunshine_http_port > 0 {
                            ar.host_sunshine_http_port
                        } else {
                            47989
                        };
                        let https_port = http_port.saturating_sub(5).max(1);
                        crate::sunshine::cancel_session(&state.identity, &host_ip, https_port).await;
                    }
                }
                let active_id = active_room.map(|r| r.id).unwrap_or_default();
                let rid = if room_id_arg.is_empty() { active_id } else { room_id_arg };
                if !rid.is_empty() {
                    let _ = state
                        .cp
                        .end_collab(&server_url, Some(&token), None, &rid)
                        .await;
                }
                let _ = state.sync_account_now().await;
            }
            Ok(json!({ "ok": true, "ended": true }))
        }

        ("POST", "/api/host/wake") => {
            let host_id = body["host_id"].as_str().unwrap_or("");
            let msg = state.wake_remote_host(host_id).await?;
            let _ = state.probe_host(host_id).await;
            Ok(json!({ "ok": true, "message": msg, "state": state.snapshot() }))
        }

        ("POST", "/api/local_host/start") => {
            let restart = body["restart"].as_bool().unwrap_or(false);
            let st_arc = Arc::clone(state);
            let st = tokio::task::spawn_blocking(move || st_arc.start_local_host(restart)).await??;
            Ok(json!({ "ok": true, "local_host": st, "state": state.snapshot() }))
        }

        ("POST", "/api/local_host/stop") => {
            let st_arc = Arc::clone(state);
            let st = tokio::task::spawn_blocking(move || st_arc.stop_local_host()).await?;
            Ok(json!({ "ok": true, "local_host": st, "state": state.snapshot() }))
        }

        ("POST", "/api/local_host/config") => {
            let encoder = body["encoder"].as_str().unwrap_or("auto").trim().to_string();
            if encoder.is_empty()
                || encoder.len() > 64
                || !encoder.chars().all(|c| c.is_ascii_alphanumeric() || matches!(c, '_' | '-'))
            {
                anyhow::bail!("Invalid encoder value");
            }
            let port_raw = body["port"].as_u64().unwrap_or(47989);
            if !(1024..=65500).contains(&port_raw) {
                anyhow::bail!("Host port must be between 1024 and 65500");
            }
            let port = port_raw as u16;
            let st_arc = Arc::clone(state);
            let st = tokio::task::spawn_blocking(move || {
                st_arc.save_local_host_config(&encoder, port, true)
            })
            .await??;
            state.emit_state_changed();
            Ok(json!({ "ok": true, "local_host": st, "state": state.snapshot() }))
        }

        ("POST", "/api/local_host/activate_full") => {
            let include_openssh = body["include_openssh"].as_bool().unwrap_or(false);
            let detail = state.activate_full_windows_capabilities(include_openssh).await?;
            Ok(json!({ "ok": true, "detail": detail, "state": state.snapshot() }))
        }

        // User / Guest Profile (Editable Nickname & Avatar)
        ("POST", "/api/account/profile") => {
            let (server_url, token) = require_account_creds(state, "未登录账号")?;
            let display_name = body["display_name"].as_str().unwrap_or("").trim();
            let avatar = body["avatar"].as_str().unwrap_or("").trim();
            let res = state
                .cp
                .update_account_profile(&server_url, &token, display_name, avatar)
                .await?;
            {
                let mut acct = state.account.lock().unwrap();
                if let Some(ref mut a) = *acct {
                    a.user.display_name = display_name.to_string();
                    a.user.avatar = avatar.to_string();
                }
            }
            state.save_account();
            Ok(json!({ "ok": true, "profile": res, "state": state.snapshot() }))
        }

        ("POST", "/api/guest/profile") => {
            let Some(mut guest) = state.load_guest_room() else {
                anyhow::bail!("当前没有活跃的访客房间会话");
            };
            let display_name = body["display_name"].as_str().unwrap_or("").trim();
            let avatar = body["avatar"].as_str().unwrap_or("").trim();
            let res = state
                .cp
                .update_guest_profile(&guest.server_url, &guest.guest_token, display_name, avatar)
                .await?;
            if let Some(room_val) = res.get("room") {
                if let Ok(room) = serde_json::from_value::<nodedeck_core::CoopRoom>(room_val.clone()) {
                    guest.room = room;
                    let _ = state.save_guest_room(&guest);
                }
            }
            Ok(res)
        }

        // Co-op Room P2P UDP Voice Chat (24kHz HD PCM16LE over isolated 10.100.x.0/24 UDP 28445)
        ("POST", "/api/rooms/voice/start") => {
            state.room_voice.start()?;
            let peer_ips: Vec<String> = body["peer_ips"]
                .as_array()
                .map(|arr| {
                    arr.iter()
                        .filter_map(|v| v.as_str().map(ToString::to_string))
                        .collect()
                })
                .unwrap_or_default();
            let display_name = body["display_name"].as_str().unwrap_or("Player").to_string();
            state.room_voice_audio.start(state.room_voice.clone(), peer_ips, display_name);
            let mut status = state.room_voice.status();
            state.room_voice_audio.enrich_status(&mut status);
            Ok(json!({ "ok": true, "voice": status }))
        }

        ("POST", "/api/rooms/voice/stop") => {
            state.room_voice_audio.stop();
            state.room_voice.stop();
            let mut status = state.room_voice.status();
            state.room_voice_audio.enrich_status(&mut status);
            Ok(json!({ "ok": true, "voice": status }))
        }

        ("POST", "/api/rooms/voice/mute") => {
            let muted = body["muted"].as_bool().unwrap_or(false);
            state.room_voice_audio.set_muted(muted);
            let mut status = state.room_voice.status();
            state.room_voice_audio.enrich_status(&mut status);
            Ok(json!({ "ok": true, "voice": status }))
        }

        ("POST", "/api/rooms/voice/tx") => {
            let peer_ips: Vec<String> = body["peer_ips"]
                .as_array()
                .map(|arr| {
                    arr.iter()
                        .filter_map(|v| v.as_str().map(ToString::to_string))
                        .collect()
                })
                .unwrap_or_default();
            let display_name = body["display_name"].as_str().unwrap_or("Player");
            state.room_voice_audio.update_peers(peer_ips.clone(), display_name.to_string());
            let speaking = body["speaking"].as_bool().unwrap_or(false);
            let level = body["level"].as_u64().unwrap_or(0).min(255) as u8;
            let codec = body["codec"].as_u64().unwrap_or(2) as u8;
            let frames_b64: Vec<String> = body["frames_b64"]
                .as_array()
                .map(|arr| {
                    arr.iter()
                        .filter_map(|v| v.as_str().map(ToString::to_string))
                        .collect()
                })
                .unwrap_or_default();
            let (rx_frames, mut status) = if !frames_b64.is_empty() || speaking {
                state.room_voice.send_frames_and_poll_codec(
                    &peer_ips,
                    display_name,
                    speaking,
                    level,
                    codec,
                    &frames_b64,
                )
            } else {
                state.room_voice.update_allowed_peers(&peer_ips);
                (Vec::new(), state.room_voice.status())
            };
            state.room_voice_audio.enrich_status(&mut status);
            Ok(json!({
                "ok": true,
                "rx_frames": rx_frames,
                "voice": status,
            }))
        }

        ("POST", "/api/settings") => {
            {
                let mut s = state.settings.lock().unwrap();
                if let Some(v) = body["language"].as_str() { s.language = v.into(); }
                if let Some(v) = body["mesh_routing_mode"].as_str() { s.mesh_routing_mode = v.into(); }
                if let Some(v) = body["accepted_terms_version"].as_str() { s.accepted_terms_version = v.into(); }
                if let Some(v) = body["auto_lock_on_disconnect"].as_bool() { s.auto_lock_on_disconnect = v; }
                if let Some(v) = body["auto_start_host"].as_bool() { s.auto_start_host = v; }
                if let Some(v) = body["theme"].as_str() {
                    if matches!(v, "system" | "light" | "dark") {
                        s.theme = v.into();
                    }
                }
            }
            let launch_opt = body.get("launch_at_login").and_then(|v| v.as_bool());
            let silent_opt = body.get("silent_start").and_then(|v| v.as_bool());
            if launch_opt.is_some() || silent_opt.is_some() {
                state.apply_startup_settings(launch_opt, silent_opt)?;
            } else {
                state.save_settings();
            }
            state.emit_state_changed();
            Ok(json!({ "ok": true, "state": state.snapshot() }))
        }

        ("POST", "/api/app/quit") => {
            state.trigger_app_quit();
            Ok(json!({ "ok": true }))
        }

        ("POST", "/api/ops/terminal") => {
            let host_id = body["host_id"].as_str().unwrap_or("");
            let target = state.resolved_ssh_target(host_id)?;
            ssh_ops::open_ssh_terminal(&target)?;
            Ok(json!({ "ok": true }))
        }

        ("POST", "/api/ops/vscode") => {
            let host_id = body["host_id"].as_str().unwrap_or("");
            let remote_path = body["remote_path"].as_str().unwrap_or("/home");
            let alias = {
                let mut hs = state.hosts.lock().unwrap();
                let h = hs
                    .iter_mut()
                    .find(|x| x.id == host_id)
                    .ok_or_else(|| anyhow::anyhow!("Host not found"))?;
                if !remote_path.is_empty() && !h.recent_vscode_paths.contains(&remote_path.to_string()) {
                    h.recent_vscode_paths.insert(0, remote_path.to_string());
                    h.recent_vscode_paths.truncate(6);
                }
                h.alias.clone()
            };
            state.save_hosts();
            ssh_ops::open_vscode_remote(&alias, remote_path)?;
            Ok(json!({ "ok": true, "state": state.snapshot() }))
        }

        ("POST", "/api/ops/open_url") => {
            let url = body["url"].as_str().unwrap_or("").trim();
            ssh_ops::open_url_in_browser(url)?;
            Ok(json!({ "ok": true }))
        }

        ("POST", "/api/ops/explorer") => {
            let p = body["path"].as_str().unwrap_or("").trim();
            ssh_ops::open_explorer_path(p)?;
            Ok(json!({ "ok": true }))
        }

        ("POST", "/api/forwards/upsert") => {
            let rule: PortForwardRule = serde_json::from_value(body["rule"].clone())?;
            {
                let mut rules = state.port_forwards.lock().unwrap();
                if let Some(ex) = rules.iter_mut().find(|r| r.id == rule.id) {
                    *ex = rule;
                } else {
                    rules.push(rule);
                }
            }
            state.save_port_forwards();
            Ok(json!({ "ok": true, "state": state.snapshot() }))
        }

        ("POST", "/api/forwards/delete") => {
            let id = body["id"].as_str().unwrap_or("");
            state.forwards_sup.stop(id);
            state.port_forwards.lock().unwrap().retain(|r| r.id != id);
            state.save_port_forwards();
            Ok(json!({ "ok": true, "state": state.snapshot() }))
        }

        ("POST", "/api/forwards/toggle") => {
            let id = body["id"].as_str().unwrap_or("");
            if state.forwards_sup.is_active(id) {
                state.forwards_sup.stop(id);
            } else {
                let rule = state
                    .port_forwards
                    .lock()
                    .unwrap()
                    .iter()
                    .find(|r| r.id == id)
                    .cloned()
                    .ok_or_else(|| anyhow::anyhow!("Port forward rule not found"))?;
                let target = state.resolved_ssh_target(&rule.host_id)?;
                state.forwards_sup.start(&rule, &target)?;
            }
            Ok(json!({ "ok": true, "state": state.snapshot() }))
        }

        ("POST", "/api/fs/list") => {
            let local_path = body["path"].as_str().unwrap_or("~").to_string();
            let check_p = std::path::PathBuf::from(ssh_ops::expand_tilde(&local_path));
            if nodedeck_core::peer_protocol::is_protected_security_path(&check_p) {
                anyhow::bail!("PROTECTED_PATH: Access to sensitive credential/system path is restricted.");
            }
            let (cwd, home, entries) = tokio::task::spawn_blocking(move || ssh_ops::local_list_dir(&local_path)).await??;
            Ok(json!({ "ok": true, "cwd": cwd, "home": home, "entries": entries }))
        }

        ("POST", "/api/fs/mkdir") => {
            let local_path = body["path"].as_str().unwrap_or("").to_string();
            let check_p = std::path::PathBuf::from(ssh_ops::expand_tilde(&local_path));
            if nodedeck_core::peer_protocol::is_protected_security_path(&check_p) {
                anyhow::bail!("PROTECTED_PATH: Access to sensitive credential/system path is restricted.");
            }
            tokio::task::spawn_blocking(move || ssh_ops::local_mkdir(&local_path)).await??;
            Ok(json!({ "ok": true }))
        }

        ("POST", "/api/fs/delete") => {
            let local_path = body["path"].as_str().unwrap_or("").to_string();
            let check_p = std::path::PathBuf::from(ssh_ops::expand_tilde(&local_path));
            if nodedeck_core::peer_protocol::is_protected_security_path(&check_p) {
                anyhow::bail!("PROTECTED_PATH: Access to sensitive credential/system path is restricted.");
            }
            tokio::task::spawn_blocking(move || ssh_ops::local_delete(&local_path)).await??;
            Ok(json!({ "ok": true }))
        }

        ("POST", "/api/transfer/start") => {
            let host_id = body["host_id"].as_str().unwrap_or("").to_string();
            let direction = body["direction"].as_str().unwrap_or("upload").to_string();
            let local_path = body["local_path"].as_str().unwrap_or("").to_string();
            let remote_path = body["remote_path"].as_str().unwrap_or("").to_string();
            let target_dir = body["target_dir"].as_str().unwrap_or("~").to_string();
            let is_dir = body["is_dir"].as_bool().unwrap_or(false);
            let size_hint = body["size"].as_u64().unwrap_or(0);
            let conflict = crate::peer_fs::FileConflictPolicy::from_str_lossy(
                body["conflict_policy"].as_str().unwrap_or("overwrite"),
            );
            let peer_host = state.resolved_peer_address(&host_id);
            let peer_tok = peer_host
                .as_deref()
                .map(|ip| state.peer_auth_token_for_host(&host_id, ip))
                .unwrap_or_else(|| state.current_peer_auth_token());
            let client_tok = peer_host
                .as_deref()
                .map(|ip| state.client_token_for_host(&host_id, ip))
                .unwrap_or_default();
            let ssh_target = state.resolved_ssh_target(&host_id).ok();
            let task_id = state.transfers.start_task(
                host_id,
                direction,
                local_path,
                remote_path,
                target_dir,
                is_dir,
                size_hint,
                conflict,
                peer_host,
                peer_tok,
                client_tok,
                ssh_target,
            );
            Ok(json!({ "ok": true, "task_id": task_id, "tasks": state.transfers.list_tasks() }))
        }

        ("GET", "/api/transfer/tasks") => {
            Ok(json!({ "ok": true, "tasks": state.transfers.list_tasks() }))
        }

        ("POST", "/api/transfer/cancel") => {
            let task_id = body["task_id"].as_str().unwrap_or("");
            let cancelled = state.transfers.cancel_task(task_id);
            Ok(json!({ "ok": true, "cancelled": cancelled, "tasks": state.transfers.list_tasks() }))
        }

        ("POST", "/api/transfer/clear") => {
            state.transfers.clear_finished();
            Ok(json!({ "ok": true, "tasks": state.transfers.list_tasks() }))
        }

        ("POST", "/api/sftp/list") => {
            let host_id = body["host_id"].as_str().unwrap_or("");
            let remote_path = body["path"].as_str().unwrap_or("~");
            if let Some(peer_ip) = state.resolved_peer_address(host_id) {
                let peer_tok = state.peer_auth_token_for_host(host_id, &peer_ip);
                let mut client_tok = state.client_token_for_host(host_id, &peer_ip);
                if !peer_tok.is_empty() || !client_tok.is_empty() {
                    let ping = crate::peer_fs::peer_ping_status(&peer_ip, &peer_tok, &client_tok).await;
                    if ping.reachable && !ping.auth_required && client_tok.is_empty() && !peer_tok.is_empty() {
                        if let Some((tok, _)) = state.ensure_same_account_auto_auth(host_id, &peer_ip, &peer_tok).await {
                            client_tok = tok;
                        }
                    } else if ping.reachable && ping.auth_required && !ping.authorized {
                        let keys = state.host_auth_keys(host_id, &peer_ip);
                        let refs: Vec<&str> = keys.iter().map(|s| s.as_str()).collect();
                        state.remembered_auth.remove_all(&refs);
                        return Ok(json!({
                            "ok": false,
                            "code": "HOST_AUTH_REQUIRED",
                            "error": "需要输入此主机的访问密码后才能访问文件"
                        }));
                    }
                    match crate::peer_fs::peer_list_dir(&peer_ip, &peer_tok, &client_tok, remote_path).await {
                        Ok((cwd, entries)) => {
                            let keys = state.host_auth_keys(host_id, &peer_ip);
                            let refs: Vec<&str> = keys.iter().map(|s| s.as_str()).collect();
                            return Ok(json!({
                                "ok": true,
                                "cwd": cwd,
                                "entries": entries,
                                "transport": "peer_agent",
                                "prompt_remember": state.remembered_auth.is_ephemeral_only(&refs)
                            }));
                        }
                        Err(e) => {
                            let msg = e.to_string();
                            if let Some(rest) = msg.strip_prefix("[MACOS_PERMISSION_DENIED] ") {
                                return Ok(json!({
                                    "ok": false,
                                    "code": "MACOS_PERMISSION_DENIED",
                                    "error": rest
                                }));
                            }
                            if let Some(rest) = msg.strip_prefix("[PROTECTED_PATH] ") {
                                return Ok(json!({
                                    "ok": false,
                                    "code": "PROTECTED_PATH",
                                    "error": rest
                                }));
                            }
                            // Only fall back to SSH if PeerFS itself was unreachable/unauthorized,
                            // NOT when the peer agent answered with an actual filesystem error
                            // (e.g. path not found / permission denied).
                            let lower = msg.to_ascii_lowercase();
                            let is_transport_err = lower.contains("connect")
                                || lower.contains("timeout")
                                || lower.contains("refused")
                                || lower.contains("401")
                                || lower.contains("unauthorized")
                                || lower.contains("eof");
                            if !is_transport_err {
                                anyhow::bail!("{msg}");
                            }
                        }
                    }
                }
            }
            let target = state.resolved_ssh_target(host_id)?;
            let (cwd, entries) = ssh_ops::sftp_list_dir(&target, remote_path).await?;
            Ok(json!({ "ok": true, "cwd": cwd, "entries": entries, "transport": "ssh" }))
        }

        ("POST", "/api/sftp/mkdir") => {
            let host_id = body["host_id"].as_str().unwrap_or("");
            let remote_path = body["path"].as_str().unwrap_or("");
            if let Some(peer_ip) = state.resolved_peer_address(host_id) {
                let peer_tok = state.peer_auth_token_for_host(host_id, &peer_ip);
                let client_tok = state.client_token_for_host(host_id, &peer_ip);
                if !peer_tok.is_empty() || !client_tok.is_empty() {
                    match crate::peer_fs::peer_mkdir(&peer_ip, &peer_tok, &client_tok, remote_path).await {
                        Ok(()) => return Ok(json!({ "ok": true })),
                        Err(e) => {
                            let msg = e.to_string();
                            if let Some(rest) = msg.strip_prefix("[MACOS_PERMISSION_DENIED] ") {
                                return Ok(json!({ "ok": false, "code": "MACOS_PERMISSION_DENIED", "error": rest }));
                            }
                            if let Some(rest) = msg.strip_prefix("[PROTECTED_PATH] ") {
                                return Ok(json!({ "ok": false, "code": "PROTECTED_PATH", "error": rest }));
                            }
                            // Only fall back to SSH if PeerFS itself was unreachable/unauthorized,
                            // NOT when the peer agent answered with an actual filesystem error.
                            let lower = msg.to_ascii_lowercase();
                            let is_transport_err = lower.contains("connect")
                                || lower.contains("timeout")
                                || lower.contains("refused")
                                || lower.contains("401")
                                || lower.contains("unauthorized")
                                || lower.contains("eof");
                            if !is_transport_err {
                                return Ok(json!({ "ok": false, "error": msg }));
                            }
                        }
                    }
                }
            }
            let target = state.resolved_ssh_target(host_id)?;
            ssh_ops::sftp_mkdir(&target, remote_path).await?;
            Ok(json!({ "ok": true }))
        }

        ("POST", "/api/sftp/delete") => {
            let host_id = body["host_id"].as_str().unwrap_or("");
            let remote_path = body["path"].as_str().unwrap_or("");
            if let Some(peer_ip) = state.resolved_peer_address(host_id) {
                let peer_tok = state.peer_auth_token_for_host(host_id, &peer_ip);
                let client_tok = state.client_token_for_host(host_id, &peer_ip);
                if !peer_tok.is_empty() || !client_tok.is_empty() {
                    match crate::peer_fs::peer_delete(&peer_ip, &peer_tok, &client_tok, remote_path).await {
                        Ok(()) => return Ok(json!({ "ok": true })),
                        Err(e) => {
                            let msg = e.to_string();
                            if let Some(rest) = msg.strip_prefix("[MACOS_PERMISSION_DENIED] ") {
                                return Ok(json!({ "ok": false, "code": "MACOS_PERMISSION_DENIED", "error": rest }));
                            }
                            if let Some(rest) = msg.strip_prefix("[PROTECTED_PATH] ") {
                                return Ok(json!({ "ok": false, "code": "PROTECTED_PATH", "error": rest }));
                            }
                            // Only fall back to SSH if PeerFS itself was unreachable/unauthorized,
                            // NOT when the peer agent answered with an actual filesystem error.
                            let lower = msg.to_ascii_lowercase();
                            let is_transport_err = lower.contains("connect")
                                || lower.contains("timeout")
                                || lower.contains("refused")
                                || lower.contains("401")
                                || lower.contains("unauthorized")
                                || lower.contains("eof");
                            if !is_transport_err {
                                return Ok(json!({ "ok": false, "error": msg }));
                            }
                        }
                    }
                }
            }
            let target = state.resolved_ssh_target(host_id)?;
            ssh_ops::sftp_delete(&target, remote_path).await?;
            Ok(json!({ "ok": true }))
        }

        ("POST", "/api/update/check") => {
            let upd = state.updater.check_latest(true).await?;
            state.emit_event("update_progress", serde_json::to_value(&upd).unwrap_or_default());
            Ok(json!({ "ok": true, "update": upd, "state": state.snapshot() }))
        }

        ("POST", "/api/update/install") => {
            let st_quit = Arc::clone(state);
            state
                .updater
                .start_download_and_install(move || {
                    st_quit.trigger_app_quit();
                })
                .await?;
            let upd = state.updater.snapshot();
            state.emit_event("update_progress", serde_json::to_value(&upd).unwrap_or_default());
            // Stream throttled progress events until download/verification settles.
            let st_watch = Arc::clone(state);
            tokio::spawn(async move {
                for _ in 0..1200 {
                    tokio::time::sleep(Duration::from_millis(300)).await;
                    let snap = st_watch.updater.snapshot();
                    st_watch.emit_event("update_progress", serde_json::to_value(&snap).unwrap_or_default());
                    if !matches!(snap.state.as_str(), "downloading" | "verifying") {
                        st_watch.emit_state_changed();
                        break;
                    }
                }
            });
            Ok(json!({ "ok": true, "update": upd, "state": state.snapshot() }))
        }

        ("POST", "/api/update/cancel") => {
            state.updater.cancel_download();
            let upd = state.updater.snapshot();
            state.emit_event("update_progress", serde_json::to_value(&upd).unwrap_or_default());
            Ok(json!({ "ok": true, "update": upd, "state": state.snapshot() }))
        }

        // ---- Local & Remote Screen Lock + One-Click Sanitized Diagnostic Export ----

        ("POST", "/api/local-host/lock-screen") => {
            let method = tokio::task::spawn_blocking(crate::diagnostics::lock_local_screen).await??;
            Ok(json!({
                "ok": true,
                "local": true,
                "method": method,
                "message": format!("已锁屏 ({method})"),
            }))
        }

        ("POST", "/api/hosts/lock-screen") => {
            let host_id = body["host_id"].as_str().unwrap_or("").trim();
            if host_id.is_empty() {
                anyhow::bail!("host_id is required");
            }
            if is_self_pty_target(state, host_id) {
                let method = tokio::task::spawn_blocking(crate::diagnostics::lock_local_screen).await??;
                return Ok(json!({
                    "ok": true,
                    "local": true,
                    "host_id": host_id,
                    "method": method,
                    "message": format!("已锁屏 ({method})"),
                }));
            }
            let peer_ip = state
                .resolved_peer_address(host_id)
                .ok_or_else(|| anyhow::anyhow!("找不到目标主机地址"))?;
            let peer_tok = state.peer_auth_token_for_host(host_id, &peer_ip);
            let mut client_tok = state.client_token_for_host(host_id, &peer_ip);
            if !peer_tok.is_empty() && client_tok.is_empty() {
                if let Some((tok, _)) = state.ensure_same_account_auto_auth(host_id, &peer_ip, &peer_tok).await {
                    client_tok = tok;
                }
            }
            let method = crate::peer_fs::peer_lock_screen(&peer_ip, &peer_tok, &client_tok).await?;
            Ok(json!({
                "ok": true,
                "local": false,
                "host_id": host_id,
                "method": method,
                "message": format!("远程锁屏成功 ({method})"),
            }))
        }

        ("POST", "/api/diagnostics/export") => {
            let out_path = body["output_path"].as_str().map(ToString::to_string);
            let st_arc = Arc::clone(state);
            let res = tokio::task::spawn_blocking(move || {
                crate::diagnostics::export_diagnostics(&st_arc, out_path.as_deref())
            })
            .await??;
            Ok(json!({
                "ok": true,
                "path": res.path,
                "bytes": res.bytes,
                "summary": res.summary,
            }))
        }

        // ---- Local & Remote Display Privacy + Virtual Display Parity Endpoints ----

        ("GET", "/api/local-host/display-privacy") => {
            let state_dir = state.state_dir.clone();
            let st = tokio::task::spawn_blocking(move || {
                display_privacy::current_status(&state_dir, true, "")
            })
            .await?;
            Ok(serde_json::to_value(st)?)
        }

        ("GET", "/api/hosts/displays") => {
            let host_id = extract_query_param(query, "host_id")
                .unwrap_or_else(|| "self".to_string());
            let st = Box::pin(state.get_host_displays(&host_id)).await?;
            Ok(serde_json::to_value(st)?)
        }

        ("POST", "/api/local-host/privacy" | "/api/local-host/privacy-screen") => {
            let enabled = body["enabled"].as_bool().unwrap_or(false);
            let state_dir = state.state_dir.clone();
            let st = tokio::task::spawn_blocking(move || {
                display_privacy::set_privacy_screen(&state_dir, enabled)
            })
            .await?;
            state.emit_state_changed();
            Ok(serde_json::to_value(st)?)
        }

        ("POST", "/api/local-host/virtual-display") => {
            let req = VirtualDisplayRequest {
                enabled: body["enabled"].as_bool().unwrap_or(false),
                mode: body["mode"].as_str().unwrap_or("isolated").to_string(),
                placement: body["placement"].as_str().unwrap_or("right").to_string(),
                width: body["width"].as_u64().unwrap_or(1920) as u32,
                height: body["height"].as_u64().unwrap_or(1200) as u32,
                fps: body["fps"].as_u64().unwrap_or(60) as u32,
                hidpi: body["hidpi"].as_bool().unwrap_or(true),
            };
            let state_dir = state.state_dir.clone();
            let st = tokio::task::spawn_blocking(move || {
                display_privacy::set_virtual_display(&state_dir, req)
            })
            .await?;
            state.emit_state_changed();
            Ok(serde_json::to_value(st)?)
        }

        ("POST", "/api/hosts/privacy" | "/api/hosts/privacy-screen") => {
            let host_id = body["host_id"].as_str().unwrap_or("");
            let enabled = body["enabled"].as_bool().unwrap_or(false);
            let is_self = state
                .hosts
                .lock()
                .unwrap()
                .iter()
                .find(|h| h.id == host_id)
                .map(|h| state.is_self_host(h))
                .unwrap_or(false);
            if is_self {
                let state_dir = state.state_dir.clone();
                let st = tokio::task::spawn_blocking(move || {
                    display_privacy::set_privacy_screen(&state_dir, enabled)
                })
                .await?;
                state.emit_state_changed();
                return Ok(serde_json::to_value(st)?);
            }
            let peer_ip = state
                .resolved_peer_address(host_id)
                .ok_or_else(|| anyhow::anyhow!("找不到目标主机地址"))?;
            let peer_tok = state.peer_auth_token_for_host(host_id, &peer_ip);
            let mut client_tok = state.client_token_for_host(host_id, &peer_ip);
            if !peer_tok.is_empty() && client_tok.is_empty() {
                if let Some((tok, _)) = state.ensure_same_account_auto_auth(host_id, &peer_ip, &peer_tok).await {
                    client_tok = tok;
                }
            }
            let st = crate::peer_fs::peer_set_privacy_screen(&peer_ip, &peer_tok, &client_tok, enabled).await?;
            {
                let mut hs = state.hosts.lock().unwrap();
                if let Some(h) = hs.iter_mut().find(|x| x.id == host_id) {
                    h.privacy_screen = st.privacy_active;
                }
            }
            state.save_hosts();
            state.emit_state_changed();
            let mut val = serde_json::to_value(&st)?;
            if let Some(obj) = val.as_object_mut() {
                obj.insert("state".to_string(), serde_json::to_value(state.snapshot())?);
            }
            Ok(val)
        }

        ("POST", "/api/hosts/clipboard") => {
            let host_id = body["host_id"].as_str().unwrap_or("").trim();
            let text = body["text"].as_str().unwrap_or("");
            if host_id.is_empty() {
                anyhow::bail!("host_id is required");
            }
            let mut last_err: Option<String> = None;
            if let Some(peer_ip) = state.resolved_peer_address(host_id) {
                let peer_tok = state.peer_auth_token_for_host(host_id, &peer_ip);
                let mut client_tok = state.client_token_for_host(host_id, &peer_ip);
                if !peer_tok.is_empty() && client_tok.is_empty() {
                    if let Some((tok, _)) = state.ensure_same_account_auto_auth(host_id, &peer_ip, &peer_tok).await {
                        client_tok = tok;
                    }
                }
                if !peer_tok.is_empty() {
                    match crate::peer_fs::peer_set_clipboard(&peer_ip, &peer_tok, &client_tok, text).await {
                        Ok(hash) => {
                            return Ok(json!({ "ok": true, "transport": "peer_fs", "hash": hash }));
                        }
                        Err(e) => {
                            last_err = Some(e.to_string());
                        }
                    }
                }
            }
            match state.resolved_ssh_target(host_id) {
                Ok(target) => {
                    ssh_ops::push_remote_clipboard(&target, text).await?;
                    Ok(json!({ "ok": true, "transport": "ssh" }))
                }
                Err(e) => {
                    let msg = last_err.unwrap_or_else(|| e.to_string());
                    anyhow::bail!("剪贴板同步失败: {msg}")
                }
            }
        }

        ("POST", "/api/hosts/virtual-display") => {
            let host_id = body["host_id"].as_str().unwrap_or("");
            let enabled = body["enabled"].as_bool().unwrap_or(false);
            let mode = body["mode"].as_str().unwrap_or("isolated").to_string();
            let placement = body["placement"].as_str().unwrap_or("right").to_string();
            let width = body["width"].as_u64().unwrap_or(1920) as u32;
            let height = body["height"].as_u64().unwrap_or(1200) as u32;
            let fps = body["fps"].as_u64().unwrap_or(60) as u32;
            let hidpi = body["hidpi"].as_bool().unwrap_or(true);
            let is_self = state
                .hosts
                .lock()
                .unwrap()
                .iter()
                .find(|h| h.id == host_id)
                .map(|h| state.is_self_host(h))
                .unwrap_or(false);
            if is_self {
                let state_dir = state.state_dir.clone();
                let req = VirtualDisplayRequest {
                    enabled,
                    mode,
                    placement,
                    width,
                    height,
                    fps,
                    hidpi,
                };
                let st = tokio::task::spawn_blocking(move || {
                    display_privacy::set_virtual_display(&state_dir, req)
                })
                .await?;
                state.emit_state_changed();
                return Ok(serde_json::to_value(st)?);
            }
            let peer_ip = state
                .resolved_peer_address(host_id)
                .ok_or_else(|| anyhow::anyhow!("找不到目标主机地址"))?;
            let peer_tok = state.peer_auth_token_for_host(host_id, &peer_ip);
            let mut client_tok = state.client_token_for_host(host_id, &peer_ip);
            if !peer_tok.is_empty() && client_tok.is_empty() {
                if let Some((tok, _)) = state.ensure_same_account_auto_auth(host_id, &peer_ip, &peer_tok).await {
                    client_tok = tok;
                }
            }
            let st = crate::peer_fs::peer_set_virtual_display(
                &peer_ip,
                &peer_tok,
                &client_tok,
                enabled,
                width,
                height,
                fps,
                &mode,
                &placement,
                hidpi,
            )
            .await?;
            Ok(serde_json::to_value(st)?)
        }

        // ---- Local Host OS Permissions (macOS Screen Recording / Accessibility / Remote Login) ----

        ("GET", "/api/local-host/permissions") => {
            let st_arc = Arc::clone(state);
            let val = tokio::task::spawn_blocking(move || inspect_local_permissions(&st_arc)).await?;
            Ok(val)
        }

        ("POST", "/api/local-host/permissions/request") => {
            let permission = body["permission"]
                .as_str()
                .unwrap_or("all")
                .trim()
                .to_ascii_lowercase();
            let st_arc = Arc::clone(state);
            let val = tokio::task::spawn_blocking(move || {
                #[cfg(target_os = "macos")]
                {
                    match permission.as_str() {
                        "screen_recording" | "screen" => {
                            let _ = unsafe { crate::macos_native::nd_macos_request_screen_recording() };
                            let _ = ssh_ops::open_url_in_browser(
                                "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture",
                            );
                        }
                        "accessibility" | "ax" => {
                            unsafe { crate::macos_native::nd_macos_request_accessibility() };
                            let _ = ssh_ops::open_url_in_browser(
                                "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility",
                            );
                        }
                        "ssh" | "remote_login" => {
                            let _ = ssh_ops::open_url_in_browser(
                                "x-apple.systempreferences:com.apple.Sharing-Settings.extension",
                            );
                        }
                        _ => {
                            let _ = unsafe { crate::macos_native::nd_macos_request_screen_recording() };
                            unsafe { crate::macos_native::nd_macos_request_accessibility() };
                        }
                    }
                }
                #[cfg(not(target_os = "macos"))]
                {
                    let _ = permission;
                }
                inspect_local_permissions(&st_arc)
            })
            .await?;
            Ok(val)
        }

        // ---- Sunshine 4-Digit PIN Pairing ----

        ("POST", "/api/hosts/pair-pin") => {
            let host_id = body["host_id"].as_str().unwrap_or("").trim();
            let pin = body["pin"].as_str().unwrap_or("").trim();
            if pin.is_empty() {
                anyhow::bail!("PIN 不能为空");
            }
            let (fallback_addr, http_port) = {
                let hs = state.hosts.lock().unwrap();
                let h = hs
                    .iter()
                    .find(|x| x.id == host_id)
                    .ok_or_else(|| anyhow::anyhow!("Host not found"))?;
                let port = if h.http_port > 0 { h.http_port } else { 47989 };
                (h.primary_address(), port)
            };
            let addr = state
                .resolved_peer_address(host_id)
                .unwrap_or(fallback_addr);
            if addr.is_empty() {
                anyhow::bail!("目标主机地址为空");
            }
            let server_name = crate::sunshine::pair_with_pin(&state.identity, &addr, http_port, pin).await?;
            let _ = state.probe_host(host_id).await;
            state.emit_state_changed();
            Ok(json!({
                "ok": true,
                "hostname": server_name,
                "state": state.snapshot(),
            }))
        }

        // ---- VS Code Remote-SSH Workspaces Discovery ----

        ("GET", "/api/ops/vscode/workspaces") => {
            let host_id_filter = extract_query_param(query, "host_id")
                .or_else(|| body["host_id"].as_str().map(ToString::to_string));
            let hosts_snapshot = state.hosts.lock().unwrap().clone();
            let (installed, workspaces) = tokio::task::spawn_blocking(move || {
                let inst = crate::vscode_discovery::is_vscode_installed();
                let ws = crate::vscode_discovery::discover_workspaces_for_hosts(
                    &hosts_snapshot,
                    host_id_filter.as_deref(),
                    None,
                );
                (inst, ws)
            })
            .await?;
            Ok(json!({
                "ok": true,
                "installed": installed,
                "workspaces": workspaces,
            }))
        }

        // ---- Open ~/.ssh/config in OS Editor ----

        ("POST", "/api/ops/open_ssh_config" | "/api/ops/ssh_config") => {
            let path = tokio::task::spawn_blocking(ssh_ops::open_ssh_config_in_editor).await??;
            Ok(json!({ "ok": true, "path": path }))
        }

        // ---- Remote Folder Mounts (SMB / rclone SFTP / gio / net use) ----

        ("GET", "/api/mounts") => {
            let state_dir = state.state_dir.clone();
            let (items, rclone_path) = tokio::task::spawn_blocking(move || {
                let cfgs = mounts::load_mount_configs(&state_dir);
                let items = mounts::build_mount_statuses(&cfgs);
                let rclone = mounts::find_rclone_executable()
                    .map(|p| p.to_string_lossy().into_owned())
                    .unwrap_or_default();
                (items, rclone)
            })
            .await?;
            Ok(json!({
                "ok": true,
                "rclone_available": !rclone_path.is_empty(),
                "rclone_path": rclone_path,
                "mounts": items,
            }))
        }

        ("POST", "/api/mounts/upsert") => {
            let mount_val = body.get("mount").cloned().unwrap_or(body.clone());
            let mut cfg: FolderMountConfig = serde_json::from_value(mount_val)?;
            if cfg.id.trim().is_empty() {
                cfg.id = format!("mnt-{}", rand::random::<u64>());
            }
            // Backfill host_id / host_alias from known hosts so both ID-keyed and alias-keyed clients match cleanly.
            {
                let hs = state.hosts.lock().unwrap();
                if cfg.host_id.trim().is_empty() && !cfg.host_alias.trim().is_empty() {
                    if let Some(h) = hs
                        .iter()
                        .find(|h| h.alias.eq_ignore_ascii_case(&cfg.host_alias) || h.id == cfg.host_alias)
                    {
                        cfg.host_id = h.id.clone();
                    }
                } else if cfg.host_alias.trim().is_empty() && !cfg.host_id.trim().is_empty() {
                    if let Some(h) = hs.iter().find(|h| h.id == cfg.host_id) {
                        cfg.host_alias = h.alias.clone();
                    }
                }
            }
            let state_dir = state.state_dir.clone();
            let saved = cfg.clone();
            let items = tokio::task::spawn_blocking(move || -> Result<Vec<mounts::MountStatusItem>> {
                let mut cfgs = mounts::load_mount_configs(&state_dir);
                if let Some(ex) = cfgs.iter_mut().find(|c| c.id == cfg.id) {
                    // Preserve existing SMB metadata when an editor omits optional SMB fields.
                    if cfg.smb_endpoints.is_empty() && !ex.smb_endpoints.is_empty() {
                        cfg.smb_endpoints = ex.smb_endpoints.clone();
                    }
                    if cfg.smb_share.is_none() {
                        cfg.smb_share = ex.smb_share.clone();
                    }
                    if cfg.smb_user.is_none() {
                        cfg.smb_user = ex.smb_user.clone();
                    }
                    if cfg.rclone_fallback_alias.is_none() {
                        cfg.rclone_fallback_alias = ex.rclone_fallback_alias.clone();
                    }
                    *ex = cfg;
                } else {
                    cfgs.push(cfg);
                }
                mounts::save_mount_configs(&state_dir, &cfgs)?;
                Ok(mounts::build_mount_statuses(&cfgs))
            })
            .await??;
            state.emit_state_changed();
            Ok(json!({
                "ok": true,
                "mount": saved,
                "mounts": items,
            }))
        }

        ("POST", "/api/mounts/delete") => {
            let id = body["id"].as_str().unwrap_or("").trim().to_string();
            let state_dir = state.state_dir.clone();
            let items = tokio::task::spawn_blocking(move || -> Result<Vec<mounts::MountStatusItem>> {
                let mut cfgs = mounts::load_mount_configs(&state_dir);
                if let Some(existing) = cfgs.iter().find(|c| c.id == id) {
                    let expanded = mounts::expand_tilde(&existing.local_path);
                    let norm = expanded.trim_end_matches(['/', '\\']);
                    let is_mounted = mounts::list_active_system_mounts()
                        .iter()
                        .any(|m| m.local_path.trim_end_matches(['/', '\\']) == norm);
                    if is_mounted {
                        let _ = mounts::unmount_folder(&existing.local_path);
                    }
                }
                cfgs.retain(|c| c.id != id);
                mounts::save_mount_configs(&state_dir, &cfgs)?;
                Ok(mounts::build_mount_statuses(&cfgs))
            })
            .await??;
            state.emit_state_changed();
            Ok(json!({
                "ok": true,
                "mounts": items,
            }))
        }

        ("POST", "/api/mounts/mount") => {
            let id = body["id"].as_str().unwrap_or("").trim().to_string();
            let state_dir = state.state_dir.clone();
            let cfgs = mounts::load_mount_configs(&state_dir);
            let cfg = cfgs
                .into_iter()
                .find(|c| c.id == id)
                .ok_or_else(|| anyhow::anyhow!("Mount config not found: {id}"))?;
            let (matched_host_id, fallback_addr, ssh_user, ssh_port, identity_file) = {
                let hs = state.hosts.lock().unwrap();
                if let Some(h) = hs.iter().find(|h| {
                    (!cfg.host_id.is_empty() && h.id == cfg.host_id)
                        || h.alias.eq_ignore_ascii_case(&cfg.host_alias)
                        || h.id == cfg.host_alias
                }) {
                    (Some(h.id.clone()), h.primary_address(), h.ssh_user.clone(), h.ssh_port, h.identity_file.clone())
                } else {
                    (None, cfg.host_alias.clone(), String::new(), 22, String::new())
                }
            };
            let ssh_host = matched_host_id
                .as_deref()
                .and_then(|hid| state.resolved_peer_address(hid))
                .unwrap_or(fallback_addr);
            let (msg, items) = tokio::task::spawn_blocking(move || -> Result<(String, Vec<mounts::MountStatusItem>)> {
                let msg = mounts::mount_folder(&cfg, &ssh_host, &ssh_user, ssh_port, &identity_file)?;
                let all = mounts::load_mount_configs(&state_dir);
                Ok((msg, mounts::build_mount_statuses(&all)))
            })
            .await??;
            state.emit_state_changed();
            Ok(json!({
                "ok": true,
                "message": msg,
                "mounts": items,
            }))
        }

        ("POST", "/api/mounts/unmount") => {
            let id = body["id"].as_str().unwrap_or("").trim().to_string();
            let local_path_arg = body["local_path"].as_str().unwrap_or("").trim().to_string();
            let state_dir = state.state_dir.clone();
            let (msg, items) = tokio::task::spawn_blocking(move || -> Result<(String, Vec<mounts::MountStatusItem>)> {
                let all = mounts::load_mount_configs(&state_dir);
                let target_path = if !local_path_arg.is_empty() {
                    local_path_arg
                } else {
                    all.iter()
                        .find(|c| c.id == id)
                        .map(|c| c.local_path.clone())
                        .ok_or_else(|| anyhow::anyhow!("Mount config not found: {id}"))?
                };
                let msg = mounts::unmount_folder(&target_path)?;
                Ok((msg, mounts::build_mount_statuses(&all)))
            })
            .await??;
            state.emit_state_changed();
            Ok(json!({
                "ok": true,
                "message": msg,
                "mounts": items,
            }))
        }

        _ => Err(anyhow::anyhow!("Unknown API endpoint: {method} {path}")),
    }
}

async fn dispatch_lan_api(method: &str, path: &str, body: Value, state: &Arc<AppState>) -> Result<Value> {
    match (method, path) {
        ("GET", "/api/lan/peers") => {
            let local_ip = tokio::task::spawn_blocking(|| {
                nodedeck_core::mesh::discover_lan_ips("")
                    .into_iter()
                    .next()
                    .unwrap_or_default()
            })
            .await
            .unwrap_or_default();
            Ok(json!({
                "ok": true,
                "local_ip": local_ip,
                "local_name": state.local_device_name(),
                "peer_fs_port": crate::peer_fs::PEER_FILE_AGENT_PORT,
                "peers": state.lan_discovery.list_peers(),
                "pending_incoming": state.lan_discovery.list_pending_incoming(),
            }))
        }

        ("POST", "/api/lan/pair/request") => {
            let lan_ip = body["lan_ip"].as_str().unwrap_or("").trim().to_string();
            if lan_ip.is_empty() {
                anyhow::bail!("lan_ip 不能为空");
            }
            let peer_fs_port = body["peer_fs_port"]
                .as_u64()
                .filter(|&p| p >= 1024 && p <= 65535)
                .map(|p| p as u16)
                .unwrap_or(crate::peer_fs::PEER_FILE_AGENT_PORT);

            let req_dev_id = state.local_device_id();
            let req_name = state.local_device_name();
            let req_os = nodedeck_core::platform::current_platform_name();
            let resp = crate::peer_fs::peer_lan_pair_request(
                &lan_ip,
                peer_fs_port,
                &req_dev_id,
                &req_name,
                req_os,
                &state.identity.cert_pem,
                &state.identity.unique_id,
            )
            .await?;
            Ok(json!({
                "ok": true,
                "request_id": resp["request_id"].as_str().unwrap_or(""),
                "code": resp["code"].as_str().unwrap_or(""),
                "host_name": resp["host_name"].as_str().unwrap_or(""),
                "host_os": resp["host_os"].as_str().unwrap_or(""),
                "lan_ip": lan_ip,
                "peer_fs_port": peer_fs_port,
                "expires_in_sec": resp["expires_in_sec"].as_u64().unwrap_or(crate::lan_discovery::LAN_PAIR_REQUEST_TTL_SECS),
            }))
        }

        ("POST", "/api/lan/pair/poll") => {
            let lan_ip = body["lan_ip"].as_str().unwrap_or("").trim().to_string();
            let request_id = body["request_id"].as_str().unwrap_or("").trim().to_string();
            if lan_ip.is_empty() || request_id.is_empty() {
                anyhow::bail!("lan_ip 和 request_id 不能为空");
            }
            let peer_fs_port = body["peer_fs_port"]
                .as_u64()
                .filter(|&p| p >= 1024 && p <= 65535)
                .map(|p| p as u16)
                .unwrap_or(crate::peer_fs::PEER_FILE_AGENT_PORT);

            let resp = crate::peer_fs::peer_lan_pair_status(&lan_ip, peer_fs_port, &request_id).await?;
            let status = resp["status"].as_str().unwrap_or("expired");
            if status == "approved" {
                let peer_token = resp["peer_token"].as_str().unwrap_or("");
                let client_token = resp["client_token"].as_str().unwrap_or("");
                let host_device_id = resp["host_device_id"].as_str().unwrap_or("");
                let host_name = resp["host_name"].as_str().unwrap_or(&lan_ip);
                let host_os = resp["host_os"].as_str().unwrap_or("");
                let sunshine_port = resp["sunshine_port"].as_u64().unwrap_or(47989) as u16;

                let saved = state.upsert_lan_paired_host(
                    &lan_ip,
                    host_device_id,
                    host_name,
                    host_os,
                    sunshine_port,
                );
                state.save_lan_host_tokens(
                    &saved.id,
                    &lan_ip,
                    host_name,
                    host_device_id,
                    peer_token,
                    client_token,
                );
                state.emit_state_changed();
                Ok(json!({
                    "ok": true,
                    "status": "approved",
                    "host": saved,
                    "host_id": saved.id,
                    "host_device_id": host_device_id,
                    "host_name": host_name,
                    "host_os": host_os,
                    "sunshine_port": sunshine_port,
                    "state": state.snapshot(),
                }))
            } else {
                Ok(resp)
            }
        }

        ("POST", "/api/lan/pair/respond") => {
            let request_id = body["request_id"].as_str().unwrap_or("").trim().to_string();
            let approve = body["approve"].as_bool().unwrap_or(false);
            if request_id.is_empty() {
                anyhow::bail!("request_id 不能为空");
            }
            let sunshine_paired = state.respond_lan_pair_request(&request_id, approve).await?;
            Ok(json!({
                "ok": true,
                "request_id": request_id,
                "approved": approve,
                "sunshine_paired": sunshine_paired,
            }))
        }

        _ => Err(anyhow::anyhow!("Unknown LAN API endpoint: {method} {path}")),
    }
}

async fn dispatch_pty_api(method: &str, path: &str, body: Value, state: &Arc<AppState>) -> Result<Value> {
    match (method, path) {
        ("POST", "/api/pty/list") => {
            let host_id = body["host_id"].as_str().unwrap_or("").trim();
            if is_self_pty_target(state, host_id) {
                return Ok(json!({
                    "ok": true,
                    "sessions": state.pty.list_sessions(),
                }));
            }
            let mut peer_err: Option<anyhow::Error> = None;
            if host_has_peer_fs_candidate(state, host_id) {
                match resolve_pty_remote_target(state, host_id).await {
                    Ok((peer_ip, peer_tok, client_tok)) => {
                        match crate::peer_fs::peer_pty_list(&peer_ip, &peer_tok, &client_tok).await {
                            Ok(val) => return Ok(val),
                            Err(e) => {
                                peer_err = Some(e);
                            }
                        }
                    }
                    Err(e) => {
                        peer_err = Some(e);
                    }
                }
            }
            if resolve_ssh_pty_command(state, host_id).is_some() {
                return Ok(json!({
                    "ok": true,
                    "sessions": state.pty.list_sessions_for_host(host_id),
                    "transport": "ssh_pty",
                }));
            }
            Err(peer_err.unwrap_or_else(|| anyhow::anyhow!("找不到目标主机地址")))
        }

        ("POST", "/api/pty/open") => {
            let host_id = body["host_id"].as_str().unwrap_or("").trim();
            let session_id = body["session_id"]
                .as_str()
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(ToString::to_string);
            let cols = body["cols"].as_u64().map(|n| n as u16);
            let rows = body["rows"].as_u64().map(|n| n as u16);
            let cwd = body["cwd"].as_str().map(|s| s.to_string());
            if is_self_pty_target(state, host_id) {
                let pty = Arc::clone(&state.pty);
                let res = tokio::task::spawn_blocking(move || {
                    pty.open_or_attach(session_id.as_deref(), cols, rows, cwd.as_deref())
                })
                .await??;
                return Ok(json!({
                    "ok": true,
                    "session_id": res.session_id,
                    "title": res.title,
                    "cols": res.cols,
                    "rows": res.rows,
                    "alive": res.alive,
                    "base_offset": res.base_offset,
                    "cursor": res.cursor,
                    "data_b64": res.data_b64,
                }));
            }
            if let Some(ref sid) = session_id {
                if state.pty.has_session(sid) {
                    let pty = Arc::clone(&state.pty);
                    let sid_owned = sid.clone();
                    let res = tokio::task::spawn_blocking(move || {
                        pty.open_or_attach(Some(&sid_owned), cols, rows, None)
                    })
                    .await??;
                    return Ok(json!({
                        "ok": true,
                        "transport": "ssh_pty",
                        "session_id": res.session_id,
                        "title": res.title,
                        "cols": res.cols,
                        "rows": res.rows,
                        "alive": res.alive,
                        "base_offset": res.base_offset,
                        "cursor": res.cursor,
                        "data_b64": res.data_b64,
                    }));
                }
            }
            let mut peer_err: Option<anyhow::Error> = None;
            if host_has_peer_fs_candidate(state, host_id) {
                match resolve_pty_remote_target(state, host_id).await {
                    Ok((peer_ip, peer_tok, client_tok)) => {
                        match crate::peer_fs::peer_pty_open(
                            &peer_ip,
                            &peer_tok,
                            &client_tok,
                            session_id.as_deref(),
                            cols,
                            rows,
                            cwd.as_deref(),
                        )
                        .await
                        {
                            Ok(val) => return Ok(val),
                            Err(e) => {
                                peer_err = Some(e);
                            }
                        }
                    }
                    Err(e) => {
                        peer_err = Some(e);
                    }
                }
            }
            if let Some((title, program, args)) = resolve_ssh_pty_command(state, host_id) {
                let pty = Arc::clone(&state.pty);
                let host_tag = host_id.to_string();
                let res = tokio::task::spawn_blocking(move || {
                    pty.open_custom_command(
                        session_id.as_deref(),
                        Some(&host_tag),
                        &title,
                        &program,
                        &args,
                        cols,
                        rows,
                    )
                })
                .await??;
                return Ok(json!({
                    "ok": true,
                    "transport": "ssh_pty",
                    "session_id": res.session_id,
                    "title": res.title,
                    "cols": res.cols,
                    "rows": res.rows,
                    "alive": res.alive,
                    "base_offset": res.base_offset,
                    "cursor": res.cursor,
                    "data_b64": res.data_b64,
                }));
            }
            Err(peer_err.unwrap_or_else(|| anyhow::anyhow!("找不到目标主机地址")))
        }

        ("POST", "/api/pty/input") => {
            let host_id = body["host_id"].as_str().unwrap_or("").trim();
            let session_id = body["session_id"].as_str().unwrap_or("").trim().to_string();
            let data_b64 = body["data_b64"].as_str().unwrap_or("").to_string();
            if session_id.is_empty() {
                anyhow::bail!("session_id 不能为空");
            }
            if is_self_pty_target(state, host_id) || state.pty.has_session(&session_id) {
                let pty = Arc::clone(&state.pty);
                let written = tokio::task::spawn_blocking(move || pty.write_input_b64(&session_id, &data_b64)).await??;
                return Ok(json!({ "ok": true, "written": written }));
            }
            let (peer_ip, peer_tok, client_tok) = resolve_pty_remote_target(state, host_id).await?;
            crate::peer_fs::peer_pty_input(&peer_ip, &peer_tok, &client_tok, &session_id, &data_b64).await
        }

        ("POST", "/api/pty/poll") => {
            let host_id = body["host_id"].as_str().unwrap_or("").trim();
            let session_id = body["session_id"].as_str().unwrap_or("").trim();
            let cursor = body["cursor"].as_u64().unwrap_or(0);
            if session_id.is_empty() {
                anyhow::bail!("session_id 不能为空");
            }
            if is_self_pty_target(state, host_id) || state.pty.has_session(session_id) {
                let res = state
                    .pty
                    .poll(session_id, cursor, crate::pty_terminal::DEFAULT_POLL_TIMEOUT_MS)
                    .await?;
                return Ok(json!({
                    "ok": true,
                    "session_id": res.session_id,
                    "cursor": res.cursor,
                    "data_b64": res.data_b64,
                    "alive": res.alive,
                    "exit_code": res.exit_code,
                }));
            }
            let (peer_ip, peer_tok, client_tok) = resolve_pty_remote_target(state, host_id).await?;
            crate::peer_fs::peer_pty_poll(&peer_ip, &peer_tok, &client_tok, session_id, cursor).await
        }

        ("POST", "/api/pty/resize") => {
            let host_id = body["host_id"].as_str().unwrap_or("").trim();
            let session_id = body["session_id"].as_str().unwrap_or("").trim();
            let cols = body["cols"].as_u64().unwrap_or(80) as u16;
            let rows = body["rows"].as_u64().unwrap_or(24) as u16;
            if session_id.is_empty() {
                anyhow::bail!("session_id 不能为空");
            }
            if is_self_pty_target(state, host_id) || state.pty.has_session(session_id) {
                let (c, r) = state.pty.resize(session_id, cols, rows)?;
                return Ok(json!({ "ok": true, "session_id": session_id, "cols": c, "rows": r }));
            }
            let (peer_ip, peer_tok, client_tok) = resolve_pty_remote_target(state, host_id).await?;
            crate::peer_fs::peer_pty_resize(&peer_ip, &peer_tok, &client_tok, session_id, cols, rows).await
        }

        ("POST", "/api/pty/close") => {
            let host_id = body["host_id"].as_str().unwrap_or("").trim();
            let session_id = body["session_id"].as_str().unwrap_or("").trim().to_string();
            if session_id.is_empty() {
                anyhow::bail!("session_id 不能为空");
            }
            if is_self_pty_target(state, host_id) || state.pty.has_session(&session_id) {
                let pty = Arc::clone(&state.pty);
                let closed = tokio::task::spawn_blocking(move || pty.close(&session_id)).await?;
                return Ok(json!({ "ok": true, "closed": closed }));
            }
            if session_id.starts_with("ssh-") {
                return Ok(json!({ "ok": true, "closed": false }));
            }
            let (peer_ip, peer_tok, client_tok) = resolve_pty_remote_target(state, host_id).await?;
            crate::peer_fs::peer_pty_close(&peer_ip, &peer_tok, &client_tok, &session_id).await
        }

        _ => Err(anyhow::anyhow!("Unknown PTY API endpoint: {method} {path}")),
    }
}

fn is_self_pty_target(state: &AppState, host_id: &str) -> bool {
    let hid = host_id.trim();
    if hid.is_empty() || hid.eq_ignore_ascii_case("self") || hid.eq_ignore_ascii_case("local") {
        return true;
    }
    if hid == state.local_device_id() {
        return true;
    }
    state
        .hosts
        .lock()
        .unwrap()
        .iter()
        .find(|h| h.id == hid)
        .map(|h| state.is_self_host(h))
        .unwrap_or(false)
}

fn host_has_peer_fs_candidate(state: &AppState, host_id: &str) -> bool {
    let probe_has_agent = state
        .probes
        .lock()
        .unwrap()
        .get(host_id)
        .map(|p| p.file_agent_reachable || p.mesh_reachable)
        .unwrap_or(false);
    if probe_has_agent {
        return true;
    }
    let host = state
        .hosts
        .lock()
        .unwrap()
        .iter()
        .find(|h| h.id == host_id)
        .cloned();
    let Some(h) = host else {
        return false;
    };
    if !h.virtual_ip.trim().is_empty()
        || !h.lan_ip.trim().is_empty()
        || !h.device_id.trim().is_empty()
        || h.source == "account"
    {
        return true;
    }
    if let Some(addr) = state.resolved_peer_address(host_id) {
        let keys = state.host_auth_keys(host_id, &addr);
        let refs: Vec<&str> = keys.iter().map(|s| s.as_str()).collect();
        if state.remembered_auth.token_for_keys(&refs).is_some() {
            return true;
        }
        let pref: Vec<String> = keys.iter().map(|k| format!("peer_token:{k}")).collect();
        let pref_refs: Vec<&str> = pref.iter().map(|s| s.as_str()).collect();
        if state.remembered_auth.token_for_keys(&pref_refs).is_some() {
            return true;
        }
    }
    false
}

fn ssh_pty_program() -> String {
    #[cfg(target_os = "windows")]
    {
        let sys = std::path::Path::new(r"C:\Windows\System32\OpenSSH\ssh.exe");
        if sys.is_file() {
            return sys.to_string_lossy().into_owned();
        }
        "ssh.exe".to_string()
    }
    #[cfg(not(target_os = "windows"))]
    {
        "ssh".to_string()
    }
}

fn expand_tilde_path(p: &str) -> String {
    if let Some(rest) = p.strip_prefix("~/").or_else(|| p.strip_prefix("~\\")) {
        if let Some(home) = dirs::home_dir() {
            return home.join(rest).to_string_lossy().into_owned();
        }
    }
    p.to_string()
}

fn resolve_ssh_pty_command(state: &AppState, host_id: &str) -> Option<(String, String, Vec<String>)> {
    if cfg!(any(target_os = "android", target_os = "ios")) {
        return None;
    }
    let host = state
        .hosts
        .lock()
        .unwrap()
        .iter()
        .find(|h| h.id == host_id)
        .cloned()?;
    let target = state.resolved_ssh_target(host_id).ok()?;

    let alias_trimmed = host.alias.trim();
    let alias_is_ssh_token = !alias_trimmed.is_empty()
        && !alias_trimmed.chars().any(char::is_whitespace);
    let host_addr = target.host.trim();
    let user = target.user.trim();

    let dest = if host.source == "ssh_config" && alias_is_ssh_token {
        if !user.is_empty() {
            format!("{user}@{alias_trimmed}")
        } else {
            alias_trimmed.to_string()
        }
    } else if !host_addr.is_empty() {
        if !user.is_empty() {
            format!("{user}@{host_addr}")
        } else {
            host_addr.to_string()
        }
    } else if alias_is_ssh_token {
        if !user.is_empty() {
            format!("{user}@{alias_trimmed}")
        } else {
            alias_trimmed.to_string()
        }
    } else {
        return None;
    };

    let mut args = vec![
        "-tt".to_string(),
        "-o".to_string(),
        "ServerAliveInterval=15".to_string(),
        "-o".to_string(),
        "ServerAliveCountMax=3".to_string(),
        "-o".to_string(),
        "StrictHostKeyChecking=accept-new".to_string(),
    ];

    if target.port > 0 && target.port != 22 {
        args.push("-p".to_string());
        args.push(target.port.to_string());
    }
    if !target.identity_file.trim().is_empty() {
        args.push("-i".to_string());
        args.push(expand_tilde_path(target.identity_file.trim()));
    }
    if !target.proxy_jump.trim().is_empty() {
        args.push("-J".to_string());
        args.push(target.proxy_jump.trim().to_string());
    }
    args.push(dest);

    let title_label = if !alias_trimmed.is_empty() {
        alias_trimmed
    } else if !host_addr.is_empty() {
        host_addr
    } else {
        host_id
    };
    let title = format!("ssh:{title_label}");

    Some((title, ssh_pty_program(), args))
}

async fn resolve_pty_remote_target(state: &AppState, host_id: &str) -> Result<(String, String, String)> {
    let peer_ip = state
        .resolved_peer_address(host_id)
        .ok_or_else(|| anyhow::anyhow!("找不到目标主机地址"))?;
    let peer_tok = state.peer_auth_token_for_host(host_id, &peer_ip);
    let mut client_tok = state.client_token_for_host(host_id, &peer_ip);
    if !peer_tok.is_empty() && client_tok.is_empty() {
        if let Some((tok, _)) = state
            .ensure_same_account_auto_auth(host_id, &peer_ip, &peer_tok)
            .await
        {
            client_tok = tok;
        }
    }
    if peer_tok.is_empty() && client_tok.is_empty() {
        anyhow::bail!("尚未与该主机配对或登录账号，无法打开零配置终端");
    }
    Ok((peer_ip, peer_tok, client_tok))
}

async fn write_response(stream: &mut TcpStream, status: u16, content_type: &str, body: &[u8]) -> Result<()> {
    let reason = match status {
        200 => "OK",
        400 => "Bad Request",
        401 => "Unauthorized",
        403 => "Forbidden",
        404 => "Not Found",
        _ => "Error",
    };
    let header = format!(
        "HTTP/1.1 {status} {reason}\r\nContent-Type: {content_type}\r\nContent-Length: {}\r\nCache-Control: no-store\r\nX-Frame-Options: DENY\r\nX-Content-Type-Options: nosniff\r\nReferrer-Policy: no-referrer\r\nConnection: close\r\n\r\n",
        body.len()
    );
    stream.write_all(header.as_bytes()).await?;
    stream.write_all(body).await?;
    stream.flush().await?;
    Ok(())
}

fn find_subsequence(haystack: &[u8], needle: &[u8]) -> Option<usize> {
    haystack.windows(needle.len()).position(|w| w == needle)
}

#[cfg(test)]
mod local_api_security_tests {
    use super::*;
    use tokio::io::{AsyncReadExt, AsyncWriteExt};

    async fn raw_http_request(port: u16, raw: &str) -> String {
        let mut s = TcpStream::connect(("127.0.0.1", port)).await.unwrap();
        s.write_all(raw.as_bytes()).await.unwrap();
        let mut resp = Vec::new();
        let _ = s.read_to_end(&mut resp).await;
        String::from_utf8_lossy(&resp).to_string()
    }

    #[tokio::test]
    async fn local_ui_api_blocks_dns_rebinding_csrf_and_unauthenticated_requests() {
        let tmp_dir = std::env::temp_dir().join(format!(
            "nodedeck-server-test-{}",
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap_or_default()
                .as_nanos()
        ));
        let _ = std::fs::create_dir_all(&tmp_dir);
        let state = AppState::new_with_state_dir(Some(tmp_dir.clone())).expect("AppState::new_with_state_dir");
        let port = start_http_api(Arc::clone(&state)).await.expect("start_http_api");
        let token = std::fs::read_to_string(state.state_dir.join("ui-token.txt"))
            .expect("ui-token.txt written")
            .trim()
            .to_string();
        assert_eq!(token.len(), 64);

        // 1. DNS rebinding Host header MUST return 403 Forbidden
        let r_dns = raw_http_request(
            port,
            &format!("GET /api/state HTTP/1.1\r\nHost: evil.attacker.test:{port}\r\nX-NodeDeck-UI-Token: {token}\r\nConnection: close\r\n\r\n"),
        )
        .await;
        assert!(r_dns.starts_with("HTTP/1.1 403 Forbidden"), "DNS rebinding must be rejected: {r_dns}");

        // 2. Cross-origin CSRF Origin header MUST return 403 Forbidden
        let r_csrf = raw_http_request(
            port,
            &format!("POST /api/local_host/start HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nOrigin: https://evil.example\r\nX-NodeDeck-UI-Token: {token}\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{{}}"),
        )
        .await;
        assert!(r_csrf.starts_with("HTTP/1.1 403 Forbidden"), "Cross-origin must be rejected: {r_csrf}");

        // 3. Missing X-NodeDeck-UI-Token MUST return 401 Unauthorized
        let r_no_tok = raw_http_request(
            port,
            &format!("GET /api/state HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nConnection: close\r\n\r\n"),
        )
        .await;
        assert!(r_no_tok.starts_with("HTTP/1.1 401 Unauthorized"), "Unauthenticated /api/state must be 401: {r_no_tok}");

        // 4. Wrong X-NodeDeck-UI-Token MUST return 401 Unauthorized
        let r_bad_tok = raw_http_request(
            port,
            &format!("GET /api/state HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nX-NodeDeck-UI-Token: deadbeef\r\nConnection: close\r\n\r\n"),
        )
        .await;
        assert!(r_bad_tok.starts_with("HTTP/1.1 401 Unauthorized"), "Invalid token must be 401: {r_bad_tok}");

        // 5. GET / injects window.__NODEDECK_UI_TOKEN__ and sets X-Frame-Options: DENY
        let r_index = raw_http_request(
            port,
            &format!("GET / HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nConnection: close\r\n\r\n"),
        )
        .await;
        assert!(r_index.starts_with("HTTP/1.1 200 OK"), "GET / must succeed");
        assert!(r_index.contains("X-Frame-Options: DENY"));
        assert!(r_index.contains("__NODEDECK_UI_TOKEN__"));
        assert!(r_index.contains(&token));

        // 6. Valid /api/state with Host + same-origin Origin + valid X-NodeDeck-UI-Token succeeds 200 OK
        let r_ok = raw_http_request(
            port,
            &format!("GET /api/state HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nOrigin: http://127.0.0.1:{port}\r\nX-NodeDeck-UI-Token: {token}\r\nConnection: close\r\n\r\n"),
        )
        .await;
        assert!(r_ok.starts_with("HTTP/1.1 200 OK"), "Authenticated /api/state must succeed: {r_ok}");
    }

    #[tokio::test]
    async fn sse_events_stream_authenticates_and_pushes_realtime_events() {
        let tmp = std::env::temp_dir().join(format!("nd-sse-test-{}", rand::random::<u32>()));
        let state = AppState::new_with_state_dir(Some(tmp.clone())).expect("AppState::new_with_state_dir");
        let (port, token) = start_http_api_with_options(Arc::clone(&state), 0, None)
            .await
            .expect("start_http_api_with_options");

        // 1. Unauthenticated SSE must be 401
        let r_unauth = raw_http_request(
            port,
            &format!("GET /api/events HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nConnection: close\r\n\r\n"),
        )
        .await;
        assert!(r_unauth.starts_with("HTTP/1.1 401 Unauthorized"));

        // 2. Authenticated via `?token=` query parameter streams initial comment + live events
        let mut s = TcpStream::connect(("127.0.0.1", port)).await.unwrap();
        let req = format!(
            "GET /api/events?token={token} HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nAccept: text/event-stream\r\n\r\n"
        );
        s.write_all(req.as_bytes()).await.unwrap();

        let mut buf = [0u8; 2048];
        let n1 = tokio::time::timeout(Duration::from_secs(2), s.read(&mut buf))
            .await
            .expect("SSE headers timeout")
            .unwrap();
        let head = String::from_utf8_lossy(&buf[..n1]);
        assert!(head.starts_with("HTTP/1.1 200 OK"), "unexpected SSE head: {head}");
        assert!(head.contains("text/event-stream"));

        // Emit a real-time event and verify it arrives over SSE
        state.emit_event("state_changed", json!({ "source": "unit_test" }));
        let mut received = head.to_string();
        let deadline = tokio::time::Instant::now() + Duration::from_secs(2);
        while !received.contains("unit_test") && tokio::time::Instant::now() < deadline {
            if let Ok(Ok(n)) = tokio::time::timeout(Duration::from_millis(400), s.read(&mut buf)).await {
                if n == 0 {
                    break;
                }
                received.push_str(&String::from_utf8_lossy(&buf[..n]));
            }
        }
        assert!(
            received.contains("event: state_changed") && received.contains("unit_test"),
            "expected state_changed SSE frame, got: {received}"
        );
        drop(s);
        let _ = std::fs::remove_dir_all(&tmp);
    }

    #[tokio::test]
    async fn engine_parity_endpoints_roundtrip_display_permissions_vscode_and_mounts() {
        let tmp = std::env::temp_dir().join(format!("nd-parity-test-{}", rand::random::<u32>()));
        let state = AppState::new_with_state_dir(Some(tmp.clone())).expect("AppState");
        let (port, token) = start_http_api_with_options(Arc::clone(&state), 0, None)
            .await
            .expect("start_http_api_with_options");

        // 1. GET /api/local-host/display-privacy
        let r_dp = raw_http_request(
            port,
            &format!("GET /api/local-host/display-privacy HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nX-NodeDeck-UI-Token: {token}\r\nConnection: close\r\n\r\n"),
        )
        .await;
        assert!(r_dp.starts_with("HTTP/1.1 200 OK"), "display-privacy failed: {r_dp}");
        assert!(r_dp.contains("\"privacy_active\""));

        // 2. GET /api/local-host/permissions
        let r_perm = raw_http_request(
            port,
            &format!("GET /api/local-host/permissions HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nX-NodeDeck-UI-Token: {token}\r\nConnection: close\r\n\r\n"),
        )
        .await;
        assert!(r_perm.starts_with("HTTP/1.1 200 OK"), "permissions failed: {r_perm}");
        assert!(r_perm.contains("\"screen_recording\""));

        // 3. GET /api/ops/vscode/workspaces
        let r_vs = raw_http_request(
            port,
            &format!("GET /api/ops/vscode/workspaces HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nX-NodeDeck-UI-Token: {token}\r\nConnection: close\r\n\r\n"),
        )
        .await;
        assert!(r_vs.starts_with("HTTP/1.1 200 OK"), "vscode workspaces failed: {r_vs}");
        assert!(r_vs.contains("\"workspaces\""));

        // 4. POST /api/mounts/upsert -> GET /api/mounts -> POST /api/mounts/delete
        let payload = json!({
            "mount": {
                "id": "mnt-smoke-1",
                "hostAlias": "gpu-box",
                "label": "Work",
                "remotePath": "/home/dev/work",
                "localPath": "/tmp/nd-smoke-mnt",
                "autoMount": false
            }
        })
        .to_string();
        let r_up = raw_http_request(
            port,
            &format!("POST /api/mounts/upsert HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nX-NodeDeck-UI-Token: {token}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}", payload.len(), payload),
        )
        .await;
        assert!(r_up.starts_with("HTTP/1.1 200 OK"), "mounts upsert failed: {r_up}");
        assert!(r_up.contains("mnt-smoke-1"));

        let r_get = raw_http_request(
            port,
            &format!("GET /api/mounts HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nX-NodeDeck-UI-Token: {token}\r\nConnection: close\r\n\r\n"),
        )
        .await;
        assert!(r_get.starts_with("HTTP/1.1 200 OK") && r_get.contains("mnt-smoke-1"));

        let del_payload = json!({ "id": "mnt-smoke-1" }).to_string();
        let r_del = raw_http_request(
            port,
            &format!("POST /api/mounts/delete HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nX-NodeDeck-UI-Token: {token}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}", del_payload.len(), del_payload),
        )
        .await;
        assert!(r_del.starts_with("HTTP/1.1 200 OK") && !r_del.contains("mnt-smoke-1"));

        let _ = std::fs::remove_dir_all(&tmp);
    }

    #[tokio::test]
    async fn lan_and_pty_local_api_roundtrip() {
        let tmp = std::env::temp_dir().join(format!("nd-lan-pty-api-{}", rand::random::<u32>()));
        let state = AppState::new_with_state_dir(Some(tmp.clone())).expect("AppState");
        let (port, token) = start_http_api_with_options(Arc::clone(&state), 0, None)
            .await
            .expect("start_http_api_with_options");

        // 1. GET /api/lan/peers returns peers & pending_incoming arrays
        let r_lan = raw_http_request(
            port,
            &format!("GET /api/lan/peers HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nX-NodeDeck-UI-Token: {token}\r\nConnection: close\r\n\r\n"),
        )
        .await;
        assert!(r_lan.starts_with("HTTP/1.1 200 OK") && r_lan.contains("\"peers\"") && r_lan.contains("\"pending_incoming\""));

        // 2. POST /api/pty/{open,list,resize,close} for "self"
        let pty_open_body = json!({ "host_id": "self", "cols": 90, "rows": 28 }).to_string();
        let r_pty_open = raw_http_request(
            port,
            &format!("POST /api/pty/open HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nX-NodeDeck-UI-Token: {token}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}", pty_open_body.len(), pty_open_body),
        )
        .await;
        assert!(r_pty_open.starts_with("HTTP/1.1 200 OK"), "pty/open failed: {r_pty_open}");
        let body_idx = r_pty_open.find("\r\n\r\n").unwrap() + 4;
        let open_json: Value = serde_json::from_str(&r_pty_open[body_idx..]).unwrap();
        let sid = open_json["session_id"].as_str().unwrap().to_string();
        assert!(!sid.is_empty());

        let pty_list_body = json!({ "host_id": "self" }).to_string();
        let r_pty_list = raw_http_request(
            port,
            &format!("POST /api/pty/list HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nX-NodeDeck-UI-Token: {token}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}", pty_list_body.len(), pty_list_body),
        )
        .await;
        assert!(r_pty_list.starts_with("HTTP/1.1 200 OK") && r_pty_list.contains(&sid));

        let pty_close_body = json!({ "host_id": "self", "session_id": sid }).to_string();
        let r_pty_close = raw_http_request(
            port,
            &format!("POST /api/pty/close HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nX-NodeDeck-UI-Token: {token}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}", pty_close_body.len(), pty_close_body),
        )
        .await;
        assert!(r_pty_close.starts_with("HTTP/1.1 200 OK") && r_pty_close.contains("\"closed\":true"));

        let _ = std::fs::remove_dir_all(&tmp);
    }

    #[tokio::test]
    async fn v4_security_diagnostics_lock_settings_and_reconnect_endpoints() {
        std::env::set_var("NODEDECK_TEST_DRY_RUN_LOCK", "1");
        let tmp = std::env::temp_dir().join(format!("nd-v4-sec-test-{}", rand::random::<u32>()));
        let state = AppState::new_with_state_dir(Some(tmp.clone())).expect("AppState");
        let (port, token) = start_http_api_with_options(Arc::clone(&state), 0, None)
            .await
            .expect("start_http_api_with_options");

        // 1. auto_lock_on_disconnect persists via POST /api/settings across reloads
        let set_body = json!({ "auto_lock_on_disconnect": true }).to_string();
        let r_set = raw_http_request(
            port,
            &format!(
                "POST /api/settings HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nX-NodeDeck-UI-Token: {token}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                set_body.len(),
                set_body
            ),
        )
        .await;
        assert!(r_set.starts_with("HTTP/1.1 200 OK"), "settings update failed: {r_set}");
        assert!(r_set.contains("\"auto_lock_on_disconnect\":true"));
        let reloaded = AppState::new_with_state_dir(Some(tmp.clone())).expect("reload AppState");
        assert!(reloaded.settings.lock().unwrap().auto_lock_on_disconnect);

        // 2. POST /api/local-host/lock-screen & POST /api/hosts/lock-screen (self) work in dry-run mode
        let r_lock_local = raw_http_request(
            port,
            &format!(
                "POST /api/local-host/lock-screen HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nX-NodeDeck-UI-Token: {token}\r\nContent-Type: application/json\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{{}}"
            ),
        )
        .await;
        assert!(
            r_lock_local.starts_with("HTTP/1.1 200 OK") && r_lock_local.contains("\"method\":\"dry_run\""),
            "local lock-screen failed: {r_lock_local}"
        );

        let lock_self_body = json!({ "host_id": "self" }).to_string();
        let r_lock_self = raw_http_request(
            port,
            &format!(
                "POST /api/hosts/lock-screen HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nX-NodeDeck-UI-Token: {token}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                lock_self_body.len(),
                lock_self_body
            ),
        )
        .await;
        assert!(
            r_lock_self.starts_with("HTTP/1.1 200 OK") && r_lock_self.contains("\"method\":\"dry_run\""),
            "hosts lock-screen self failed: {r_lock_self}"
        );

        // 3. POST /api/diagnostics/export scrubs secrets and rejects system paths
        std::fs::write(
            tmp.join("stream-last.log"),
            "FIRST_FRAME_DECODED\nAuthorization: Bearer top_secret_leak_check\n",
        )
        .unwrap();
        let diag_out = tmp.join("api-exported-diag.json");
        let diag_body = json!({ "output_path": diag_out.to_string_lossy() }).to_string();
        let r_diag = raw_http_request(
            port,
            &format!(
                "POST /api/diagnostics/export HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nX-NodeDeck-UI-Token: {token}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                diag_body.len(),
                diag_body
            ),
        )
        .await;
        assert!(r_diag.starts_with("HTTP/1.1 200 OK"), "diagnostics export failed: {r_diag}");
        assert!(r_diag.contains("\"ok\":true") && r_diag.contains("\"bytes\":"));
        let exported_raw = std::fs::read_to_string(&diag_out).expect("read exported diagnostics");
        let exported_json: Value = serde_json::from_str(&exported_raw).expect("valid JSON");
        assert_eq!(exported_json["engine_version"].as_str(), Some(crate::diagnostics::ENGINE_VERSION));
        assert_eq!(exported_json["local_host"]["auto_lock_on_disconnect"].as_bool(), Some(true));
        assert!(!exported_raw.contains("top_secret_leak_check"));

        let bad_diag_body = json!({ "output_path": "/etc/nodedeck-bad.json" }).to_string();
        let r_bad_diag = raw_http_request(
            port,
            &format!(
                "POST /api/diagnostics/export HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nX-NodeDeck-UI-Token: {token}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                bad_diag_body.len(),
                bad_diag_body
            ),
        )
        .await;
        assert!(r_bad_diag.starts_with("HTTP/1.1 400 Bad Request"));

        // 4. POST /api/stream/reconnect routes cleanly (errors with explicit message when no prior stream)
        let r_reconn = raw_http_request(
            port,
            &format!(
                "POST /api/stream/reconnect HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nX-NodeDeck-UI-Token: {token}\r\nContent-Type: application/json\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{{}}"
            ),
        )
        .await;
        assert!(
            r_reconn.starts_with("HTTP/1.1 400 Bad Request")
                && r_reconn.contains("No active or previous stream session"),
            "unexpected reconnect response: {r_reconn}"
        );

        let _ = std::fs::remove_dir_all(&tmp);
    }

    #[tokio::test]
    async fn stream_stall_and_recovered_sse_events_deliver_expected_payload() {
        let tmp = std::env::temp_dir().join(format!("nd-stall-sse-{}", rand::random::<u32>()));
        let state = AppState::new_with_state_dir(Some(tmp.clone())).expect("AppState");
        let (port, token) = start_http_api_with_options(Arc::clone(&state), 0, None)
            .await
            .expect("start_http_api_with_options");

        let mut s = TcpStream::connect(("127.0.0.1", port)).await.unwrap();
        let req = format!(
            "GET /api/events?token={token} HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nAccept: text/event-stream\r\n\r\n"
        );
        s.write_all(req.as_bytes()).await.unwrap();

        let mut buf = [0u8; 4096];
        let n1 = tokio::time::timeout(Duration::from_secs(2), s.read(&mut buf))
            .await
            .expect("SSE headers timeout")
            .unwrap();
        let mut received = String::from_utf8_lossy(&buf[..n1]).to_string();
        assert!(received.starts_with("HTTP/1.1 200 OK"));

        state.emit_stream_stall("host-1", "gpu-box", "0 FPS for 7s", 7, true);
        state.emit_stream_recovered("host-1", "gpu-box");

        let deadline = tokio::time::Instant::now() + Duration::from_secs(2);
        while (!received.contains("event: stream_stall")
            || !received.contains("event: stream_recovered"))
            && tokio::time::Instant::now() < deadline
        {
            if let Ok(Ok(n)) = tokio::time::timeout(Duration::from_millis(300), s.read(&mut buf)).await {
                if n == 0 {
                    break;
                }
                received.push_str(&String::from_utf8_lossy(&buf[..n]));
            }
        }
        assert!(received.contains("event: stream_stall"), "missing stream_stall: {received}");
        assert!(received.contains("\"stall_sec\":7") && received.contains("\"recoverable\":true"));
        assert!(received.contains("event: stream_recovered"), "missing stream_recovered: {received}");
        drop(s);
        let _ = std::fs::remove_dir_all(&tmp);
    }

    #[tokio::test]
    async fn stream_prepare_teardown_switch_display_and_remote_mic_api_roundtrip() {
        let tmp = std::env::temp_dir().join(format!("nd-stream-mic-api-{}", rand::random::<u32>()));
        let state = AppState::new_with_state_dir(Some(tmp.clone())).expect("AppState");
        let (port, token) = start_http_api_with_options(Arc::clone(&state), 0, None)
            .await
            .expect("start_http_api_with_options");

        // 1. POST /api/stream/prepare validation: empty host_id & unknown host_id -> 400
        let empty_prep = json!({ "host_id": "", "texture_port": 12345, "texture_token": "abcd" }).to_string();
        let r_prep_empty = raw_http_request(
            port,
            &format!(
                "POST /api/stream/prepare HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nX-NodeDeck-UI-Token: {token}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                empty_prep.len(),
                empty_prep
            ),
        )
        .await;
        assert!(r_prep_empty.starts_with("HTTP/1.1 400 Bad Request"), "expected 400: {r_prep_empty}");

        let bad_prep = json!({ "host_id": "nonexistent-host", "texture_port": 12345, "texture_token": "abcd" }).to_string();
        let r_prep_bad = raw_http_request(
            port,
            &format!(
                "POST /api/stream/prepare HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nX-NodeDeck-UI-Token: {token}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                bad_prep.len(),
                bad_prep
            ),
        )
        .await;
        assert!(
            r_prep_bad.starts_with("HTTP/1.1 400 Bad Request") && r_prep_bad.contains("Host not found"),
            "unexpected prepare response: {r_prep_bad}"
        );

        // 2. POST /api/stream/switch-display rejects invalid display mode cleanly
        let bad_disp = json!({ "host_id": "self", "mode": "bogus_mode" }).to_string();
        let r_disp_bad = raw_http_request(
            port,
            &format!(
                "POST /api/stream/switch-display HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nX-NodeDeck-UI-Token: {token}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                bad_disp.len(),
                bad_disp
            ),
        )
        .await;
        assert!(
            r_disp_bad.starts_with("HTTP/1.1 400 Bad Request") && r_disp_bad.contains("Invalid display mode"),
            "unexpected switch-display response: {r_disp_bad}"
        );

        // 2b. POST /api/stream/switch-display rejects mode=physical with missing display_id
        let bad_phys = json!({ "host_id": "self", "mode": "physical" }).to_string();
        let r_phys_bad = raw_http_request(
            port,
            &format!(
                "POST /api/stream/switch-display HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nX-NodeDeck-UI-Token: {token}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                bad_phys.len(),
                bad_phys
            ),
        )
        .await;
        assert!(
            r_phys_bad.starts_with("HTTP/1.1 400 Bad Request") && r_phys_bad.contains("display_id is required"),
            "unexpected physical switch-display response: {r_phys_bad}"
        );

        // 2c. GET /api/hosts/displays?host_id=self returns valid display status JSON
        let r_displays = raw_http_request(
            port,
            &format!("GET /api/hosts/displays?host_id=self HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nX-NodeDeck-UI-Token: {token}\r\nConnection: close\r\n\r\n"),
        )
        .await;
        assert!(
            r_displays.starts_with("HTTP/1.1 200 OK")
                && r_displays.contains("\"displays\"")
                && r_displays.contains("\"active_display_id\""),
            "unexpected displays response: {r_displays}"
        );

        // 3. GET /api/stream/mic/status returns inactive baseline
        let r_mic0 = raw_http_request(
            port,
            &format!("GET /api/stream/mic/status HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nX-NodeDeck-UI-Token: {token}\r\nConnection: close\r\n\r\n"),
        )
        .await;
        assert!(
            r_mic0.starts_with("HTTP/1.1 200 OK")
                && r_mic0.contains("\"ok\":true")
                && r_mic0.contains("\"active\":false")
                && r_mic0.contains("\"packets_tx\":0"),
            "unexpected mic status: {r_mic0}"
        );

        // 4. End-to-end loopback: PeerFS receiver + Engine /api/stream/mic/{start,push-test,status,stop} + /api/stream/teardown
        let peer_tok = crate::peer_fs::derive_auth_token("e2e-mic-net", "e2e-mic-sec");
        let peer_dir = tmp.join("peer-rx");
        std::fs::create_dir_all(&peer_dir).unwrap();
        let rx_mic = Arc::new(crate::remote_mic::RemoteMicManager::new());
        let (peer_port, peer_srv) = crate::peer_fs::spawn_test_peer_server(
            peer_tok.clone(),
            Arc::clone(&rx_mic),
            peer_dir,
        )
        .await;

        // Register a mock remote host pointing to 127.0.0.1 with the LAN peer_token
        let h: HostRecord = serde_json::from_value(json!({
            "id": "mic-loopback-host",
            "alias": "LoopbackHost",
            "hostname": "127.0.0.1",
            "lan_ip": "127.0.0.1",
            "platform": "macos"
        }))
        .expect("HostRecord");
        state.upsert_host_record(h, false);
        state.remembered_auth.save_remembered(
            &peer_tok,
            &["peer_token:mic-loopback-host", "peer_token:127.0.0.1"],
        );

        // Start remote mic via Engine API
        let start_body = json!({
            "host_id": "mic-loopback-host",
            "sample_rate": 48000,
            "channels": 1,
            "peer_port": peer_port
        })
        .to_string();
        let r_start = raw_http_request(
            port,
            &format!(
                "POST /api/stream/mic/start HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nX-NodeDeck-UI-Token: {token}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                start_body.len(),
                start_body
            ),
        )
        .await;
        assert!(
            r_start.starts_with("HTTP/1.1 200 OK")
                && r_start.contains("\"active\":true")
                && r_start.contains("\"sink_name\":\"buffer\""),
            "mic start failed: {r_start}"
        );
        assert!(rx_mic.receiver_status().active);

        // Push a real PCM16LE sine test frame through Engine API -> PeerFS receiver
        let push_body = json!({ "host_id": "mic-loopback-host" }).to_string();
        let r_push = raw_http_request(
            port,
            &format!(
                "POST /api/stream/mic/push-test HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nX-NodeDeck-UI-Token: {token}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                push_body.len(),
                push_body
            ),
        )
        .await;
        assert!(
            r_push.starts_with("HTTP/1.1 200 OK")
                && r_push.contains("\"ok\":true")
                && r_push.contains("\"bytes\":1920"),
            "mic push-test failed: {r_push}"
        );
        assert!(rx_mic.receiver_status().packets_rx >= 1);
        assert!(rx_mic.receiver_status().bytes_rx >= 1920);

        // Verify GET /api/stream/mic/status reports active + non-zero packets_tx
        let r_mic1 = raw_http_request(
            port,
            &format!("GET /api/stream/mic/status HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nX-NodeDeck-UI-Token: {token}\r\nConnection: close\r\n\r\n"),
        )
        .await;
        assert!(
            r_mic1.starts_with("HTTP/1.1 200 OK")
                && r_mic1.contains("\"active\":true")
                && r_mic1.contains("\"host_id\":\"mic-loopback-host\""),
            "unexpected active mic status: {r_mic1}"
        );

        // POST /api/stream/teardown MUST stop remote mic passthrough AND close remote receiver!
        let r_td = raw_http_request(
            port,
            &format!(
                "POST /api/stream/teardown HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nX-NodeDeck-UI-Token: {token}\r\nContent-Type: application/json\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{{}}"
            ),
        )
        .await;
        assert!(
            r_td.starts_with("HTTP/1.1 200 OK") && r_td.contains("\"stopped\":true"),
            "stream teardown failed: {r_td}"
        );
        assert!(!state.remote_mic.sender_status().active);
        assert!(!rx_mic.receiver_status().active);

        // POST /api/stream/mic/stop is also cleanly idempotent
        let r_stop = raw_http_request(
            port,
            &format!(
                "POST /api/stream/mic/stop HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nX-NodeDeck-UI-Token: {token}\r\nContent-Type: application/json\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{{}}"
            ),
        )
        .await;
        assert!(
            r_stop.starts_with("HTTP/1.1 200 OK") && r_stop.contains("\"active\":false"),
            "mic stop failed: {r_stop}"
        );

        peer_srv.abort();
        let _ = std::fs::remove_dir_all(&tmp);
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn ssh_pty_fallback_routes_list_reattach_input_poll_resize_and_close() {
        let tmp = std::env::temp_dir().join(format!("nd-ssh-pty-test-{}", rand::random::<u32>()));
        let state = AppState::new_with_state_dir(Some(tmp.clone())).expect("AppState");

        // Register an SSH-only host (no virtual_ip, no lan_ip, source = ssh_config)
        let ssh_host: HostRecord = serde_json::from_value(json!({
            "id": "ssh-cloud-vm-0-10-ubuntu",
            "alias": "cloud-vm-0-10-ubuntu",
            "hostname": "198.51.100.10",
            "ssh_user": "ubuntu",
            "ssh_port": 2222,
            "identity_file": "~/.ssh/id_test",
            "proxy_jump": "bastion",
            "source": "ssh_config",
            "platform": "linux"
        }))
        .expect("HostRecord");
        state.upsert_host_record(ssh_host, false);

        // Verify SSH command construction
        assert!(!host_has_peer_fs_candidate(&state, "ssh-cloud-vm-0-10-ubuntu"));
        let (title, program, args) =
            resolve_ssh_pty_command(&state, "ssh-cloud-vm-0-10-ubuntu").expect("ssh cmd");
        assert_eq!(title, "ssh:cloud-vm-0-10-ubuntu");
        assert_eq!(program, "ssh");
        assert!(args.contains(&"-tt".to_string()));
        assert!(args.contains(&"ServerAliveInterval=15".to_string()));
        assert!(args.contains(&"ServerAliveCountMax=3".to_string()));
        assert!(args.contains(&"StrictHostKeyChecking=accept-new".to_string()));
        assert!(args.contains(&"-p".to_string()) && args.contains(&"2222".to_string()));
        assert!(args.contains(&"-J".to_string()) && args.contains(&"bastion".to_string()));
        assert_eq!(args.last().map(String::as_str), Some("ubuntu@cloud-vm-0-10-ubuntu"));

        // 1. /api/pty/list on SSH-only host succeeds with empty list + transport = ssh_pty
        let list0 = dispatch_pty_api(
            "POST",
            "/api/pty/list",
            json!({ "host_id": "ssh-cloud-vm-0-10-ubuntu" }),
            &state,
        )
        .await
        .expect("list0");
        assert_eq!(list0["ok"], json!(true));
        assert_eq!(list0["transport"], json!("ssh_pty"));
        assert_eq!(list0["sessions"].as_array().unwrap().len(), 0);

        // 2. Spawn a local self session AND a mock SSH-bridge session for the remote host
        let self_sess = state.pty.open_or_attach(None, Some(80), Some(24), None).expect("self");
        let ssh_sess = state
            .pty
            .open_custom_command(
                None,
                Some("ssh-cloud-vm-0-10-ubuntu"),
                "ssh:cloud-vm-0-10-ubuntu",
                "/bin/sh",
                &["-c".to_string(), "echo SSH_ROUTE_OK; cat".to_string()],
                Some(90),
                Some(25),
            )
            .expect("ssh_sess");
        assert!(ssh_sess.session_id.starts_with("ssh-"));

        // 3. /api/pty/list isolates remote SSH sessions from local self sessions
        let list_remote = dispatch_pty_api(
            "POST",
            "/api/pty/list",
            json!({ "host_id": "ssh-cloud-vm-0-10-ubuntu" }),
            &state,
        )
        .await
        .expect("list_remote");
        assert_eq!(list_remote["transport"], json!("ssh_pty"));
        let remote_sessions = list_remote["sessions"].as_array().unwrap();
        assert_eq!(remote_sessions.len(), 1);
        assert_eq!(remote_sessions[0]["session_id"], json!(ssh_sess.session_id));

        let list_self = dispatch_pty_api("POST", "/api/pty/list", json!({ "host_id": "self" }), &state)
            .await
            .expect("list_self");
        let self_sessions = list_self["sessions"].as_array().unwrap();
        assert_eq!(self_sessions.len(), 1);
        assert_eq!(self_sessions[0]["session_id"], json!(self_sess.session_id));

        // 4. /api/pty/open re-attaches existing local SSH-bridge session via has_session
        let reattach = dispatch_pty_api(
            "POST",
            "/api/pty/open",
            json!({
                "host_id": "ssh-cloud-vm-0-10-ubuntu",
                "session_id": ssh_sess.session_id,
                "cols": 120,
                "rows": 36
            }),
            &state,
        )
        .await
        .expect("reattach");
        assert_eq!(reattach["ok"], json!(true));
        assert_eq!(reattach["transport"], json!("ssh_pty"));
        assert_eq!(reattach["cols"], json!(120));
        assert_eq!(reattach["rows"], json!(36));

        // 5. /api/pty/input, /api/pty/poll, /api/pty/resize, /api/pty/close route via has_session
        use base64::Engine as _;
        let data_b64 = base64::engine::general_purpose::STANDARD.encode(b"PING_SSH_PTY\n");
        let inp = dispatch_pty_api(
            "POST",
            "/api/pty/input",
            json!({
                "host_id": "ssh-cloud-vm-0-10-ubuntu",
                "session_id": ssh_sess.session_id,
                "data_b64": data_b64
            }),
            &state,
        )
        .await
        .expect("input");
        assert_eq!(inp["ok"], json!(true));

        let poll = dispatch_pty_api(
            "POST",
            "/api/pty/poll",
            json!({
                "host_id": "ssh-cloud-vm-0-10-ubuntu",
                "session_id": ssh_sess.session_id,
                "cursor": 0
            }),
            &state,
        )
        .await
        .expect("poll");
        assert_eq!(poll["ok"], json!(true));

        let rsz = dispatch_pty_api(
            "POST",
            "/api/pty/resize",
            json!({
                "host_id": "ssh-cloud-vm-0-10-ubuntu",
                "session_id": ssh_sess.session_id,
                "cols": 132,
                "rows": 40
            }),
            &state,
        )
        .await
        .expect("resize");
        assert_eq!(rsz["cols"], json!(132));
        assert_eq!(rsz["rows"], json!(40));

        let cls = dispatch_pty_api(
            "POST",
            "/api/pty/close",
            json!({
                "host_id": "ssh-cloud-vm-0-10-ubuntu",
                "session_id": ssh_sess.session_id
            }),
            &state,
        )
        .await
        .expect("close");
        assert_eq!(cls["closed"], json!(true));

        // Closing already-closed ssh- session is cleanly idempotent
        let cls2 = dispatch_pty_api(
            "POST",
            "/api/pty/close",
            json!({
                "host_id": "ssh-cloud-vm-0-10-ubuntu",
                "session_id": ssh_sess.session_id
            }),
            &state,
        )
        .await
        .expect("close2");
        assert_eq!(cls2["closed"], json!(false));

        let _ = state.pty.close(&self_sess.session_id);
        let _ = std::fs::remove_dir_all(&tmp);
    }

    #[tokio::test]
    async fn mesh_runtime_config_route_dispatches_cleanly() {
        let tmp = std::env::temp_dir().join(format!("nodedeck-mesh-cfg-test-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&tmp);
        std::fs::create_dir_all(&tmp).unwrap();
        let state = Arc::new(AppState::new_with_state_dir(Some(tmp.clone())).expect("state"));
        let res = dispatch_api("GET", "/api/mesh/runtime-config", "", json!({}), &state)
            .await
            .expect("GET /api/mesh/runtime-config must dispatch in dispatch_api");
        assert_eq!(res["ok"], json!(true));

        let push = dispatch_api(
            "POST",
            "/api/mesh/mobile-status",
            "",
            json!({
                "running": true,
                "peers": [{
                    "ipv4": "10.99.0.10",
                    "hostname": "MacBook",
                    "is_p2p": true,
                    "hop_count": 1,
                    "tunnel_proto": "udp",
                    "relay_via": "",
                    "latency_ms": 12.5,
                    "loss_rate_pct": 0.0
                }]
            }),
            &state,
        )
        .await
        .expect("POST /api/mesh/mobile-status");
        assert_eq!(push["ok"], json!(true));
        assert_eq!(push["peers_count"], json!(1));
        assert!(state.is_mesh_daemon_running());
        let snap = state.snapshot();
        assert!(snap.mesh.daemon_running);
        assert_eq!(snap.mesh.peers.len(), 1);
        assert_eq!(snap.mesh.peers[0].ipv4, "10.99.0.10");

        let stop = dispatch_api(
            "POST",
            "/api/mesh/mobile-status",
            "",
            json!({ "running": false, "peers": [] }),
            &state,
        )
        .await
        .expect("POST /api/mesh/mobile-status stop");
        assert_eq!(stop["running"], json!(false));
        assert!(!state.is_mesh_daemon_running());
        let _ = std::fs::remove_dir_all(&tmp);
    }

    #[tokio::test]
    async fn settings_auto_start_host_and_mounts_host_id_contract_roundtrip() {
        let tmp = std::env::temp_dir().join(format!("nodedeck-contract-audit-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&tmp);
        std::fs::create_dir_all(&tmp).unwrap();
        let state = Arc::new(AppState::new_with_state_dir(Some(tmp.clone())).expect("state"));

        // 1. POST /api/settings persists auto_start_host cleanly
        let s1 = dispatch_api(
            "POST",
            "/api/settings",
            "",
            json!({ "auto_start_host": true }),
            &state,
        )
        .await
        .expect("POST /api/settings true");
        assert_eq!(s1["state"]["settings"]["auto_start_host"], json!(true));
        let s2 = dispatch_api(
            "POST",
            "/api/settings",
            "",
            json!({ "auto_start_host": false }),
            &state,
        )
        .await
        .expect("POST /api/settings false");
        assert_eq!(s2["state"]["settings"]["auto_start_host"], json!(false));

        // 2. POST /api/mounts/upsert preserves host_id and accepts Flutter snake_case `name`
        let up = dispatch_api(
            "POST",
            "/api/mounts/upsert",
            "",
            json!({
                "id": "mnt-audit-1",
                "host_id": "host-win-42",
                "host_alias": "DA48",
                "name": "Projects",
                "remote_path": "C:/Projects",
                "local_path": "~/Mounts/DA48",
                "auto_mount": true
            }),
            &state,
        )
        .await
        .expect("POST /api/mounts/upsert");
        assert_eq!(up["mount"]["hostId"], json!("host-win-42"));
        assert_eq!(up["mount"]["hostAlias"], json!("DA48"));
        assert_eq!(up["mount"]["label"], json!("Projects"));

        let listed = dispatch_api("GET", "/api/mounts", "", json!({}), &state)
            .await
            .expect("GET /api/mounts");
        let arr = listed["mounts"].as_array().expect("mounts array");
        assert_eq!(arr.len(), 1);
        assert_eq!(arr[0]["hostId"], json!("host-win-42"));
        assert_eq!(arr[0]["label"], json!("Projects"));

        let _ = std::fs::remove_dir_all(&tmp);
    }
}
