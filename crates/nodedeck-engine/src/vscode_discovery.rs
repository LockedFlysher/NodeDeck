//! Cross-platform VS Code Remote-SSH workspace discovery (macOS / Windows / Linux).
//!
//! Reads VS Code's `globalStorage/storage.json` and `workspaceStorage/*/workspace.json`
//! to surface recently opened & currently active `vscode-remote://ssh-remote+<authority><path>`
//! workspaces matched to NodeDeck hosts.

use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::collections::{HashMap, HashSet};
use std::fs;
use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

use crate::app_state::HostRecord;

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct VSCodeWorkspaceItem {
    pub host_id: String,
    pub host_alias: String,
    pub effective_authority: String,
    pub original_authority: String,
    pub remote_path: String,
    pub kind: String, // "folder" | "workspace"
    pub is_open_in_window: bool,
    pub is_last_active: bool,
    pub last_opened_at: Option<i64>,
}

#[derive(Debug, Clone)]
pub struct RawVSCodeEntry {
    pub raw_uri: String,
    pub authority_host: String,
    pub authority_user: Option<String>,
    pub remote_path: String,
    pub kind: String,
    pub is_open_in_window: bool,
    pub is_last_active: bool,
    pub last_opened_at: Option<i64>,
}

pub fn default_vscode_user_dir() -> Option<PathBuf> {
    #[cfg(target_os = "macos")]
    {
        dirs::home_dir().map(|h| {
            h.join("Library")
                .join("Application Support")
                .join("Code")
                .join("User")
        })
    }
    #[cfg(target_os = "windows")]
    {
        dirs::config_dir().map(|c| c.join("Code").join("User"))
    }
    #[cfg(all(not(target_os = "macos"), not(target_os = "windows")))]
    {
        dirs::config_dir()
            .or_else(|| dirs::home_dir().map(|h| h.join(".config")))
            .map(|c| c.join("Code").join("User"))
    }
}

pub fn is_vscode_installed() -> bool {
    #[cfg(target_os = "macos")]
    {
        let mut cands = vec![
            PathBuf::from("/Applications/Visual Studio Code.app"),
            PathBuf::from("/Applications/Visual Studio Code.app/Contents/Resources/app/bin/code"),
            PathBuf::from("/opt/homebrew/bin/code"),
            PathBuf::from("/usr/local/bin/code"),
        ];
        if let Some(home) = dirs::home_dir() {
            cands.push(home.join("Applications/Visual Studio Code.app"));
            cands.push(home.join("Applications/Visual Studio Code.app/Contents/Resources/app/bin/code"));
        }
        if cands.iter().any(|p| p.exists()) {
            return true;
        }
        std::process::Command::new("/usr/bin/which")
            .arg("code")
            .output()
            .map(|o| o.status.success())
            .unwrap_or(false)
    }
    #[cfg(target_os = "windows")]
    {
        use std::os::windows::process::CommandExt;
        std::process::Command::new("where.exe")
            .arg("code")
            .creation_flags(0x0800_0000)
            .output()
            .map(|o| o.status.success())
            .unwrap_or(false)
    }
    #[cfg(all(not(target_os = "macos"), not(target_os = "windows")))]
    {
        std::process::Command::new("sh")
            .args(["-c", "command -v code >/dev/null 2>&1"])
            .status()
            .map(|s| s.success())
            .unwrap_or(false)
    }
}

fn percent_decode(input: &str) -> String {
    let bytes = input.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%' && i + 2 < bytes.len() {
            let h1 = (bytes[i + 1] as char).to_digit(16);
            let h2 = (bytes[i + 2] as char).to_digit(16);
            if let (Some(a), Some(b)) = (h1, h2) {
                out.push(((a << 4) | b) as u8);
                i += 3;
                continue;
            }
        }
        out.push(bytes[i]);
        i += 1;
    }
    String::from_utf8(out).unwrap_or_else(|_| input.to_string())
}

