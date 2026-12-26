//! Sanitized Diagnostic Export & Cross-Platform Screen Lock (`diagnostics.rs`)
//!
//! - Cross-platform `lock_local_screen()` for Windows (`LockWorkStation`), macOS
//!   (`CGSession -suspend` with `pmset displaysleepnow` fallback), and Linux
//!   (`loginctl lock-session` with `xdg-screensaver lock` fallback).
//! - One-click strictly sanitized diagnostic report collector & exporter that scrubs
//!   all tokens, passwords, private keys, PEM blocks, JWTs, and >=32-char hex secrets.

use anyhow::{anyhow, bail, Context, Result};
use serde::{Deserialize, Serialize};
use std::fs;
use std::path::{Component, Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

use crate::app_state::AppState;

pub const ENGINE_VERSION: &str = env!("CARGO_PKG_VERSION");
const MAX_LOG_TAIL_LINES: usize = 150;

// =============================================================================
// 1. Cross-Platform Screen Lock
// =============================================================================

/// Locks the local OS desktop session immediately.
///
/// When `NODEDECK_TEST_DRY_RUN_LOCK=1` is set in the environment, returns `Ok("dry_run")`
/// without invoking OS screen-lock APIs so automated tests stay safe.
pub fn lock_local_screen() -> Result<&'static str> {
    if std::env::var("NODEDECK_TEST_DRY_RUN_LOCK").as_deref() == Ok("1") {
        return Ok("dry_run");
    }

    #[cfg(target_os = "windows")]
    {
        #[link(name = "user32")]
        extern "system" {
            fn LockWorkStation() -> i32;
        }
        let ok = unsafe { LockWorkStation() };
        if ok != 0 {
            return Ok("win32_lock_workstation");
        }
        bail!(
            "Win32 LockWorkStation() failed: {}",
            std::io::Error::last_os_error()
        );
    }

    #[cfg(target_os = "macos")]
    {
        use std::ffi::{c_char, c_void};
        use std::process::Command;

        extern "C" {
            fn dlopen(filename: *const c_char, flag: i32) -> *mut c_void;
            fn dlsym(handle: *mut c_void, symbol: *const c_char) -> *mut c_void;
        }
        const RTLD_LAZY: i32 = 0x1;
        // Prefer Apple's native login.framework `SACLockScreenImmediate` (same API used by
        // macOS Control+Cmd+Q Lock Screen; CGSession was removed in modern macOS).
        let login_path = b"/System/Library/PrivateFrameworks/login.framework/Versions/Current/login\0";
        let sym_name = b"SACLockScreenImmediate\0";
        unsafe {
            let handle = dlopen(login_path.as_ptr() as *const c_char, RTLD_LAZY);
            if !handle.is_null() {
                let sym = dlsym(handle, sym_name.as_ptr() as *const c_char);
                if !sym.is_null() {
                    let lock_fn: extern "C" fn() = std::mem::transmute(sym);
                    lock_fn();
                    return Ok("macos_sac_lock_screen");
                }
            }
        }
        const CGSESSION: &str =
            "/System/Library/CoreServices/Menu Extras/User.menu/Contents/Resources/CGSession";
        if Path::new(CGSESSION).is_file() {
            if let Ok(status) = Command::new(CGSESSION).arg("-suspend").status() {
                if status.success() {
                    return Ok("macos_cgsession");
                }
            }
        }
        let status = Command::new("pmset")
            .arg("displaysleepnow")
            .status()
            .context("Failed to execute pmset displaysleepnow")?;
        if status.success() {
            return Ok("macos_pmset");
        }
        bail!("Failed to lock macOS screen via SACLockScreenImmediate, CGSession, and pmset");
    }

    #[cfg(target_os = "linux")]
    {
        use std::process::Command;
        if let Ok(status) = Command::new("loginctl").arg("lock-session").status() {
            if status.success() {
                return Ok("linux_loginctl");
            }
        }
        let status = Command::new("xdg-screensaver")
            .arg("lock")
            .status()
            .context("Failed to execute xdg-screensaver lock")?;
        if status.success() {
            return Ok("linux_xdg_screensaver");
        }
        bail!("Failed to lock Linux screen via loginctl and xdg-screensaver");
    }

    #[cfg(not(any(target_os = "windows", target_os = "macos", target_os = "linux")))]
    {
        bail!("Screen lock is not supported on this platform");
    }
}

