//! Platform Adapter Layer (RustDesk-style `#[cfg(target_os)]` isolation)
//!
//! All OS-specific paths, service orchestration, privilege elevation, and binary
//! discovery live behind this clean boundary so `nodedeck-core` business logic
//! stays 100% portable across macOS, Linux, Android, and future Windows/iOS builds.

use std::path::PathBuf;

#[cfg(target_os = "linux")]
pub mod linux;
#[cfg(target_os = "macos")]
pub mod macos;
#[cfg(target_os = "android")]
pub mod android;
#[cfg(target_os = "windows")]
pub mod windows;

#[derive(Debug, Clone)]
pub struct PlatformPaths {
    pub state_dir: PathBuf,
    pub easytier_core_candidates: Vec<PathBuf>,
    pub easytier_cli_candidates: Vec<PathBuf>,
}

pub fn current_platform_name() -> &'static str {
    #[cfg(target_os = "macos")]
    {
        "macos"
    }
    #[cfg(target_os = "linux")]
    {
        "linux"
    }
    #[cfg(target_os = "android")]
    {
        "android"
    }
    #[cfg(target_os = "ios")]
    {
        "ios"
    }
    #[cfg(target_os = "windows")]
    {
        "windows"
    }
    #[cfg(not(any(
        target_os = "macos",
        target_os = "linux",
        target_os = "android",
        target_os = "ios",
        target_os = "windows"
    )))]
    {
        "unknown"
    }
}

pub fn default_platform_paths() -> PlatformPaths {
    #[cfg(target_os = "linux")]
    {
        linux::default_paths()
    }
    #[cfg(target_os = "macos")]
    {
        macos::default_paths()
    }
    #[cfg(target_os = "android")]
    {
        android::default_paths()
    }
    #[cfg(target_os = "windows")]
    {
        windows::default_paths()
    }
    #[cfg(not(any(
        target_os = "linux",
        target_os = "macos",
        target_os = "android",
        target_os = "windows"
    )))]
    {
        PlatformPaths {
            state_dir: dirs::config_dir()
                .unwrap_or_else(|| PathBuf::from("."))
                .join("nodedeck"),
            easytier_core_candidates: Vec::new(),
            easytier_cli_candidates: Vec::new(),
        }
    }
}

pub fn resolve_first_executable(candidates: &[PathBuf]) -> Option<PathBuf> {
    candidates.iter().find(|p| p.is_file()).cloned()
}

/// Cryptographically secure random hex token generator backed by OS CSPRNG (`getrandom`).
pub fn generate_secure_hex_token(num_bytes: usize) -> String {
    let n = num_bytes.max(16);
    let mut buf = vec![0u8; n];
    if getrandom::getrandom(&mut buf).is_err() {
        // Impossible on supported OSes; deterministic-free fallback mixing time + pid + stack addr.
        use sha2::{Digest, Sha256};
        let nanos = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_nanos())
            .unwrap_or(0);
        let mut h = Sha256::new();
        h.update(nanos.to_le_bytes());
        h.update(std::process::id().to_le_bytes());
        h.update((buf.as_ptr() as usize).to_le_bytes());
        let digest = h.finalize();
        for (i, b) in buf.iter_mut().enumerate() {
            *b = digest[i % digest.len()];
        }
    }
    let mut out = String::with_capacity(buf.len() * 2);
    for b in buf {
        out.push_str(&format!("{b:02x}"));
    }
    out
}

/// Constant-time byte comparison to prevent timing attacks on bearer/UI/host tokens.
pub fn constant_time_eq(a: &[u8], b: &[u8]) -> bool {
    if a.len() != b.len() {
        return false;
    }
    let mut diff = 0u8;
    for (&x, &y) in a.iter().zip(b.iter()) {
        diff |= x ^ y;
    }
    diff == 0
}

