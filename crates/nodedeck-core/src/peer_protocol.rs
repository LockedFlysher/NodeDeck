//! Shared cross-platform Peer File Transfer, Clipboard Sync, Security Path Guard & Invite Link Protocol.
//!
//! Single source of truth consumed by Desktop (`nodedeck-win`/Linux) and Mobile/macOS (`nodedeck-ffi` via UniFFI).

use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::collections::HashSet;
use std::net::IpAddr;
use std::path::{Path, PathBuf};

pub const PEER_FILE_AGENT_PORT: u16 = 48025;
pub const MAX_CLIPBOARD_BYTES: usize = 256 * 1024;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum FileConflictPolicy {
    Overwrite,
    Skip,
    Rename,
}

impl FileConflictPolicy {
    pub fn from_str_lossy(raw: &str) -> Self {
        match raw.trim().to_ascii_lowercase().as_str() {
            "skip" => Self::Skip,
            "rename" => Self::Rename,
            _ => Self::Overwrite,
        }
    }

    pub fn as_str(&self) -> &'static str {
        match self {
            Self::Overwrite => "overwrite",
            Self::Skip => "skip",
            Self::Rename => "rename",
        }
    }
}

fn sha256_hex(bytes: &[u8]) -> String {
    let digest = Sha256::digest(bytes);
    let mut out = String::with_capacity(digest.len() * 2);
    for b in digest {
        out.push_str(&format!("{b:02x}"));
    }
    out
}

/// Canonical SHA-256 hex digest of UTF-8 clipboard text (empty string -> "").
pub fn clipboard_hash(text: &str) -> String {
    if text.is_empty() {
        return String::new();
    }
    sha256_hex(text.as_bytes())
}

/// Deterministic auth token shared across all same-account devices.
pub fn derive_auth_token(network_name: &str, network_secret: &str) -> String {
    let name = network_name.trim();
    let secret = network_secret.trim();
    if name.is_empty() || secret.is_empty() {
        return String::new();
    }
    let material = format!("nodedeck-peer-fs-v1:{name}:{secret}");
    sha256_hex(material.as_bytes())
}

/// Tailscale PeerAPI boundary: TCP 48025 MUST ONLY accept connections over the encrypted
/// private personal EasyTier mesh (`10.99.0.0/16`) or local loopback (`127.0.0.0/8`, `::1`).
pub fn is_allowed_mesh_or_loopback_ip(ip: IpAddr) -> bool {
    match ip {
        IpAddr::V4(v4) => {
            let [a, b, _, _] = v4.octets();
            a == 127 || (a == 10 && b == 99)
        }
        IpAddr::V6(v6) => {
            if v6.is_loopback() {
                return true;
            }
            if let Some(v4) = v6.to_ipv4_mapped() {
                let [a, b, _, _] = v4.octets();
                return a == 127 || (a == 10 && b == 99);
            }
            false
        }
    }
}

/// Blocks remote file-agent read/write/delete operations against sensitive NodeDeck
/// credentials/keys and SSH private keys / `authorized_keys`.
pub fn is_protected_security_path(path: &Path) -> bool {
    let resolved = std::fs::canonicalize(path).unwrap_or_else(|_| {
        let mut out = PathBuf::new();
        for comp in path.components() {
            match comp {
                std::path::Component::ParentDir => {
                    out.pop();
                }
                std::path::Component::CurDir => {}
                other => out.push(other.as_os_str()),
            }
        }
        out
    });
    let norm = resolved
        .to_string_lossy()
        .replace('\\', "/")
        .to_ascii_lowercase();
    let trimmed = norm.trim_end_matches('/');
    let file_name = trimmed
        .rsplit('/')
        .next()
        .unwrap_or("")
        .trim_end_matches(|c| c == '.' || c == ' ');

    if trimmed.ends_with("/.ssh") || trimmed.contains("/.ssh/") {
        if trimmed.ends_with("/.ssh")
            || file_name == "authorized_keys"
            || file_name == "config"
            || (file_name.starts_with("id_") && !file_name.ends_with(".pub"))
            || file_name.ends_with(".pem")
            || file_name.ends_with(".key")
        {
            return true;
        }
    }

    let in_nodedeck_store = trimmed.contains("/.config/nodedeck")
        || trimmed.contains("/appdata/roaming/nodedeck")
        || trimmed.contains("/library/application support/nodedeck")
        || trimmed.contains("/etc/nodedeck");
    if in_nodedeck_store {
        if trimmed.ends_with("/nodedeck") {
            return true;
        }
        const PROTECTED_FILES: &[&str] = &[
            "host_access.json",
            "host_access.json.bak",
            "sunshine_api_auth.json",
            "account.json",
            "hosts.json",
            "remembered_host_tokens.json",
            "remembered_host_tokens.json.bak",
            "ui-token.txt",
            "lan_peer_token.txt",
            "credentials.json",
            "host.key",
            "client.key",
            "client.p12",
            "host_state.json",
            "sunshine_state.json",
            "active_virtual_display.json",
            "easytier.toml",
            "easytier-runtime.toml",
            "room_easytier.toml",
            "room-easytier.toml",
            "easytier-room.toml",
            "guest_session.json",
            "guest_room.json",
        ];
        if PROTECTED_FILES.contains(&file_name)
            || file_name.ends_with(".key")
            || file_name.ends_with(".p12")
            || file_name.ends_with(".bak")
        {
            return true;
        }
    }
    false
}