/// VS Code sometimes hex-encodes complex SSH-Remote authorities (e.g. JSON or special chars).
fn decode_hex_authority_if_needed(raw: &str) -> String {
    let trimmed = raw.trim();
    if trimmed.len() >= 4
        && trimmed.len() % 2 == 0
        && trimmed.bytes().all(|b| b.is_ascii_hexdigit())
    {
        if let Ok(bytes) = hex::decode(trimmed) {
            if let Ok(s) = String::from_utf8(bytes) {
                if let Ok(v) = serde_json::from_str::<Value>(&s) {
                    if let Some(host) = v.get("hostName").and_then(|x| x.as_str()) {
                        let user = v.get("user").and_then(|x| x.as_str()).unwrap_or("");
                        if !user.is_empty() {
                            return format!("{user}@{host}");
                        }
                        return host.to_string();
                    }
                }
                if s.chars().all(|c| !c.is_control()) && !s.is_empty() {
                    return s;
                }
            }
        }
    }
    trimmed.to_string()
}

fn split_user_host(authority: &str) -> (Option<String>, String) {
    if let Some((u, h)) = authority.rsplit_once('@') {
        let user = u.trim();
        let host = h.trim();
        (
            if user.is_empty() {
                None
            } else {
                Some(user.to_string())
            },
            host.to_string(),
        )
    } else {
        (None, authority.trim().to_string())
    }
}

pub fn parse_remote_uri(
    raw_uri: &str,
    kind: &str,
    is_open: bool,
    is_last_active: bool,
    last_opened_at: Option<i64>,
) -> Option<RawVSCodeEntry> {
    let decoded = percent_decode(raw_uri);
    let lower = decoded.to_ascii_lowercase();
    let prefix = "vscode-remote://ssh-remote+";
    if !lower.starts_with(prefix) {
        return None;
    }
    let remainder = &decoded[prefix.len()..];
    let slash_idx = remainder.find('/')?;
    let raw_auth = &remainder[..slash_idx];
    let mut remote_path = remainder[slash_idx..].to_string();
    if remote_path.len() > 1 && remote_path.ends_with('/') {
        remote_path.pop();
    }
    if raw_auth.is_empty() || remote_path.is_empty() {
        return None;
    }
    let resolved_auth = decode_hex_authority_if_needed(raw_auth);
    let (user, host) = split_user_host(&resolved_auth);
    if host.is_empty() {
        return None;
    }
    Some(RawVSCodeEntry {
        raw_uri: decoded,
        authority_host: host,
        authority_user: user,
        remote_path,
        kind: kind.to_string(),
        is_open_in_window: is_open,
        is_last_active,
        last_opened_at,
    })
}

fn now_unix_secs() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs() as i64)
        .unwrap_or(0)
}