// =============================================================================
// 2. Strict Secret Scrubbing
// =============================================================================

const SENSITIVE_KEYS: &[&str] = &[
    "access_token",
    "refresh_token",
    "ui_token",
    "peer_token",
    "client_token",
    "guest_token",
    "network_secret",
    "private_key",
    "ssh_password",
    "password",
    "passwd",
    "client.key",
    "rikey",
    "api_key",
    "apikey",
    "secret",
    "token",
    "x-nodedeck-ui-token",
    "x-nodedeck-mesh-auth",
    "x-nodedeck-client-token",
    "authorization",
];

/// Strictly scrubs tokens, passwords, private keys, PEM blocks, Bearer headers,
/// JWTs, and >=32-char contiguous hex tokens from arbitrary text.
pub fn scrub_sensitive_text(input: &str) -> String {
    let without_pem = scrub_pem_blocks(input);
    let mut out_lines = Vec::new();
    for line in without_pem.lines() {
        out_lines.push(scrub_single_line(line));
    }
    let mut joined = out_lines.join("\n");
    if without_pem.ends_with('\n') {
        joined.push('\n');
    }
    joined
}

fn scrub_pem_blocks(input: &str) -> String {
    let mut out = String::with_capacity(input.len());
    let mut rest = input;
    while let Some(start) = rest.find("-----BEGIN ") {
        out.push_str(&rest[..start]);
        let after_begin = &rest[start..];
        let header_end = after_begin.find("-----").map(|_| {
            after_begin[11..]
                .find("-----")
                .map(|p| 11 + p + 5)
                .unwrap_or(after_begin.len())
        });
        let header_slice = header_end
            .map(|e| &after_begin[..e])
            .unwrap_or(after_begin)
            .to_ascii_uppercase();
        let is_sensitive_pem = header_slice.contains("PRIVATE KEY")
            || header_slice.contains("RSA")
            || header_slice.contains("EC ")
            || header_slice.contains("OPENSSH")
            || header_slice.contains("CERTIFICATE");
        if is_sensitive_pem {
            if let Some(end_marker) = after_begin.find("-----END ") {
                let tail = &after_begin[end_marker + 9..];
                let block_end = tail
                    .find("-----")
                    .map(|p| end_marker + 9 + p + 5)
                    .unwrap_or(after_begin.len());
                out.push_str("[REDACTED_PEM]");
                rest = &after_begin[block_end..];
            } else {
                out.push_str("[REDACTED_PEM]");
                rest = "";
            }
        } else {
            let step = header_end.unwrap_or(11).min(after_begin.len());
            out.push_str(&after_begin[..step]);
            rest = &after_begin[step..];
        }
    }
    out.push_str(rest);
    out
}

fn scrub_single_line(line: &str) -> String {
    let s1 = scrub_bearer_tokens(line);
    let s2 = scrub_key_value_secrets(&s1);
    let s3 = scrub_jwt_tokens(&s2);
    scrub_long_hex_tokens(&s3)
}

fn scrub_bearer_tokens(line: &str) -> String {
    let lower = line.to_ascii_lowercase();
    let mut out = String::with_capacity(line.len());
    let mut idx = 0usize;
    while let Some(rel) = lower[idx..].find("bearer ") {
        let pos = idx + rel;
        // Require start of string or non-alphanumeric boundary before "bearer "
        let boundary_ok = pos == 0
            || !line.as_bytes()[pos - 1].is_ascii_alphanumeric();
        if !boundary_ok {
            out.push_str(&line[idx..pos + 7]);
            idx = pos + 7;
            continue;
        }
        out.push_str(&line[idx..pos]);
        out.push_str("Bearer [REDACTED]");
        let mut end = pos + 7;
        while end < line.len() && line.as_bytes()[end] == b' ' {
            end += 1;
        }
        while end < line.len() {
            let b = line.as_bytes()[end];
            if b.is_ascii_whitespace()
                || matches!(b, b'"' | b'\'' | b',' | b'}' | b']' | b')' | b';')
            {
                break;
            }
            end += 1;
        }
        idx = end;
    }
    out.push_str(&line[idx..]);
    out
}