/// Writes a sensitive file (tokens, credentials, private keys) with strict owner-only permissions:
/// - Unix: mode `0600` (owner read/write only)
/// - Windows: removes inherited ACLs and grants Full Control strictly to current user, SYSTEM, and Administrators.
pub fn secure_write_file(path: &std::path::Path, content: &[u8]) -> std::io::Result<()> {
    use std::io::Write;
    if let Some(parent) = path.parent() {
        std::fs::create_dir_all(parent)?;
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let _ = std::fs::set_permissions(parent, std::fs::Permissions::from_mode(0o700));
        }
    }
    // Atomic write via sibling temp file (created with 0600 on Unix before writing bytes)
    // so concurrent readers (nodedeck-engine & nodedeck-mesh-daemon) NEVER see truncated JSON.
    let pid = std::process::id();
    let nonce = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    let tmp_name = format!(
        ".{}.tmp.{}.{}",
        path.file_name().and_then(|s| s.to_str()).unwrap_or("nd"),
        pid,
        nonce
    );
    let tmp_path = path
        .parent()
        .map(|p| p.join(&tmp_name))
        .unwrap_or_else(|| std::path::PathBuf::from(&tmp_name));

    let write_res: std::io::Result<()> = (|| {
        #[cfg(unix)]
        let mut f = {
            use std::os::unix::fs::OpenOptionsExt;
            std::fs::OpenOptions::new()
                .write(true)
                .create_new(true)
                .mode(0o600)
                .open(&tmp_path)?
        };
        #[cfg(not(unix))]
        let mut f = std::fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .open(&tmp_path)?;
        f.write_all(content)?;
        let _ = f.sync_all();
        drop(f);
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let _ = std::fs::set_permissions(&tmp_path, std::fs::Permissions::from_mode(0o600));
        }
        std::fs::rename(&tmp_path, path)
    })();
    if let Err(err) = write_res {
        let _ = std::fs::remove_file(&tmp_path);
        return Err(err);
    }
    #[cfg(windows)]
    {
        use std::os::windows::process::CommandExt;
        const CREATE_NO_WINDOW: u32 = 0x0800_0000;
        if let Ok(user) = std::env::var("USERNAME") {
            let trimmed = user.trim();
            if !trimmed.is_empty() {
                let mut cmd = std::process::Command::new("icacls.exe");
                cmd.arg(path)
                    .arg("/inheritance:r")
                    .arg("/grant:r")
                    .arg(format!("{trimmed}:(F)"))
                    .arg("*S-1-5-18:(F)")
                    .arg("*S-1-5-32-544:(F)")
                    .creation_flags(CREATE_NO_WINDOW);
                let _ = cmd.output();
            }
        }
    }
    Ok(())
}

/// Parses Sunshine `/serverinfo` XML to determine whether a live stream session is truly active.
/// Requires `<currentgame>` non-zero AND `<state>` ending with `_SERVER_BUSY` when `<state>` is present,
/// preventing false positives when Sunshine reports `SUNSHINE_SERVER_FREE` with a stale `<currentgame>`.
pub fn is_serverinfo_stream_busy(xml: &str) -> bool {
    let current_game = xml
        .find("<currentgame>")
        .and_then(|start| {
            let rest = &xml[start + "<currentgame>".len()..];
            rest.find("</currentgame>").map(|end| rest[..end].trim())
        })
        .unwrap_or("");
    if current_game.is_empty() || current_game == "0" {
        return false;
    }
    if let Some(start) = xml.find("<state>") {
        let rest = &xml[start + "<state>".len()..];
        if let Some(end) = rest.find("</state>") {
            let st = rest[..end].trim();
            if !st.is_empty() {
                return st.ends_with("_SERVER_BUSY");
            }
        }
    }
    true
}

#[cfg(test)]
mod security_primitive_tests {
    use super::*;

    #[test]
    fn serverinfo_busy_requires_server_busy_state() {
        assert!(!is_serverinfo_stream_busy(
            "<root><state>SUNSHINE_SERVER_FREE</state><currentgame>958645192</currentgame></root>"
        ));
        assert!(is_serverinfo_stream_busy(
            "<root><state>SUNSHINE_SERVER_BUSY</state><currentgame>958645192</currentgame></root>"
        ));
        assert!(!is_serverinfo_stream_busy(
            "<root><state>SUNSHINE_SERVER_BUSY</state><currentgame>0</currentgame></root>"
        ));
        assert!(is_serverinfo_stream_busy(
            "<root><currentgame>12345</currentgame></root>"
        ));
    }

    #[test]
    fn csprng_tokens_are_unique_and_correct_length() {
        let a = generate_secure_hex_token(32);
        let b = generate_secure_hex_token(32);
        assert_eq!(a.len(), 64);
        assert_eq!(b.len(), 64);
        assert_ne!(a, b);
    }

    #[test]
    fn constant_time_eq_works() {
        assert!(constant_time_eq(b"secret123", b"secret123"));
        assert!(!constant_time_eq(b"secret123", b"secret124"));
        assert!(!constant_time_eq(b"short", b"longer"));
    }

    #[test]
    fn secure_write_file_sets_0600_on_unix() {
        let dir = std::env::temp_dir().join(format!("nd-secwrite-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        let file = dir.join("secret.json");
        secure_write_file(&file, b"{\"secret\":true}").unwrap();
        assert_eq!(std::fs::read_to_string(&file).unwrap(), "{\"secret\":true}");
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let mode = std::fs::metadata(&file).unwrap().permissions().mode() & 0o777;
            assert_eq!(mode, 0o600);
        }
        let _ = std::fs::remove_dir_all(&dir);
    }
}