pub fn discover_raw_entries(user_root: &Path) -> Vec<RawVSCodeEntry> {
    let mut merged: HashMap<String, RawVSCodeEntry> = HashMap::new();
    let now = now_unix_secs();

    let mut upsert = |cand: RawVSCodeEntry| {
        let key = format!(
            "{}@{}::{}::{}",
            cand.authority_user.as_deref().unwrap_or(""),
            cand.authority_host.to_ascii_lowercase(),
            cand.kind,
            cand.remote_path
        );
        if let Some(existing) = merged.get_mut(&key) {
            if cand.is_open_in_window {
                existing.raw_uri = cand.raw_uri;
            }
            if existing.authority_user.is_none() {
                existing.authority_user = cand.authority_user;
            }
            existing.is_open_in_window = existing.is_open_in_window || cand.is_open_in_window;
            existing.is_last_active = existing.is_last_active || cand.is_last_active;
            existing.last_opened_at = match (existing.last_opened_at, cand.last_opened_at) {
                (Some(a), Some(b)) => Some(a.max(b)),
                (Some(a), None) => Some(a),
                (None, Some(b)) => Some(b),
                (None, None) => None,
            };
        } else {
            merged.insert(key, cand);
        }
    };

    // 1. Parse globalStorage/storage.json
    let storage_path = user_root.join("globalStorage").join("storage.json");
    if let Ok(raw) = fs::read_to_string(&storage_path) {
        if let Ok(root) = serde_json::from_str::<Value>(&raw) {
            if let Some(ws_state) = root.get("windowsState") {
                if let Some(last) = ws_state.get("lastActiveWindow") {
                    if let Some(folder) = last.get("folder").and_then(|v| v.as_str()) {
                        if let Some(e) = parse_remote_uri(folder, "folder", true, true, Some(now)) {
                            upsert(e);
                        }
                    }
                    if let Some(cfg) = last
                        .get("workspaceIdentifier")
                        .and_then(|w| w.get("configURIPath"))
                        .and_then(|v| v.as_str())
                    {
                        if let Some(e) = parse_remote_uri(cfg, "workspace", true, true, Some(now)) {
                            upsert(e);
                        }
                    }
                }
                if let Some(opened) = ws_state.get("openedWindows").and_then(|v| v.as_array()) {
                    for win in opened {
                        if let Some(folder) = win.get("folder").and_then(|v| v.as_str()) {
                            if let Some(e) = parse_remote_uri(folder, "folder", true, false, Some(now)) {
                                upsert(e);
                            }
                        }
                        if let Some(cfg) = win
                            .get("workspaceIdentifier")
                            .and_then(|w| w.get("configURIPath"))
                            .and_then(|v| v.as_str())
                        {
                            if let Some(e) = parse_remote_uri(cfg, "workspace", true, false, Some(now)) {
                                upsert(e);
                            }
                        }
                    }
                }
            }

            if let Some(backup) = root.get("backupWorkspaces") {
                if let Some(folders) = backup.get("folders").and_then(|v| v.as_array()) {
                    for item in folders {
                        if let Some(uri) = item.get("folderUri").and_then(|v| v.as_str()) {
                            if let Some(e) = parse_remote_uri(uri, "folder", true, false, None) {
                                upsert(e);
                            }
                        }
                    }
                }
                if let Some(workspaces) = backup.get("workspaces").and_then(|v| v.as_array()) {
                    for item in workspaces {
                        if let Some(uri) = item.get("configURIPath").and_then(|v| v.as_str()) {
                            if let Some(e) = parse_remote_uri(uri, "workspace", true, false, None) {
                                upsert(e);
                            }
                        }
                    }
                }
            }

            if let Some(ws_map) = root
                .get("profileAssociations")
                .and_then(|p| p.get("workspaces"))
                .and_then(|w| w.as_object())
            {
                for raw_uri in ws_map.keys() {
                    let kind = if raw_uri.ends_with(".code-workspace") {
                        "workspace"
                    } else {
                        "folder"
                    };
                    if let Some(e) = parse_remote_uri(raw_uri, kind, false, false, None) {
                        upsert(e);
                    }
                }
            }
        }
    }

    // 2. Parse workspaceStorage/*/workspace.json
    let ws_storage_dir = user_root.join("workspaceStorage");
    if let Ok(rd) = fs::read_dir(&ws_storage_dir) {
        for entry in rd.flatten() {
            let dir = entry.path();
            if !dir.is_dir() {
                continue;
            }
            let ws_file = dir.join("workspace.json");
            let Ok(raw) = fs::read_to_string(&ws_file) else {
                continue;
            };
            let Ok(obj) = serde_json::from_str::<Value>(&raw) else {
                continue;
            };
            let mtime = fs::metadata(&dir)
                .and_then(|m| m.modified())
                .or_else(|_| fs::metadata(&ws_file).and_then(|m| m.modified()))
                .ok()
                .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
                .map(|d| d.as_secs() as i64);

            if let Some(folder) = obj.get("folder").and_then(|v| v.as_str()) {
                if let Some(e) = parse_remote_uri(folder, "folder", false, false, mtime) {
                    upsert(e);
                }
            } else if let Some(ws_uri) = obj.get("workspace").and_then(|v| v.as_str()) {
                if let Some(e) = parse_remote_uri(ws_uri, "workspace", false, false, mtime) {
                    upsert(e);
                }
            }
        }
    }

    merged.into_values().collect()
}