fn is_key_boundary_before(bytes: &[u8], pos: usize) -> bool {
    if pos == 0 {
        return true;
    }
    let prev = bytes[pos - 1];
    !(prev.is_ascii_alphanumeric() || prev == b'_')
}

fn scrub_key_value_secrets(line: &str) -> String {
    let mut cur = line.to_string();
    for &key in SENSITIVE_KEYS {
        cur = scrub_single_key(&cur, key);
    }
    cur
}

fn scrub_single_key(line: &str, key: &str) -> String {
    let lower = line.to_ascii_lowercase();
    let bytes = line.as_bytes();
    let key_len = key.len();
    let mut out = String::with_capacity(line.len());
    let mut idx = 0usize;

    while let Some(rel) = lower[idx..].find(key) {
        let pos = idx + rel;
        let after_key = pos + key_len;

        if !is_key_boundary_before(bytes, pos) {
            out.push_str(&line[idx..after_key]);
            idx = after_key;
            continue;
        }

        // Case A: JSON quoted key `"key": "value"` or `"key":"value"`
        if pos > 0 && bytes[pos - 1] == b'"' && after_key < bytes.len() && bytes[after_key] == b'"' {
            let mut p = after_key + 1;
            while p < bytes.len() && bytes[p].is_ascii_whitespace() {
                p += 1;
            }
            if p < bytes.len() && bytes[p] == b':' {
                p += 1;
                while p < bytes.len() && bytes[p].is_ascii_whitespace() {
                    p += 1;
                }
                if p < bytes.len() && bytes[p] == b'"' {
                    let val_start = p + 1;
                    let mut val_end = val_start;
                    while val_end < bytes.len() {
                        if bytes[val_end] == b'\\' && val_end + 1 < bytes.len() {
                            val_end += 2;
                            continue;
                        }
                        if bytes[val_end] == b'"' {
                            break;
                        }
                        val_end += 1;
                    }
                    if val_end < bytes.len() {
                        out.push_str(&line[idx..val_start]);
                        out.push_str("[REDACTED]");
                        out.push('"');
                        idx = val_end + 1;
                        continue;
                    }
                }
            }
        }

        // Case B: CLI flag `--key value`
        if pos >= 2 && &bytes[pos - 2..pos] == b"--" && after_key < bytes.len() {
            if bytes[after_key] == b' ' {
                let mut val_start = after_key;
                while val_start < bytes.len() && bytes[val_start] == b' ' {
                    val_start += 1;
                }
                let val_end = consume_token_value(bytes, val_start);
                if val_end > val_start {
                    out.push_str(&line[idx..val_start]);
                    out.push_str("[REDACTED]");
                    idx = val_end;
                    continue;
                }
            }
        }

        // Case C: `key=value` or `key: value`
        if after_key < bytes.len() && (bytes[after_key] == b'=' || bytes[after_key] == b':') {
            let sep = bytes[after_key];
            let mut val_start = after_key + 1;
            if sep == b':' {
                while val_start < bytes.len() && bytes[val_start] == b' ' {
                    val_start += 1;
                }
            }
            let val_end = consume_token_value(bytes, val_start);
            if val_end > val_start {
                out.push_str(&line[idx..val_start]);
                out.push_str("[REDACTED]");
                idx = val_end;
                continue;
            }
        }

        out.push_str(&line[idx..after_key]);
        idx = after_key;
    }

    out.push_str(&line[idx..]);
    out
}

fn consume_token_value(bytes: &[u8], start: usize) -> usize {
    if start >= bytes.len() {
        return start;
    }
    if bytes[start] == b'"' || bytes[start] == b'\'' {
        let quote = bytes[start];
        let mut p = start + 1;
        while p < bytes.len() {
            if bytes[p] == b'\\' && p + 1 < bytes.len() {
                p += 2;
                continue;
            }
            if bytes[p] == quote {
                return p + 1;
            }
            p += 1;
        }
        return bytes.len();
    }
    let mut p = start;
    while p < bytes.len() {
        let b = bytes[p];
        if b.is_ascii_whitespace()
            || matches!(b, b'&' | b';' | b',' | b'}' | b']' | b')' | b'"' | b'\'')
        {
            break;
        }
        p += 1;
    }
    p
}