/// Canonical cross-platform conflict rename helper (identical across Desktop, Swift, and Kotlin).
pub fn make_non_colliding_name(
    original_name: &str,
    is_dir: bool,
    existing_names: &HashSet<String>,
) -> String {
    let lower: HashSet<String> = existing_names.iter().map(|s| s.to_lowercase()).collect();
    if !lower.contains(&original_name.to_lowercase()) {
        return original_name.to_string();
    }
    let (stem, ext) = if !is_dir {
        if let Some(dot) = original_name.rfind('.') {
            if dot > 0 {
                (&original_name[..dot], &original_name[dot..])
            } else {
                (original_name, "")
            }
        } else {
            (original_name, "")
        }
    } else {
        (original_name, "")
    };
    for n in 1..=9999 {
        let cand = format!("{stem} ({n}){ext}");
        if !lower.contains(&cand.to_lowercase()) {
            return cand;
        }
    }
    let mut b = [0u8; 4];
    let _ = getrandom::getrandom(&mut b);
    format!("{stem} ({}){ext}", u32::from_le_bytes(b))
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ParsedInviteLink {
    pub kind: String, // "collab" | "room"
    pub code: String,
    pub inviter: String,
    pub server_url: String,
}

/// Parses any NodeDeck share message, `nodedeck://` deep link, HTTPS invite URL,
/// bracket format (`[nodedeck][user][邀请你来协作][CODE]`), natural-language label,
/// or bare code (`C-XXXXXXXX` for remote assistance, 4..=10-char room code for co-op).
pub fn parse_invite_link(raw: &str, default_server_url: &str) -> Option<ParsedInviteLink> {
    let s = raw.trim();
    if s.is_empty() {
        return None;
    }

    // 1. Custom deep-link scheme: nodedeck://collab?code=C-...&inviter=...&server=...
    if let Some(idx) = s.to_ascii_lowercase().find("nodedeck://") {
        let slice = &s[idx..];
        let token = slice.split_whitespace().next().unwrap_or(slice);
        let after = &token["nodedeck://".len()..];
        let (path_part, query_part) = after.split_once('?').unwrap_or((after, ""));
        let kind = if path_part.to_ascii_lowercase().starts_with("collab") {
            "collab"
        } else {
            "room"
        };
        let mut code = String::new();
        let mut inviter = String::new();
        let mut srv = default_server_url.to_string();
        for pair in query_part.split('&') {
            if let Some((k, v)) = pair.split_once('=') {
                let val = percent_decode(v);
                if k == "code" && !val.is_empty() {
                    code = val.trim().to_ascii_uppercase();
                } else if k == "inviter" && !val.is_empty() {
                    inviter = val.trim().to_string();
                } else if k == "server" && !val.is_empty() {
                    srv = val.trim().trim_end_matches('/').to_string();
                }
            }
        }
        if !code.is_empty() {
            return Some(ParsedInviteLink {
                kind: kind.to_string(),
                code,
                inviter,
                server_url: srv,
            });
        }
    }

    // Extract optional bracket share prefix: [nodedeck][inviter][action][code]
    let mut bracket_inviter = String::new();
    let mut bracket_code = String::new();
    let mut bracket_kind = String::new();
    {
        let mut parts: Vec<&str> = Vec::new();
        let mut rest = s;
        while let Some(open) = rest.find('[') {
            let after_open = &rest[open + 1..];
            if let Some(close) = after_open.find(']') {
                parts.push(&after_open[..close]);
                rest = &after_open[close + 1..];
            } else {
                break;
            }
        }
        if parts.len() >= 4 && parts[0].eq_ignore_ascii_case("nodedeck") {
            bracket_inviter = parts[1].trim().to_string();
            let action = parts[2];
            bracket_code = parts[3].trim().to_ascii_uppercase();
            bracket_kind = if action.contains("协作")
                || action.to_ascii_lowercase().contains("collab")
                || bracket_code.starts_with("C-")
            {
                "collab".to_string()
            } else {
                "room".to_string()
            };
        }
    }

    // 2. HTTP(S) invite URL: https://.../collab/C-XXXXXXXX or https://.../room/XXXXXX
    for word in s.split_whitespace() {
        let clean = word.trim_matches(|c: char| matches!(c, '(' | ')' | '[' | ']' | '<' | '>' | '"' | '\'' | ',' | '.' | '。' | '，'));
        let low = clean.to_ascii_lowercase();
        if low.starts_with("http://") || low.starts_with("https://") {
            if let Some(pos) = low.find("/collab/") {
                let srv = clean[..pos].trim_end_matches('/').to_string();
                let code = clean[pos + "/collab/".len()..]
                    .split(['/', '?', '#'])
                    .next()
                    .unwrap_or("")
                    .trim()
                    .to_ascii_uppercase();
                if code.len() >= 6 {
                    return Some(ParsedInviteLink {
                        kind: "collab".to_string(),
                        code,
                        inviter: bracket_inviter,
                        server_url: if srv.is_empty() { default_server_url.to_string() } else { srv },
                    });
                }
            }
            if let Some(pos) = low.find("/room/") {
                let srv = clean[..pos].trim_end_matches('/').to_string();
                let code = clean[pos + "/room/".len()..]
                    .split(['/', '?', '#'])
                    .next()
                    .unwrap_or("")
                    .trim()
                    .to_ascii_uppercase();
                if code.len() >= 4 {
                    return Some(ParsedInviteLink {
                        kind: "room".to_string(),
                        code,
                        inviter: bracket_inviter,
                        server_url: if srv.is_empty() { default_server_url.to_string() } else { srv },
                    });
                }
            }
        }
    }

    if !bracket_code.is_empty() && (4..=24).contains(&bracket_code.len()) {
        return Some(ParsedInviteLink {
            kind: bracket_kind,
            code: bracket_code,
            inviter: bracket_inviter,
            server_url: default_server_url.to_string(),
        });
    }

    // 3. Scan for C-XXXXXXXX collaboration code anywhere in free-form share text
    let bytes = s.as_bytes();
    for i in 0..bytes.len() {
        if (bytes[i] == b'C' || bytes[i] == b'c') && i + 2 < bytes.len() && bytes[i + 1] == b'-' {
            let mut end = i + 2;
            while end < bytes.len() && bytes[end].is_ascii_alphanumeric() {
                end += 1;
            }
            let cand = &s[i..end];
            if cand.len() >= 6 && cand.len() <= 24 {
                return Some(ParsedInviteLink {
                    kind: "collab".to_string(),
                    code: cand.to_ascii_uppercase(),
                    inviter: String::new(),
                    server_url: default_server_url.to_string(),
                });
            }
        }
    }

    // 3b. Natural-language labeled room/collab code ("房间码：K7M9P2" / "协作口令：C-XXXX")
    for marker in ["协作口令：", "协作口令:", "房间码：", "房间码:", "Code:", "code:"] {
        if let Some(pos) = s.find(marker) {
            let after = s[pos + marker.len()..].trim_start();
            let cand: String = after
                .chars()
                .take_while(|c| c.is_ascii_alphanumeric() || *c == '-')
                .collect();
            if (4..=24).contains(&cand.len()) {
                let code = cand.to_ascii_uppercase();
                let kind = if code.starts_with("C-") { "collab" } else { "room" };
                return Some(ParsedInviteLink {
                    kind: kind.to_string(),
                    code,
                    inviter: String::new(),
                    server_url: default_server_url.to_string(),
                });
            }
        }
    }

    // 4. Bare alphanumeric room code (4..=10 chars)
    let trimmed_code = s.trim().to_ascii_uppercase();
    if (4..=10).contains(&trimmed_code.len()) && trimmed_code.bytes().all(|b| b.is_ascii_alphanumeric()) {
        return Some(ParsedInviteLink {
            kind: "room".to_string(),
            code: trimmed_code,
            inviter: String::new(),
            server_url: default_server_url.to_string(),
        });
    }

    None
}

fn percent_decode(raw: &str) -> String {
    let bytes = raw.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%' && i + 2 < bytes.len() {
            if let Ok(hex_str) = std::str::from_utf8(&bytes[i + 1..i + 3]) {
                if let Ok(v) = u8::from_str_radix(hex_str, 16) {
                    out.push(v);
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

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_collab_and_room_invite_links() {
        let a = parse_invite_link("nodedeck://collab?code=C-ABCD1234&server=https%3A%2F%2Fexample.com", "https://fallback").unwrap();
        assert_eq!(a.kind, "collab");
        assert_eq!(a.code, "C-ABCD1234");
        assert_eq!(a.server_url, "https://example.com");

        let b = parse_invite_link("嘿，邀请你远程协助 https://example.org/nodedeck-api/collab/C-9X8Y7Z6W", "https://fallback").unwrap();
        assert_eq!(b.kind, "collab");
        assert_eq!(b.code, "C-9X8Y7Z6W");
        assert_eq!(b.server_url, "https://example.org/nodedeck-api");

        let c = parse_invite_link("K7M9P2", "https://fallback").unwrap();
        assert_eq!(c.kind, "room");
        assert_eq!(c.code, "K7M9P2");
    }
}