fn entry_matches_host(entry: &RawVSCodeEntry, host: &HostRecord) -> bool {
    let auth = entry.authority_host.trim().to_ascii_lowercase();
    if auth.is_empty() {
        return false;
    }
    let mut keys: HashSet<String> = HashSet::new();
    for s in [
        host.alias.as_str(),
        host.hostname.as_str(),
        host.virtual_ip.as_str(),
        host.lan_ip.as_str(),
    ] {
        let low = s.trim().to_ascii_lowercase();
        if !low.is_empty() && low != "127.0.0.1" && low != "localhost" && low != "::1" {
            keys.insert(low);
        }
    }
    for ip in &host.lan_ips {
        let low = ip.trim().to_ascii_lowercase();
        if !low.is_empty() {
            keys.insert(low);
        }
    }
    if !keys.contains(&auth) {
        return false;
    }
    if let Some(ref u) = entry.authority_user {
        if !host.ssh_user.is_empty() && !u.eq_ignore_ascii_case(&host.ssh_user) {
            return false;
        }
    }
    true
}

pub fn discover_workspaces_for_hosts(
    hosts: &[HostRecord],
    filter_host_id: Option<&str>,
    user_root_override: Option<&Path>,
) -> Vec<VSCodeWorkspaceItem> {
    let owned_root;
    let user_root = match user_root_override {
        Some(p) => p,
        None => {
            let Some(p) = default_vscode_user_dir() else {
                return Vec::new();
            };
            owned_root = p;
            &owned_root
        }
    };
    let raw_entries = discover_raw_entries(user_root);
    let mut results: Vec<VSCodeWorkspaceItem> = Vec::new();

    for host in hosts {
        if let Some(fid) = filter_host_id {
            if !fid.is_empty() && host.id != fid {
                continue;
            }
        }
        let mut by_path: HashMap<String, VSCodeWorkspaceItem> = HashMap::new();
        for entry in &raw_entries {
            if !entry_matches_host(entry, host) {
                continue;
            }
            let effective = if entry.authority_host.eq_ignore_ascii_case(&host.alias) {
                entry.authority_host.clone()
            } else {
                host.alias.clone()
            };
            let dedup_key = format!("{}::{}", entry.kind, entry.remote_path);
            let cand = VSCodeWorkspaceItem {
                host_id: host.id.clone(),
                host_alias: host.alias.clone(),
                effective_authority: effective,
                original_authority: entry.authority_host.clone(),
                remote_path: entry.remote_path.clone(),
                kind: entry.kind.clone(),
                is_open_in_window: entry.is_open_in_window,
                is_last_active: entry.is_last_active,
                last_opened_at: entry.last_opened_at,
            };
            if let Some(prev) = by_path.get_mut(&dedup_key) {
                prev.is_open_in_window = prev.is_open_in_window || cand.is_open_in_window;
                prev.is_last_active = prev.is_last_active || cand.is_last_active;
                prev.last_opened_at = match (prev.last_opened_at, cand.last_opened_at) {
                    (Some(a), Some(b)) => Some(a.max(b)),
                    (Some(a), None) => Some(a),
                    (None, Some(b)) => Some(b),
                    (None, None) => None,
                };
            } else {
                by_path.insert(dedup_key, cand);
            }
        }
        results.extend(by_path.into_values());
    }

    // If no host filter is specified, also include unmatched SSH-Remote entries so users can see all recent workspaces.
    if filter_host_id.map(|s| s.is_empty()).unwrap_or(true) {
        let matched_uris: HashSet<(String, String)> = results
            .iter()
            .map(|r| (r.original_authority.to_ascii_lowercase(), r.remote_path.clone()))
            .collect();
        for entry in raw_entries {
            let key = (
                entry.authority_host.to_ascii_lowercase(),
                entry.remote_path.clone(),
            );
            if !matched_uris.contains(&key) {
                results.push(VSCodeWorkspaceItem {
                    host_id: String::new(),
                    host_alias: entry.authority_host.clone(),
                    effective_authority: entry.authority_host.clone(),
                    original_authority: entry.authority_host,
                    remote_path: entry.remote_path,
                    kind: entry.kind,
                    is_open_in_window: entry.is_open_in_window,
                    is_last_active: entry.is_last_active,
                    last_opened_at: entry.last_opened_at,
                });
            }
        }
    }

    results.sort_by(|a, b| {
        b.is_last_active
            .cmp(&a.is_last_active)
            .then_with(|| b.is_open_in_window.cmp(&a.is_open_in_window))
            .then_with(|| b.last_opened_at.unwrap_or(0).cmp(&a.last_opened_at.unwrap_or(0)))
            .then_with(|| a.remote_path.cmp(&b.remote_path))
    });
    results
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_plain_and_hex_encoded_vscode_remote_uris() {
        let e1 = parse_remote_uri(
            "vscode-remote://ssh-remote%2Bgpu-box/home/alice/project/",
            "folder",
            true,
            true,
            Some(100),
        )
        .expect("plain URI");
        assert_eq!(e1.authority_host, "gpu-box");
        assert_eq!(e1.remote_path, "/home/alice/project");
        assert!(e1.is_last_active);

        let hex_auth = hex::encode(r#"{"hostName":"10.144.0.5","user":"dev"}"#);
        let uri2 = format!("vscode-remote://ssh-remote+{hex_auth}/srv/app.code-workspace");
        let e2 = parse_remote_uri(&uri2, "workspace", false, false, None).expect("hex URI");
        assert_eq!(e2.authority_host, "10.144.0.5");
        assert_eq!(e2.authority_user.as_deref(), Some("dev"));
        assert_eq!(e2.remote_path, "/srv/app.code-workspace");
    }

    #[test]
    fn discovers_workspaces_from_storage_json_and_workspace_storage() {
        let tmp = std::env::temp_dir().join(format!("nd-vscode-test-{}", std::process::id()));
        let _ = fs::remove_dir_all(&tmp);
        fs::create_dir_all(tmp.join("globalStorage")).unwrap();
        fs::create_dir_all(tmp.join("workspaceStorage").join("abc123")).unwrap();

        fs::write(
            tmp.join("globalStorage").join("storage.json"),
            r#"{
              "windowsState": {
                "lastActiveWindow": {
                  "folder": "vscode-remote://ssh-remote%2Bgpu-box/home/dev/active-repo"
                }
              },
              "profileAssociations": {
                "workspaces": {
                  "vscode-remote://ssh-remote%2Bgpu-box/home/dev/older.code-workspace": "__default__"
                }
              }
            }"#,
        )
        .unwrap();

        fs::write(
            tmp.join("workspaceStorage").join("abc123").join("workspace.json"),
            r#"{ "folder": "vscode-remote://ssh-remote%2B10.144.0.8/workspace/ml" }"#,
        )
        .unwrap();

        let raw = discover_raw_entries(&tmp);
        assert_eq!(raw.len(), 3);
        assert!(raw.iter().any(|e| e.remote_path == "/home/dev/active-repo" && e.is_last_active));
        assert!(raw.iter().any(|e| e.remote_path == "/home/dev/older.code-workspace" && e.kind == "workspace"));
        assert!(raw.iter().any(|e| e.authority_host == "10.144.0.8" && e.remote_path == "/workspace/ml"));

        let _ = fs::remove_dir_all(&tmp);
    }
}