fn scrub_jwt_tokens(line: &str) -> String {
    let mut out = String::with_capacity(line.len());
    let bytes = line.as_bytes();
    let mut i = 0usize;
    while i < bytes.len() {
        if i + 3 <= bytes.len()
            && &bytes[i..i + 3] == b"eyJ"
            && (i == 0 || !bytes[i - 1].is_ascii_alphanumeric())
        {
            let mut end = i;
            let mut dots = 0usize;
            while end < bytes.len() {
                let b = bytes[end];
                if b == b'.' {
                    dots += 1;
                    end += 1;
                } else if b.is_ascii_alphanumeric() || b == b'-' || b == b'_' {
                    end += 1;
                } else {
                    break;
                }
            }
            if dots == 2 && end - i >= 24 {
                out.push_str("[REDACTED_JWT]");
                i = end;
                continue;
            }
        }
        let ch = line[i..].chars().next().unwrap();
        out.push(ch);
        i += ch.len_utf8();
    }
    out
}

fn scrub_long_hex_tokens(line: &str) -> String {
    let mut out = String::with_capacity(line.len());
    let bytes = line.as_bytes();
    let mut i = 0usize;
    while i < bytes.len() {
        if bytes[i].is_ascii_hexdigit() {
            let start = i;
            while i < bytes.len() && bytes[i].is_ascii_hexdigit() {
                i += 1;
            }
            let len = i - start;
            let left_ok = start == 0 || !bytes[start - 1].is_ascii_alphanumeric();
            let right_ok = i == bytes.len() || !bytes[i].is_ascii_alphanumeric();
            if len >= 32 && left_ok && right_ok {
                out.push_str("[REDACTED_HEX]");
            } else {
                out.push_str(&line[start..i]);
            }
        } else {
            let ch = line[i..].chars().next().unwrap();
            out.push(ch);
            i += ch.len_utf8();
        }
    }
    out
}

