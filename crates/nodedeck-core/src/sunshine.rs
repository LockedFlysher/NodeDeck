use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::collections::BTreeMap;
use std::fs;
use std::path::{Path, PathBuf};

use crate::models::ControlPlaneClientCert;

#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq, Eq)]
pub struct HostConfPatch {
    pub encoder: Option<String>,
    pub capture: Option<String>,
    pub adapter_name: Option<String>,
    pub port: Option<u16>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct SunshineServerInfo {
    pub hostname: String,
    pub app_version: String,
    pub gfe_version: String,
    pub https_port: u16,
    pub external_port: u16,
    pub codec_support: String,
    pub current_game: String,
    pub state: String,
}

/// Parses Sunshine/nodedeck-host `key = value` configuration files.
pub fn parse_host_conf(text: &str) -> BTreeMap<String, String> {
    let mut map = BTreeMap::new();
    for raw in text.lines() {
        let line = raw.trim();
        if line.is_empty() || line.starts_with('#') {
            continue;
        }
        if let Some((k, v)) = line.split_once('=') {
            map.insert(k.trim().to_string(), v.trim().to_string());
        }
    }
    map
}

fn is_corrupted_shell_path(val: &str) -> bool {
    val.starts_with("/bin/bash/")
        || val.starts_with("/bin/sh/")
        || val.starts_with("/bin/zsh/")
        || val.starts_with("/bin/dash/")
}

/// Writes/updates `host.conf` while preserving existing certificate/state paths,
/// auto-repairing legacy `/bin/bash/.config/...` systemd `%s` corruption, and
/// preserving Wayland-compatible capture settings unless explicitly overridden.
pub fn write_host_conf(conf_dir: &Path, conf_path: &Path, patch: &HostConfPatch) -> std::io::Result<()> {
    fs::create_dir_all(conf_dir)?;
    let apps_path = conf_dir.join("apps.json");
    if !apps_path.exists() {
        fs::write(
            &apps_path,
            "{\n  \"env\": {},\n  \"apps\": [{ \"name\": \"Desktop\", \"image-path\": \"desktop.png\" }]\n}\n",
        )?;
    }

    let existing = fs::read_to_string(conf_path).unwrap_or_default();
    let mut cfg = parse_host_conf(&existing);

    let defaults = [
        ("file_apps", conf_dir.join("apps.json")),
        ("file_state", conf_dir.join("host_state.json")),
        ("credentials_file", conf_dir.join("credentials.json")),
        ("pkey", conf_dir.join("host.key")),
        ("cert", conf_dir.join("host.cert")),
        ("log_path", conf_dir.join("host.log")),
    ];
    for (k, default_path) in defaults {
        let needs_repair = match cfg.get(k) {
            None => true,
            Some(v) => v.is_empty() || is_corrupted_shell_path(v),
        };
        if needs_repair {
            cfg.insert(k.to_string(), default_path.to_string_lossy().into_owned());
        }
    }
    cfg.entry("port".to_string()).or_insert_with(|| "47989".to_string());
    #[cfg(target_os = "windows")]
    {
        // Avoid 27s+ ViGEmBus driver probe stalls and duplicate tray icon on Windows hosts
        cfg.entry("system_tray".to_string()).or_insert_with(|| "disabled".to_string());
        cfg.entry("controller".to_string()).or_insert_with(|| "disabled".to_string());
    }

    if let Some(enc) = &patch.encoder {
        if enc.is_empty() || enc.eq_ignore_ascii_case("auto") {
            cfg.remove("encoder");
        } else {
            cfg.insert("encoder".to_string(), enc.clone());
        }
    }
    if let Some(cap) = &patch.capture {
        if cap.is_empty() || cap.eq_ignore_ascii_case("auto") {
            cfg.remove("capture");
        } else {
            cfg.insert("capture".to_string(), cap.clone());
        }
    }
    if let Some(adapter) = &patch.adapter_name {
        if adapter.is_empty() || adapter.eq_ignore_ascii_case("auto") {
            cfg.remove("adapter_name");
        } else {
            cfg.insert("adapter_name".to_string(), adapter.clone());
        }
    }
    if let Some(port) = patch.port {
        cfg.insert("port".to_string(), port.to_string());
    }

    let rendered: String = cfg
        .iter()
        .map(|(k, v)| format!("{k} = {v}\n"))
        .collect();
    if let Some(parent) = conf_path.parent() {
        fs::create_dir_all(parent)?;
    }
    fs::write(conf_path, rendered)
}

fn expand_home_path(p: &str) -> PathBuf {
    let trimmed = p.trim();
    if let Some(rest) = trimmed.strip_prefix("$HOME/").or_else(|| trimmed.strip_prefix("~/")) {
        if let Some(home) = dirs::home_dir() {
            return home.join(rest);
        }
    }
    PathBuf::from(trimmed)
}

/// Resolves the active `file_state` JSON path from `host.conf` (checking active
/// `~/.config/nodedeck/host/host.conf` first, then legacy `~/.config/nodedeck/host.conf`).
pub fn resolve_state_file_path(conf_dir: &Path) -> PathBuf {
    for cand in [conf_dir.join("host").join("host.conf"), conf_dir.join("host.conf")] {
        if cand.exists() {
            if let Ok(txt) = fs::read_to_string(&cand) {
                let cfg = parse_host_conf(&txt);
                if let Some(state_str) = cfg.get("file_state") {
                    if !state_str.is_empty() && !is_corrupted_shell_path(state_str) {
                        return expand_home_path(state_str);
                    }
                }
            }
        }
    }
    let nested = conf_dir.join("host").join("sunshine_state.json");
    if nested.exists() {
        return nested;
    }
    conf_dir.join("host_state.json")
}

/// Injects same-account Moonlight client certificates into Sunshine's `host_state.json`.
/// Returns `true` if any certificate was added or updated.
pub fn sync_client_certs_to_state(
    state_path: &Path,
    certs: &[ControlPlaneClientCert],
) -> std::io::Result<bool> {
    let mut doc: Value = fs::read_to_string(state_path)
        .ok()
        .and_then(|s| serde_json::from_str(&s).ok())
        .unwrap_or_else(|| json!({ "root": { "uniqueid": "0123456789ABCDEF", "named_devices": [] } }));

    if doc.get("root").is_none() {
        doc = json!({ "root": { "uniqueid": "0123456789ABCDEF", "named_devices": [] } });
    }
    let root = doc.get_mut("root").and_then(Value::as_object_mut).unwrap();
    if !root.get("named_devices").map(Value::is_array).unwrap_or(false) {
        root.insert("named_devices".to_string(), json!([]));
    }
    let devices = root
        .get_mut("named_devices")
        .and_then(Value::as_array_mut)
        .unwrap();

    let mut changed = false;
    for c in certs {
        let pem = c.cert_pem.trim();
        if pem.is_empty() || !pem.contains("BEGIN CERTIFICATE") {
            continue;
        }
        let name = if c.device_name.is_empty() {
            "NodeDeck".to_string()
        } else {
            format!("NodeDeck-{}", c.device_name)
        };
        let exists = devices.iter().any(|d| {
            d.get("cert")
                .and_then(Value::as_str)
                .map(|x| x.trim() == pem)
                .unwrap_or(false)
        });
        if !exists {
            devices.push(json!({
                "name": name,
                "cert": format!("{pem}\n"),
                "uuid": c.unique_id,
            }));
            changed = true;
        }
    }

    if changed {
        if let Some(parent) = state_path.parent() {
            fs::create_dir_all(parent)?;
        }
        fs::write(state_path, serde_json::to_string_pretty(&doc).unwrap())?;
    }
    Ok(changed)
}

/// Removes either a single client certificate (`Some(pem)`) or ALL paired client certificates (`None`)
/// from Sunshine's `host_state.json`. Used when a host changes/resets its local access password,
/// revokes trusted devices, or when an ephemeral one-time client disconnects.
pub fn revoke_client_certs_from_state(
    state_path: &Path,
    matching_cert_pem: Option<&str>,
) -> std::io::Result<bool> {
    let Ok(raw) = fs::read_to_string(state_path) else {
        return Ok(false);
    };
    let Ok(mut doc) = serde_json::from_str::<Value>(&raw) else {
        return Ok(false);
    };
    let Some(devices) = doc
        .get_mut("root")
        .and_then(Value::as_object_mut)
        .and_then(|r| r.get_mut("named_devices"))
        .and_then(Value::as_array_mut)
    else {
        return Ok(false);
    };
    let before = devices.len();
    match matching_cert_pem.map(str::trim).filter(|s| !s.is_empty()) {
        Some(target) => {
            devices.retain(|d| {
                d.get("cert")
                    .and_then(Value::as_str)
                    .map(|x| x.trim() != target)
                    .unwrap_or(true)
            });
        }
        None => {
            devices.clear();
        }
    }
    let changed = devices.len() != before;
    if changed {
        fs::write(state_path, serde_json::to_string_pretty(&doc).unwrap())?;
    }
    Ok(changed)
}

/// Removes a client certificate matching `cert_pem` from Sunshine `host_state.json`.
/// Used for instant ephemeral revocation when a temporary collaboration session disconnects.
pub fn remove_client_cert_from_state(state_path: &Path, cert_pem: &str) -> std::io::Result<bool> {
    let target = cert_pem.trim();
    if target.is_empty() || !state_path.exists() {
        return Ok(false);
    }
    let raw = fs::read_to_string(state_path)?;
    let mut doc: serde_json::Value = match serde_json::from_str(&raw) {
        Ok(v) => v,
        Err(_) => return Ok(false),
    };
    let Some(arr) = doc
        .get_mut("root")
        .and_then(|r| r.get_mut("named_devices"))
        .and_then(|d| d.as_array_mut())
    else {
        return Ok(false);
    };
    let before = arr.len();
    arr.retain(|entry| {
        entry
            .get("cert")
            .and_then(|c| c.as_str())
            .map(|c| c.trim() != target)
            .unwrap_or(true)
    });
    let changed = arr.len() != before;
    if changed {
        fs::write(state_path, serde_json::to_string_pretty(&doc).unwrap())?;
    }
    Ok(changed)
}

/// Lightweight tag extractor for Sunshine `/serverinfo` XML responses (avoids heavy XML deps).
pub fn parse_server_info_xml(xml: &str) -> SunshineServerInfo {
    SunshineServerInfo {
        hostname: extract_xml_tag(xml, "hostname").unwrap_or_default(),
        app_version: extract_xml_tag(xml, "appversion").unwrap_or_else(|| "7.1.431.0".to_string()),
        gfe_version: extract_xml_tag(xml, "GfeVersion").unwrap_or_else(|| "3.23.0.74".to_string()),
        https_port: extract_xml_tag(xml, "HttpsPort")
            .and_then(|s| s.parse().ok())
            .unwrap_or(47984),
        external_port: extract_xml_tag(xml, "ExternalPort")
            .and_then(|s| s.parse().ok())
            .unwrap_or(47989),
        codec_support: extract_xml_tag(xml, "ServerCodecModeSupport")
            .unwrap_or_else(|| "0".to_string()),
        current_game: extract_xml_tag(xml, "currentgame").unwrap_or_else(|| "0".to_string()),
        state: extract_xml_tag(xml, "state").unwrap_or_default(),
    }
}

fn extract_xml_tag(xml: &str, tag: &str) -> Option<String> {
    let open = format!("<{tag}>");
    let close = format!("</{tag}>");
    let start = xml.find(&open)? + open.len();
    let end = xml[start..].find(&close)? + start;
    Some(xml[start..end].trim().to_string())
}

/// Prefix used for all ephemeral cross-user collaboration clients paired via Sunshine's live API.
pub const COLLAB_CLIENT_NAME_PREFIX: &str = "NodeDeck-Collab:";

#[derive(Debug, Clone, serde::Serialize, serde::Deserialize)]
struct LocalSunshineApiAuth {
    username: String,
    password: String,
}

fn local_sunshine_https_client() -> Option<reqwest::Client> {
    reqwest::Client::builder()
        .danger_accept_invalid_certs(true)
        .redirect(reqwest::redirect::Policy::none())
        .timeout(std::time::Duration::from_secs(4))
        .build()
        .ok()
}

fn load_or_create_local_api_auth(state_dir: &Path) -> Option<LocalSunshineApiAuth> {
    let auth_path = state_dir.join("sunshine_api_auth.json");
    if let Ok(raw) = fs::read_to_string(&auth_path) {
        if let Ok(parsed) = serde_json::from_str::<LocalSunshineApiAuth>(&raw) {
            if !parsed.username.is_empty() && !parsed.password.is_empty() {
                return Some(parsed);
            }
        }
    }
    let hex_pw = crate::platform::generate_secure_hex_token(24);
    let creds = LocalSunshineApiAuth {
        username: "nodedeck-local".to_string(),
        password: format!("Nd!{hex_pw}"),
    };
    if let Ok(body) = serde_json::to_string_pretty(&creds) {
        let _ = crate::platform::secure_write_file(&auth_path, body.as_bytes());
    }
    Some(creds)
}

/// Ensures NodeDeck can authenticate against local Sunshine's Web API (`https://127.0.0.1:<api_port>`)
/// with ZERO restart. If Sunshine has no admin credentials configured yet, initializes them in-memory
/// via `POST /api/password`. Returns `None` if Sunshine is unreachable or already has custom user creds.
pub async fn ensure_sunshine_api_creds(state_dir: &Path, api_port: u16) -> Option<(String, String)> {
    let client = local_sunshine_https_client()?;
    let creds = load_or_create_local_api_auth(state_dir)?;
    let list_url = format!("https://127.0.0.1:{api_port}/api/clients/list");
    if let Ok(resp) = client
        .get(&list_url)
        .basic_auth(&creds.username, Some(&creds.password))
        .send()
        .await
    {
        if resp.status() == reqwest::StatusCode::OK {
            if let Ok(val) = resp.json::<Value>().await {
                if val.get("named_certs").is_some() {
                    return Some((creds.username, creds.password));
                }
            }
        }
    } else {
        return None;
    }

    // Attempt first-boot local credential initialization (succeeds ONLY if Sunshine has no password yet).
    let pw_url = format!("https://127.0.0.1:{api_port}/api/password");
    let body = serde_json::json!({
        "currentUsername": "",
        "currentPassword": "",
        "newUsername": creds.username,
        "newPassword": creds.password,
        "confirmNewPassword": creds.password,
    });
    let resp = client.post(&pw_url).json(&body).send().await.ok()?;
    if resp.status() == reqwest::StatusCode::OK {
        if let Ok(val) = resp.json::<Value>().await {
            if val.get("status").and_then(Value::as_bool).unwrap_or(false) {
                return Some((creds.username, creds.password));
            }
        }
    }
    None
}

fn address_matches_peer_ip(addr: &str, peer_ip: &str) -> bool {
    let target = peer_ip.trim().split('/').next().unwrap_or("").trim();
    if target.is_empty() {
        return false;
    }
    let trimmed = addr.trim();
    let ip_only = if let Ok(sa) = trimmed.parse::<std::net::SocketAddr>() {
        sa.ip().to_string()
    } else {
        trimmed
            .trim_start_matches('[')
            .trim_end_matches(']')
            .to_string()
    };
    let clean = ip_only.trim_start_matches("::ffff:");
    clean == target || clean.ends_with(&format!(":{target}"))
}

/// Polls Sunshine's live `GET /api/pin` endpoint and approves any pending pairing request arriving
/// strictly from `peer_ip` (the verified collaborator IP inside `10.100.x.0/24`) using `expected_pin`.
/// Completes standard Moonlight cryptographic pairing IN MEMORY (~100ms, ZERO Sunshine restart!).
/// Returns `Some(true)` if approved, `Some(false)` if API reachable but no matching pending request yet,
/// or `None` if Sunshine Web API is unavailable/unauthenticated.
pub async fn approve_collab_pin_if_pending(
    state_dir: &Path,
    api_port: u16,
    peer_ip: &str,
    peer_name: &str,
    expected_pin: &str,
) -> Option<bool> {
    let (user, pass) = ensure_sunshine_api_creds(state_dir, api_port).await?;
    let client = local_sunshine_https_client()?;
    let pin_url = format!("https://127.0.0.1:{api_port}/api/pin");
    let resp = client
        .get(&pin_url)
        .basic_auth(&user, Some(&pass))
        .send()
        .await
        .ok()?;
    if !resp.status().is_success() {
        return None;
    }
    let val: Value = resp.json().await.ok()?;
    let pairings = val.get("pairings").and_then(Value::as_array)?;
    let mut approved_any = false;
    let display_name = format!("{COLLAB_CLIENT_NAME_PREFIX} {}", peer_name.trim());
    for item in pairings {
        let id = item.get("id").and_then(Value::as_str).unwrap_or("");
        let addr = item.get("address").and_then(Value::as_str).unwrap_or("");
        if id.len() != 32 {
            continue;
        }
        if address_matches_peer_ip(addr, peer_ip) {
            let payload = serde_json::json!({
                "pairing_id": id,
                "pin": expected_pin,
                "name": display_name,
            });
            if let Ok(post_resp) = client
                .post(&pin_url)
                .basic_auth(&user, Some(&pass))
                .json(&payload)
                .send()
                .await
            {
                if post_resp.status().is_success() {
                    if let Ok(json_res) = post_resp.json::<Value>().await {
                        if json_res.get("status").and_then(Value::as_bool).unwrap_or(false) {
                            approved_any = true;
                        }
                    }
                }
            }
        } else if addr.contains("10.100.") {
            // Auto-evict stale pending pairing from a previous/abandoned 10.100.x.y collab session
            // so Sunshine never rejects a fresh session with HTTP 409 ALREADY_EXISTS!
            let _ = client
                .delete(&pin_url)
                .basic_auth(&user, Some(&pass))
                .json(&serde_json::json!({ "pairing_id": id }))
                .send()
                .await;
        }
    }
    Some(approved_any)
}

/// Immediately terminates any active stream and unpairs ALL temporary `NodeDeck-Collab:` clients
/// in Sunshine's live memory via `POST /api/apps/close` + `POST /api/clients/unpair` (ZERO restart!).
/// Returns `Some(removed_count)` on success or `None` if the Sunshine Web API is unavailable.
pub async fn revoke_collab_clients_live(state_dir: &Path, api_port: u16) -> Option<usize> {
    let (user, pass) = ensure_sunshine_api_creds(state_dir, api_port).await?;
    let client = local_sunshine_https_client()?;
    // Also evict any lingering pending pairings originating from 10.100.x.y collab tunnels.
    let pin_url = format!("https://127.0.0.1:{api_port}/api/pin");
    if let Ok(pin_resp) = client
        .get(&pin_url)
        .basic_auth(&user, Some(&pass))
        .send()
        .await
    {
        if let Ok(pin_val) = pin_resp.json::<Value>().await {
            if let Some(pairings) = pin_val.get("pairings").and_then(Value::as_array) {
                for item in pairings {
                    let id = item.get("id").and_then(Value::as_str).unwrap_or("");
                    let addr = item.get("address").and_then(Value::as_str).unwrap_or("");
                    if id.len() == 32 && addr.contains("10.100.") {
                        let _ = client
                            .delete(&pin_url)
                            .basic_auth(&user, Some(&pass))
                            .json(&serde_json::json!({ "pairing_id": id }))
                            .send()
                            .await;
                    }
                }
            }
        }
    }

    let list_url = format!("https://127.0.0.1:{api_port}/api/clients/list");
    let resp = client
        .get(&list_url)
        .basic_auth(&user, Some(&pass))
        .send()
        .await
        .ok()?;
    if !resp.status().is_success() {
        return None;
    }
    let val: Value = resp.json().await.ok()?;
    let certs = val.get("named_certs").and_then(Value::as_array)?;
    let collab_uuids: Vec<String> = certs
        .iter()
        .filter_map(|c| {
            let name = c.get("name").and_then(Value::as_str).unwrap_or("");
            let uuid = c.get("uuid").and_then(Value::as_str).unwrap_or("");
            if !uuid.is_empty() && name.starts_with(COLLAB_CLIENT_NAME_PREFIX) {
                Some(uuid.to_string())
            } else {
                None
            }
        })
        .collect();
    if collab_uuids.is_empty() {
        return Some(0);
    }

    // Terminate any active collab stream immediately before revoking the cert.
    let close_url = format!("https://127.0.0.1:{api_port}/api/apps/close");
    let _ = client
        .post(&close_url)
        .basic_auth(&user, Some(&pass))
        .json(&serde_json::json!({}))
        .send()
        .await;

    let unpair_url = format!("https://127.0.0.1:{api_port}/api/clients/unpair");
    let mut removed = 0usize;
    for uuid in collab_uuids {
        if let Ok(r) = client
            .post(&unpair_url)
            .basic_auth(&user, Some(&pass))
            .json(&serde_json::json!({ "uuid": uuid }))
            .send()
            .await
        {
            if r.status().is_success() {
                removed += 1;
            }
        }
    }
    Some(removed)
}

/// Zero-restart live revocation of a single paired client by UUID via Sunshine's official Web API
/// (`POST /api/apps/close` + `POST /api/clients/unpair`). Returns `Some(true)` if unpaired live,
/// or `None` if Sunshine Web API is unavailable/unauthenticated (caller should fall back to `host_state.json`).
pub async fn unpair_client_by_uuid_live(state_dir: &Path, api_port: u16, uuid: &str) -> Option<bool> {
    let target = uuid.trim();
    if target.is_empty() {
        return Some(false);
    }
    let (user, pass) = ensure_sunshine_api_creds(state_dir, api_port).await?;
    let client = local_sunshine_https_client()?;
    let close_url = format!("https://127.0.0.1:{api_port}/api/apps/close");
    let _ = client
        .post(&close_url)
        .basic_auth(&user, Some(&pass))
        .json(&serde_json::json!({}))
        .send()
        .await;
    let unpair_url = format!("https://127.0.0.1:{api_port}/api/clients/unpair");
    let resp = client
        .post(&unpair_url)
        .basic_auth(&user, Some(&pass))
        .json(&serde_json::json!({ "uuid": target }))
        .send()
        .await
        .ok()?;
    if resp.status().is_success() {
        Some(true)
    } else {
        None
    }
}

/// Zero-restart live revocation of ALL paired clients via Sunshine's official Web API
/// (`POST /api/apps/close` + `POST /api/clients/unpair-all`). Used when rotating host access password
/// or revoking all trusted devices.
pub async fn unpair_all_clients_live(state_dir: &Path, api_port: u16) -> Option<bool> {
    let (user, pass) = ensure_sunshine_api_creds(state_dir, api_port).await?;
    let client = local_sunshine_https_client()?;
    let close_url = format!("https://127.0.0.1:{api_port}/api/apps/close");
    let _ = client
        .post(&close_url)
        .basic_auth(&user, Some(&pass))
        .json(&serde_json::json!({}))
        .send()
        .await;
    let unpair_all_url = format!("https://127.0.0.1:{api_port}/api/clients/unpair-all");
    let resp = client
        .post(&unpair_all_url)
        .basic_auth(&user, Some(&pass))
        .json(&serde_json::json!({}))
        .send()
        .await
        .ok()?;
    if resp.status().is_success() {
        Some(true)
    } else {
        None
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn write_host_conf_repairs_corrupted_bash_paths_and_preserves_wayland() {
        let tmp = std::env::temp_dir().join(format!("nd-test-{}", std::process::id()));
        let _ = fs::remove_dir_all(&tmp);
        fs::create_dir_all(&tmp).unwrap();
        let conf = tmp.join("host.conf");
        fs::write(
            &conf,
            "port = 47989\nfile_state = /bin/bash/.config/nodedeck/host_state.json\npkey = /bin/bash/.config/nodedeck/host.key\n",
        )
        .unwrap();

        write_host_conf(
            &tmp,
            &conf,
            &HostConfPatch {
                encoder: Some("software".to_string()),
                capture: Some("auto".to_string()),
                ..Default::default()
            },
        )
        .unwrap();

        let parsed = parse_host_conf(&fs::read_to_string(&conf).unwrap());
        assert_eq!(parsed.get("encoder").map(String::as_str), Some("software"));
        assert!(!parsed.contains_key("capture"));
        assert!(!parsed["file_state"].starts_with("/bin/bash/"));
        assert!(parsed["file_state"].ends_with("host_state.json"));
        let _ = fs::remove_dir_all(&tmp);
    }

    #[test]
    fn parses_sunshine_serverinfo_xml() {
        let xml = r#"<root status_code="200"><hostname>mechrevo</hostname><appversion>7.1.431.-1</appversion><HttpsPort>47984</HttpsPort><ExternalPort>47989</ExternalPort><currentgame>0</currentgame></root>"#;
        let info = parse_server_info_xml(xml);
        assert_eq!(info.hostname, "mechrevo");
        assert_eq!(info.https_port, 47984);
        assert_eq!(info.external_port, 47989);
    }

    #[test]
    fn ephemeral_collab_cert_inject_and_revoke_leaves_permanent_certs_intact() {
        let tmp = std::env::temp_dir().join(format!("nd-cert-test-{}", std::process::id()));
        let _ = fs::remove_dir_all(&tmp);
        fs::create_dir_all(&tmp).unwrap();
        let state_path = tmp.join("host_state.json");

        let perm = ControlPlaneClientCert {
            device_id: "perm-1".into(),
            device_name: "MyMac".into(),
            cert_pem: "-----BEGIN CERTIFICATE-----\nPERM_CERT_DATA\n-----END CERTIFICATE-----\n".into(),
            unique_id: "uuid-perm-1".into(),
        };
        let collab = ControlPlaneClientCert {
            device_id: "collab-ephemeral-guest".into(),
            device_name: "Collab: GuestPC".into(),
            cert_pem: "-----BEGIN CERTIFICATE-----\nEPHEMERAL_COLLAB_CERT\n-----END CERTIFICATE-----\n".into(),
            unique_id: "uuid-collab-1".into(),
        };

        assert!(sync_client_certs_to_state(&state_path, &[perm.clone(), collab.clone()]).unwrap());
        let raw_before = fs::read_to_string(&state_path).unwrap();
        assert!(raw_before.contains("PERM_CERT_DATA"));
        assert!(raw_before.contains("EPHEMERAL_COLLAB_CERT"));

        // Revoking the ephemeral collab cert MUST remove ONLY the collab cert and preserve permanent certs!
        assert!(remove_client_cert_from_state(&state_path, &collab.cert_pem).unwrap());
        let raw_after = fs::read_to_string(&state_path).unwrap();
        assert!(raw_after.contains("PERM_CERT_DATA"));
        assert!(!raw_after.contains("EPHEMERAL_COLLAB_CERT"));
        // Idempotent second removal
        assert!(!remove_client_cert_from_state(&state_path, &collab.cert_pem).unwrap());
        let _ = fs::remove_dir_all(&tmp);
    }
}