// =============================================================================
// 3. Diagnostic Report Collector & Path-Safe Exporter
// =============================================================================

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SanitizedHostSummary {
    pub id: String,
    pub alias: String,
    pub source: String,
    pub os: String,
    pub online: bool,
    pub route_badge: String,
    pub latency_ms: Option<f64>,
    pub sunshine_reachable: bool,
    pub sunshine_paired: bool,
    pub ssh_reachable: bool,
    pub file_agent_reachable: bool,
    pub last_error: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SanitizedMeshPeer {
    pub hostname: String,
    pub ipv4: String,
    pub is_p2p: bool,
    pub latency_ms: Option<f64>,
    pub loss_rate_pct: Option<f64>,
    pub tunnel_proto: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SanitizedMeshSummary {
    pub logged_in: bool,
    pub virtual_ip: String,
    pub routing_mode: String,
    pub peer_count: usize,
    pub peers: Vec<SanitizedMeshPeer>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SanitizedLocalHostSummary {
    pub running: bool,
    pub port: u16,
    pub privacy_active: bool,
    pub privacy_method: String,
    pub virtual_display_active: bool,
    pub auto_lock_on_disconnect: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SanitizedLogTails {
    pub stream_last_log: Vec<String>,
    pub desktop_backend_log: Vec<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DiagnosticReport {
    pub timestamp_epoch_sec: u64,
    pub timestamp_iso: String,
    pub engine_version: String,
    pub os: String,
    pub arch: String,
    pub hostname: String,
    pub state_dir: String,
    pub hosts: Vec<SanitizedHostSummary>,
    pub mesh: SanitizedMeshSummary,
    pub local_host: SanitizedLocalHostSummary,
    pub logs: SanitizedLogTails,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DiagnosticExportSummary {
    pub engine_version: String,
    pub os: String,
    pub arch: String,
    pub host_count: usize,
    pub online_hosts: usize,
    pub mesh_logged_in: bool,
    pub mesh_peer_count: usize,
    pub local_host_running: bool,
    pub auto_lock_on_disconnect: bool,
    pub stream_log_lines: usize,
    pub backend_log_lines: usize,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DiagnosticExportResult {
    pub path: String,
    pub bytes: usize,
    pub summary: DiagnosticExportSummary,
}

fn unix_secs_to_utc_parts(secs: u64) -> (i64, u32, u32, u32, u32, u32) {
    let days = (secs / 86_400) as i64;
    let rem = secs % 86_400;
    let hour = (rem / 3_600) as u32;
    let min = ((rem % 3_600) / 60) as u32;
    let sec = (rem % 60) as u32;
    // Howard Hinnant civil_from_days algorithm (UTC, zero external deps)
    let z = days + 719_468;
    let era = if z >= 0 { z } else { z - 146_096 } / 146_097;
    let doe = (z - era * 146_097) as u64;
    let yoe = (doe - doe / 1_460 + doe / 36_524 - doe / 146_096) / 365;
    let y = yoe as i64 + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = (doy - (153 * mp + 2) / 5 + 1) as u32;
    let m = (if mp < 10 { mp + 3 } else { mp - 9 }) as u32;
    let year = y + if m <= 2 { 1 } else { 0 };
    (year, m, d, hour, min, sec)
}

fn format_utc_iso(secs: u64) -> String {
    let (y, m, d, hh, mm, ss) = unix_secs_to_utc_parts(secs);
    format!("{y:04}-{m:02}-{d:02}T{hh:02}:{mm:02}:{ss:02}Z")
}

fn format_utc_filename_stamp(secs: u64) -> String {
    let (y, m, d, hh, mm, ss) = unix_secs_to_utc_parts(secs);
    format!("{y:04}{m:02}{d:02}-{hh:02}{mm:02}{ss:02}")
}

fn read_scrubbed_log_tail(path: &Path, max_lines: usize) -> Vec<String> {
    let Ok(raw) = fs::read_to_string(path) else {
        return Vec::new();
    };
    let scrubbed = scrub_sensitive_text(&raw);
    let all: Vec<&str> = scrubbed.lines().collect();
    let start = all.len().saturating_sub(max_lines);
    all[start..].iter().map(|s| (*s).to_string()).collect()
}

pub fn collect_sanitized_report(state: &AppState) -> DiagnosticReport {
    let now_sec = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0);
    let snap = state.snapshot();
    let dp = crate::display_privacy::current_status(&state.state_dir, true, "");

    let hosts: Vec<SanitizedHostSummary> = snap
        .hosts
        .iter()
        .map(|h| {
            let probe = snap.probes.get(&h.id);
            let os = if !h.platform.trim().is_empty() {
                h.platform.clone()
            } else {
                probe
                    .and_then(|p| p.metrics.as_ref())
                    .map(|m| m.os_name.clone())
                    .unwrap_or_else(|| "unknown".to_string())
            };
            SanitizedHostSummary {
                id: h.id.clone(),
                alias: h.alias.clone(),
                source: h.source.clone(),
                os,
                online: probe.map(|p| p.online).unwrap_or(false),
                route_badge: probe.map(|p| p.route_badge.clone()).unwrap_or_default(),
                latency_ms: probe.and_then(|p| p.latency_ms),
                sunshine_reachable: probe.map(|p| p.sunshine_reachable).unwrap_or(false),
                sunshine_paired: probe.map(|p| p.sunshine_paired).unwrap_or(false),
                ssh_reachable: probe.map(|p| p.ssh_reachable).unwrap_or(false),
                file_agent_reachable: probe.map(|p| p.file_agent_reachable).unwrap_or(false),
                last_error: scrub_sensitive_text(
                    probe.map(|p| p.last_error.as_str()).unwrap_or(""),
                ),
            }
        })
        .collect();

    let peers: Vec<SanitizedMeshPeer> = snap
        .mesh
        .peers
        .iter()
        .map(|p| SanitizedMeshPeer {
            hostname: p.hostname.clone(),
            ipv4: p.ipv4.clone(),
            is_p2p: p.is_p2p,
            latency_ms: p.latency_ms,
            loss_rate_pct: p.loss_rate_pct,
            tunnel_proto: p.tunnel_proto.clone(),
        })
        .collect();

    let mesh = SanitizedMeshSummary {
        logged_in: snap.mesh.logged_in,
        virtual_ip: snap.mesh.virtual_ip,
        routing_mode: snap.mesh.routing_mode,
        peer_count: peers.len(),
        peers,
    };

    let local_host = SanitizedLocalHostSummary {
        running: snap.local_host.running,
        port: snap.local_host.port,
        privacy_active: dp.privacy_active,
        privacy_method: dp.privacy_method,
        virtual_display_active: dp.virtual_display_active,
        auto_lock_on_disconnect: snap.settings.auto_lock_on_disconnect,
    };

    let logs = SanitizedLogTails {
        stream_last_log: read_scrubbed_log_tail(
            &state.state_dir.join("stream-last.log"),
            MAX_LOG_TAIL_LINES,
        ),
        desktop_backend_log: read_scrubbed_log_tail(
            &state.state_dir.join("desktop-backend.log"),
            MAX_LOG_TAIL_LINES,
        ),
    };

    let host_name = hostname::get()
        .ok()
        .and_then(|s| s.into_string().ok())
        .unwrap_or_else(|| "unknown".to_string());

    DiagnosticReport {
        timestamp_epoch_sec: now_sec,
        timestamp_iso: format_utc_iso(now_sec),
        engine_version: ENGINE_VERSION.to_string(),
        os: nodedeck_core::platform::current_platform_name().to_string(),
        arch: std::env::consts::ARCH.to_string(),
        hostname: host_name,
        state_dir: state.state_dir.to_string_lossy().into_owned(),
        hosts,
        mesh,
        local_host,
        logs,
    }
}

fn expand_tilde_path(raw: &str) -> PathBuf {
    let trimmed = raw.trim();
    if let Some(rest) = trimmed
        .strip_prefix("~/")
        .or_else(|| trimmed.strip_prefix("~\\"))
    {
        if let Some(home) = dirs::home_dir() {
            return home.join(rest);
        }
    }
    PathBuf::from(trimmed)
}

fn is_forbidden_system_export_path(path: &Path) -> bool {
    let norm = path
        .to_string_lossy()
        .replace('\\', "/")
        .to_ascii_lowercase();
    let trimmed = norm.trim_end_matches('/');

    // Allow OS temp directories (/tmp, /private/tmp, /var/folders) explicitly before checking system roots
    if trimmed == "/tmp"
        || trimmed.starts_with("/tmp/")
        || trimmed == "/private/tmp"
        || trimmed.starts_with("/private/tmp/")
        || trimmed.starts_with("/var/folders/")
        || trimmed.starts_with("/private/var/folders/")
    {
        return false;
    }

    const UNIX_FORBIDDEN_PREFIXES: &[&str] = &[
        "/etc",
        "/bin",
        "/sbin",
        "/usr",
        "/lib",
        "/lib64",
        "/boot",
        "/dev",
        "/proc",
        "/sys",
        "/root",
        "/system",
        "/library",
        "/applications",
        "/private/etc",
        "/private/var/db",
        "/var/run",
        "/var/db",
    ];
    for prefix in UNIX_FORBIDDEN_PREFIXES {
        if trimmed == *prefix || trimmed.starts_with(&format!("{prefix}/")) {
            return true;
        }
    }

    const WIN_FORBIDDEN_SEGMENTS: &[&str] = &[
        ":/windows",
        ":/program files",
        ":/program files (x86)",
        ":/programdata",
        ":/system volume information",
        "/$recycle.bin",
    ];
    for seg in WIN_FORBIDDEN_SEGMENTS {
        if trimmed.contains(&format!("{seg}/")) || trimmed.ends_with(seg) {
            return true;
        }
    }

    false
}

/// Validates and sanitizes a user-specified diagnostic export destination path.
pub fn validate_export_path(raw: &str) -> Result<PathBuf> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        bail!("Export output_path cannot be empty");
    }
    if trimmed.contains('\0') {
        bail!("Export output_path contains null byte");
    }
    if trimmed.ends_with('/') || trimmed.ends_with('\\') {
        bail!("Export output_path must be a file path, not a directory");
    }

    let expanded = expand_tilde_path(trimmed);
    for comp in expanded.components() {
        if matches!(comp, Component::ParentDir) {
            bail!("Export output_path must not contain parent directory traversal ('..')");
        }
    }

    let abs = if expanded.is_absolute() {
        expanded
    } else {
        std::env::current_dir()
            .unwrap_or_else(|_| PathBuf::from("."))
            .join(expanded)
    };

    if nodedeck_core::peer_protocol::is_protected_security_path(&abs) {
        bail!("Refusing to export diagnostics to protected security/credential path");
    }
    if is_forbidden_system_export_path(&abs) {
        bail!("Refusing to export diagnostics to system directory");
    }
    if abs.is_dir() {
        bail!("Export output_path points to an existing directory");
    }
    Ok(abs)
}

fn default_export_candidates(state_dir: &Path, stamp: &str) -> Vec<PathBuf> {
    let filename = format!("nodedeck-diagnostics-{stamp}.json");
    let mut out = Vec::new();
    if let Some(dl) = dirs::download_dir().or_else(|| dirs::home_dir().map(|h| h.join("Downloads")))
    {
        out.push(dl.join(&filename));
    }
    out.push(state_dir.join("diagnostics").join(&filename));
    out
}

pub fn export_diagnostics(
    state: &AppState,
    output_path: Option<&str>,
) -> Result<DiagnosticExportResult> {
    let report = collect_sanitized_report(state);
    let stamp = format_utc_filename_stamp(report.timestamp_epoch_sec);
    let summary = DiagnosticExportSummary {
        engine_version: report.engine_version.clone(),
        os: report.os.clone(),
        arch: report.arch.clone(),
        host_count: report.hosts.len(),
        online_hosts: report.hosts.iter().filter(|h| h.online).count(),
        mesh_logged_in: report.mesh.logged_in,
        mesh_peer_count: report.mesh.peer_count,
        local_host_running: report.local_host.running,
        auto_lock_on_disconnect: report.local_host.auto_lock_on_disconnect,
        stream_log_lines: report.logs.stream_last_log.len(),
        backend_log_lines: report.logs.desktop_backend_log.len(),
    };

    let json_str = serde_json::to_string_pretty(&report)
        .context("Failed to serialize sanitized diagnostic report")?;
    let bytes = json_str.len();

    let final_path = if let Some(raw) = output_path.map(str::trim).filter(|s| !s.is_empty()) {
        let validated = validate_export_path(raw)?;
        if let Some(parent) = validated.parent() {
            fs::create_dir_all(parent)
                .with_context(|| format!("Failed to create parent directory {}", parent.display()))?;
        }
        fs::write(&validated, json_str.as_bytes())
            .with_context(|| format!("Failed to write diagnostics to {}", validated.display()))?;
        validated
    } else {
        let mut written_path: Option<PathBuf> = None;
        let mut last_err: Option<anyhow::Error> = None;
        for cand in default_export_candidates(&state.state_dir, &stamp) {
            if let Some(parent) = cand.parent() {
                if let Err(e) = fs::create_dir_all(parent) {
                    last_err = Some(anyhow!("mkdir {}: {e}", parent.display()));
                    continue;
                }
            }
            match fs::write(&cand, json_str.as_bytes()) {
                Ok(()) => {
                    written_path = Some(cand);
                    break;
                }
                Err(e) => {
                    last_err = Some(anyhow!("write {}: {e}", cand.display()));
                }
            }
        }
        written_path.ok_or_else(|| {
            last_err.unwrap_or_else(|| anyhow!("Failed to write diagnostic report to default path"))
        })?
    };

    Ok(DiagnosticExportResult {
        path: final_path.to_string_lossy().into_owned(),
        bytes,
        summary,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn scrub_sensitive_text_removes_all_tokens_passwords_and_private_keys() {
        let sample = r#"
2026-12-23 INFO connecting with Authorization: Bearer super_secret_bearer_token_999
2026-12-23 DEBUG query ?token=abc123456789&access_token=acc_secret_xyz&refresh_token=ref_secret_987
2026-12-23 DEBUG headers X-NodeDeck-UI-Token: 0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef
2026-12-23 DEBUG payload {"ui_token": "tok_ui_111", "peer_token": "tok_peer_222", "client_token": "tok_cli_333", "password": "MyUltraSecretPassword!", "private_key": "raw_priv_val"}
2026-12-23 DEBUG cli --rikey deadbeef00112233445566778899aabb --password cli_secret_pw
2026-12-23 DEBUG jwt eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.dozjgNryP4J3jVmNHl0w5N_XgL0n3I9PlFUP0THsR8U
2026-12-23 DEBUG rawhex aabbccddeeff00112233445566778899aabbccdd
-----BEGIN RSA PRIVATE KEY-----
MIIEowIBAAKCAQEA1234567890SECRETKEYMATERIAL
-----END RSA PRIVATE KEY-----
2026-12-23 INFO harmless line fps=60 rtt=4ms host=mac-studio
"#;
        let scrubbed = scrub_sensitive_text(sample);

        for forbidden in [
            "super_secret_bearer_token_999",
            "abc123456789",
            "acc_secret_xyz",
            "ref_secret_987",
            "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef",
            "tok_ui_111",
            "tok_peer_222",
            "tok_cli_333",
            "MyUltraSecretPassword!",
            "raw_priv_val",
            "deadbeef00112233445566778899aabb",
            "cli_secret_pw",
            "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9",
            "aabbccddeeff00112233445566778899aabbccdd",
            "MIIEowIBAAKCAQEA1234567890SECRETKEYMATERIAL",
        ] {
            assert!(
                !scrubbed.contains(forbidden),
                "LEAK DETECTED for `{forbidden}` in:\n{scrubbed}"
            );
        }
        assert!(scrubbed.contains("harmless line fps=60 rtt=4ms host=mac-studio"));
        assert!(scrubbed.contains("[REDACTED_PEM]"));
        assert!(scrubbed.contains("[REDACTED_HEX]"));
        assert!(scrubbed.contains("[REDACTED_JWT]"));
    }

    #[test]
    fn export_path_validation_blocks_system_and_security_paths() {
        assert!(validate_export_path("/etc/passwd").is_err());
        assert!(validate_export_path("/usr/bin/nodedeck-diag.json").is_err());
        assert!(validate_export_path("~/.ssh/id_rsa").is_err());
        assert!(validate_export_path("/tmp/../etc/shadow").is_err());
        assert!(validate_export_path("~/.config/nodedeck/client.key").is_err());
        assert!(validate_export_path("C:\\Windows\\System32\\diag.json").is_err());

        let ok_tmp = std::env::temp_dir().join("nodedeck-diag-unit-valid.json");
        assert!(validate_export_path(&ok_tmp.to_string_lossy()).is_ok());
    }

    #[test]
    fn collect_and_export_diagnostics_scrubs_logs_and_excludes_secrets() {
        let tmp = std::env::temp_dir().join(format!("nd-diag-test-{}", rand::random::<u32>()));
        let state = AppState::new_with_state_dir(Some(tmp.clone())).expect("AppState");

        // Plant sensitive secrets in logs and account state
        fs::write(
            tmp.join("stream-last.log"),
            "FIRST_FRAME_DECODED\n--rikey 00112233445566778899aabbccddeeff\nBearer very_secret_bearer\nSTATS fps=60 frames=60\n",
        )
        .unwrap();
        fs::write(
            tmp.join("desktop-backend.log"),
            "ui_token=secret_ui_tok_value\n-----BEGIN PRIVATE KEY-----\nTOPSECRETKEYDATA\n-----END PRIVATE KEY-----\nengine ready\n",
        )
        .unwrap();

        let out_file = tmp.join("exported-diag.json");
        let res = export_diagnostics(&state, Some(&out_file.to_string_lossy()))
            .expect("export_diagnostics");
        assert!(res.bytes > 100);
        assert_eq!(res.summary.engine_version, ENGINE_VERSION);

        let raw = fs::read_to_string(&out_file).expect("read exported json");
        let parsed: serde_json::Value = serde_json::from_str(&raw).expect("valid json");
        assert_eq!(parsed["engine_version"].as_str(), Some(ENGINE_VERSION));

        for secret in [
            "00112233445566778899aabbccddeeff",
            "very_secret_bearer",
            "secret_ui_tok_value",
            "TOPSECRETKEYDATA",
            "BEGIN PRIVATE KEY",
            "BEGIN RSA PRIVATE KEY",
        ] {
            assert!(!raw.contains(secret), "Secret `{secret}` leaked into diagnostic export!");
        }
        assert!(raw.contains("FIRST_FRAME_DECODED"));
        assert!(raw.contains("engine ready"));

        let _ = fs::remove_dir_all(&tmp);
    }

    #[test]
    fn lock_local_screen_respects_dry_run_env_var() {
        std::env::set_var("NODEDECK_TEST_DRY_RUN_LOCK", "1");
        let method = lock_local_screen().expect("dry run lock must succeed");
        assert_eq!(method, "dry_run");
    }
}
