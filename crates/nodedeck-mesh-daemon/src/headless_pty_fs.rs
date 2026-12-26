//! Full v4.0 Headless Linux PeerFS, Zero-SSH Persistent PTY & Clipboard Engine
//! for `nodedeck-mesh-daemon` (:48025).
//!
//! Brings headless Linux hosts (`x830`, `5090`, Ubuntu servers) to 100% API parity
//! with `crates/nodedeck-engine/src/peer_fs.rs` + `pty_terminal.rs`:
//! - `/peer/v1/pty/{list,open,input,poll,resize,close}` (real `openpty` running as desktop `owner_user`)
//! - `/peer/v1/{list,mkdir,delete,stat,upload,download}` (streaming binary PeerFS with `owner_user` home & chown)
//! - `/peer/v1/clipboard` (GET/POST with `xclip`/`xsel`/`wl-clipboard` + headless fallback)

#![cfg_attr(not(target_os = "linux"), allow(dead_code, unused_imports))]

use anyhow::{anyhow, bail, Context, Result};
use base64::Engine as _;
use rand::RngCore;
use serde::Serialize;
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::collections::{HashMap, HashSet, VecDeque};
use std::fs;
use std::io::{Read, Write};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU16, Ordering};
use std::sync::{Arc, Mutex, OnceLock};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpStream;
use tokio::sync::Notify;

pub const MAX_PTY_SESSIONS: usize = 16;
pub const MAX_SCROLLBACK_BYTES: usize = 256 * 1024;
pub const EXITED_SESSION_TTL: Duration = Duration::from_secs(600);
pub const DEFAULT_POLL_TIMEOUT_MS: u64 = 1500;
pub const MAX_CLIPBOARD_BYTES: usize = 256 * 1024;

// ============================================================================
// Query String Parsing & Percent-Decoding
// ============================================================================

pub fn percent_decode(input: &str) -> String {
    let bytes = input.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        match bytes[i] {
            b'%' if i + 2 < bytes.len() => {
                let h1 = (bytes[i + 1] as char).to_digit(16);
                let h2 = (bytes[i + 2] as char).to_digit(16);
                if let (Some(a), Some(b)) = (h1, h2) {
                    out.push(((a << 4) | b) as u8);
                    i += 3;
                    continue;
                }
                out.push(b'%');
                i += 1;
            }
            b'+' => {
                out.push(b' ');
                i += 1;
            }
            b => {
                out.push(b);
                i += 1;
            }
        }
    }
    String::from_utf8_lossy(&out).into_owned()
}

pub fn parse_query_map(raw_target: &str) -> (&str, HashMap<String, String>) {
    let mut map = HashMap::new();
    let Some((path, qs)) = raw_target.split_once('?') else {
        return (raw_target, map);
    };
    for pair in qs.split('&') {
        if pair.is_empty() {
            continue;
        }
        if let Some((k, v)) = pair.split_once('=') {
            map.insert(percent_decode(k), percent_decode(v));
        } else {
            map.insert(percent_decode(pair), String::new());
        }
    }
    (path, map)
}

// ============================================================================
// Owner User Resolution & Security Guards
// ============================================================================

#[cfg(unix)]
#[derive(Debug, Clone)]
pub struct UnixOwnerInfo {
    pub username: String,
    pub uid: u32,
    pub gid: u32,
    pub home: PathBuf,
    pub shell: String,
}

#[cfg(unix)]
pub fn lookup_unix_owner(owner_user: Option<&str>) -> Option<UnixOwnerInfo> {
    let user = owner_user?.trim();
    if user.is_empty() {
        return None;
    }
    let c_user = std::ffi::CString::new(user).ok()?;
    unsafe {
        let pw = libc::getpwnam(c_user.as_ptr());
        if pw.is_null() {
            return None;
        }
        let uid = (*pw).pw_uid;
        let gid = (*pw).pw_gid;
        let home = if (*pw).pw_dir.is_null() {
            PathBuf::from(format!("/home/{user}"))
        } else {
            PathBuf::from(std::ffi::CStr::from_ptr((*pw).pw_dir).to_string_lossy().into_owned())
        };
        let shell = if (*pw).pw_shell.is_null() {
            "/bin/bash".to_string()
        } else {
            let s = std::ffi::CStr::from_ptr((*pw).pw_shell).to_string_lossy().into_owned();
            if s.is_empty() || s.ends_with("nologin") || s.ends_with("false") {
                "/bin/bash".to_string()
            } else {
                s
            }
        };
        Some(UnixOwnerInfo {
            username: user.to_string(),
            uid,
            gid,
            home,
            shell,
        })
    }
}

pub fn owner_home_dir(owner_user: Option<&str>) -> PathBuf {
    #[cfg(unix)]
    if let Some(info) = lookup_unix_owner(owner_user) {
        if info.home.is_dir() {
            return info.home;
        }
    }
    if let Some(u) = owner_user.filter(|s| !s.is_empty() && *s != "root") {
        let p = PathBuf::from(format!("/home/{u}"));
        if p.is_dir() {
            return p;
        }
    }
    dirs::home_dir().unwrap_or_else(|| PathBuf::from("/"))
}

pub fn expand_owner_path(owner_user: Option<&str>, raw: &str) -> PathBuf {
    let home = owner_home_dir(owner_user);
    let t = raw.trim();
    if t.is_empty() || t == "~" {
        return home;
    }
    if let Some(rest) = t.strip_prefix("~/").or_else(|| t.strip_prefix("~\\")) {
        return home.join(rest);
    }
    PathBuf::from(t)
}

pub fn is_protected_security_path(path: &Path) -> bool {
    if nodedeck_core::peer_protocol::is_protected_security_path(path) {
        return true;
    }
    let resolved = fs::canonicalize(path).unwrap_or_else(|_| path.to_path_buf());
    let s = resolved.to_string_lossy().to_ascii_lowercase().replace('\\', "/");
    let blocked_prefixes = ["/etc/shadow", "/etc/gshadow", "/etc/sudoers", "/root/.ssh"];
    blocked_prefixes.iter().any(|b| s == *b || s.starts_with(&format!("{b}/")))
}

#[cfg(unix)]
pub fn chown_to_owner(path: &Path, owner_user: Option<&str>) {
    unsafe {
        if libc::geteuid() != 0 {
            return;
        }
    }
    let Some(info) = lookup_unix_owner(owner_user) else {
        return;
    };
    if let Ok(c_path) = std::ffi::CString::new(path.to_string_lossy().as_bytes()) {
        unsafe {
            let _ = libc::chown(c_path.as_ptr(), info.uid, info.gid);
        }
    }
}

#[cfg(not(unix))]
pub fn chown_to_owner(_path: &Path, _owner_user: Option<&str>) {}

// ============================================================================
// PeerFS File Transfer Helpers (100% schema parity with peer_fs.rs)
// ============================================================================

#[derive(Debug, Clone, Serialize)]
pub struct HeadlessFsEntry {
    pub name: String,
    pub path: String,
    pub is_dir: bool,
    pub size: u64,
    pub modified: i64,
}

pub fn fs_list_dir(owner_user: Option<&str>, req_path: &str) -> Result<(String, String, Vec<HeadlessFsEntry>)> {
    let home_pb = owner_home_dir(owner_user);
    let home_str = home_pb.to_string_lossy().into_owned();
    let target_pb = expand_owner_path(owner_user, req_path);
    let canonical = fs::canonicalize(&target_pb).unwrap_or(target_pb);
    let cwd_str = canonical.to_string_lossy().into_owned();

    let mut entries = Vec::new();
    let read_dir = fs::read_dir(&cwd_str).with_context(|| format!("读取目录失败: {cwd_str}"))?;
    for item in read_dir.flatten() {
        let name = item.file_name().to_string_lossy().into_owned();
        if name == ".DS_Store" || name == "desktop.ini" || name == "NTUSER.DAT" {
            continue;
        }
        let Ok(meta) = item.metadata() else {
            continue;
        };
        let is_dir = meta.is_dir();
        let size = if is_dir { 0 } else { meta.len() };
        let modified = meta
            .modified()
            .ok()
            .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
            .map(|d| d.as_secs() as i64)
            .unwrap_or(0);
        let entry_path = item.path().to_string_lossy().into_owned();
        entries.push(HeadlessFsEntry {
            name,
            path: entry_path,
            is_dir,
            size,
            modified,
        });
    }
    entries.sort_by(|a, b| {
        b.is_dir
            .cmp(&a.is_dir)
            .then_with(|| a.name.to_ascii_lowercase().cmp(&b.name.to_ascii_lowercase()))
    });
    Ok((cwd_str, home_str, entries))
}

pub fn fs_mkdir(owner_user: Option<&str>, req_path: &str) -> Result<String> {
    let p = expand_owner_path(owner_user, req_path);
    if p.as_os_str().is_empty() {
        bail!("目录路径不能为空");
    }
    fs::create_dir_all(&p).with_context(|| format!("创建目录失败: {}", p.display()))?;
    chown_to_owner(&p, owner_user);
    Ok(p.to_string_lossy().into_owned())
}

pub fn fs_delete(owner_user: Option<&str>, req_path: &str) -> Result<()> {
    let p = expand_owner_path(owner_user, req_path);
    let canonical = fs::canonicalize(&p).unwrap_or(p.clone());
    if canonical == Path::new("/") || canonical == owner_home_dir(owner_user) {
        bail!("拒绝删除根目录或主目录");
    }
    let meta = fs::symlink_metadata(&p).with_context(|| format!("目标不存在: {}", p.display()))?;
    if meta.is_dir() {
        fs::remove_dir_all(&p).with_context(|| format!("删除目录失败: {}", p.display()))?;
    } else {
        fs::remove_file(&p).with_context(|| format!("删除文件失败: {}", p.display()))?;
    }
    Ok(())
}

pub fn make_non_colliding_name(original: &str, existing: &HashSet<String>) -> String {
    let (stem, ext) = match original.rfind('.') {
        Some(idx) if idx > 0 => (&original[..idx], &original[idx..]),
        _ => (original, ""),
    };
    for i in 1..10_000 {
        let cand = format!("{stem} ({i}){ext}");
        if !existing.iter().any(|e| e.eq_ignore_ascii_case(&cand)) {
            return cand;
        }
    }
    format!("{stem}-{}{ext}", rand::random::<u32>())
}

pub async fn handle_upload_stream(
    stream: &mut TcpStream,
    initial_body: &[u8],
    content_len: u64,
    query: &HashMap<String, String>,
    owner_user: Option<&str>,
) -> Result<(u16, &'static str, Value)> {
    let dir_raw = query.get("dir").cloned().unwrap_or_else(|| "~".into());
    let name_raw = query.get("name").cloned().unwrap_or_default().trim().to_string();
    let policy = query
        .get("conflict")
        .map(|s| s.trim().to_ascii_lowercase())
        .unwrap_or_else(|| "overwrite".into());

    if name_raw.is_empty() || name_raw.contains('/') || name_raw.contains('\\') || name_raw == "." || name_raw == ".." {
        return Ok((400, "Bad Request", json!({"ok": false, "error": "Invalid upload filename"})));
    }
    let dir_path = expand_owner_path(owner_user, &dir_raw);
    if is_protected_security_path(&dir_path) || is_protected_security_path(&dir_path.join(&name_raw)) {
        return Ok((
            403,
            "Forbidden",
            json!({"ok": false, "code": "PROTECTED_PATH", "error": "Access to protected security/credential path is denied"}),
        ));
    }
    let _ = fs::create_dir_all(&dir_path);
    chown_to_owner(&dir_path, owner_user);

    let mut existing = HashSet::new();
    if let Ok(rd) = fs::read_dir(&dir_path) {
        for ent in rd.flatten() {
            existing.insert(ent.file_name().to_string_lossy().into_owned());
        }
    }
    let mut final_name = name_raw.clone();
    if existing.iter().any(|e| e.eq_ignore_ascii_case(&name_raw)) {
        match policy.as_str() {
            "skip" => {
                let full = dir_path.join(&name_raw).to_string_lossy().into_owned();
                return Ok((200, "OK", json!({"ok": true, "path": full, "bytes": 0, "skipped": true})));
            }
            "rename" => {
                final_name = make_non_colliding_name(&name_raw, &existing);
            }
            _ => {}
        }
    }

    let final_path = dir_path.join(&final_name);
    let part_path = dir_path.join(format!(".nodedeck-part-{}", rand::random::<u32>()));
    let mut file = match fs::File::create(&part_path) {
        Ok(f) => f,
        Err(e) => {
            return Ok((500, "Internal Server Error", json!({"ok": false, "error": e.to_string()})));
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
        match tokio::time::timeout(Duration::from_secs(30), stream.read(&mut io_buf[..to_read])).await {
            Ok(Ok(0)) | Ok(Err(_)) | Err(_) => {
                failed = true;
                break;
            }
            Ok(Ok(n)) => {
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
        let _ = fs::remove_file(&part_path);
        return Ok((400, "Bad Request", json!({"ok": false, "error": "Incomplete upload stream"})));
    }

    if final_path.exists() {
        let _ = fs::remove_file(&final_path);
    }
    if let Err(e) = fs::rename(&part_path, &final_path) {
        let _ = fs::remove_file(&part_path);
        return Ok((500, "Internal Server Error", json!({"ok": false, "error": e.to_string()})));
    }
    chown_to_owner(&final_path, owner_user);

    Ok((
        200,
        "OK",
        json!({
            "ok": true,
            "path": final_path.to_string_lossy(),
            "bytes": written,
            "skipped": false
        }),
    ))
}

pub async fn handle_download_stream(
    stream: &mut TcpStream,
    query: &HashMap<String, String>,
    owner_user: Option<&str>,
) -> Result<Option<(u16, &'static str, Value)>> {
    let req_path = query.get("path").cloned().unwrap_or_default();
    let p = expand_owner_path(owner_user, &req_path);
    if is_protected_security_path(&p) {
        return Ok(Some((
            403,
            "Forbidden",
            json!({"ok": false, "code": "PROTECTED_PATH", "error": "Access to protected security/credential path is denied"}),
        )));
    }
    let meta = match fs::metadata(&p) {
        Ok(m) if !m.is_dir() => m,
        _ => {
            return Ok(Some((404, "Not Found", json!({"ok": false, "error": "File not found"}))));
        }
    };
    let file_size = meta.len();
    let mut file = match fs::File::open(&p) {
        Ok(f) => f,
        Err(e) => {
            return Ok(Some((500, "Internal Server Error", json!({"ok": false, "error": e.to_string()}))));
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
    Ok(None)
}

// ============================================================================
// Clipboard Sync (X11/Wayland as owner_user + in-memory headless fallback)
// ============================================================================

fn fallback_clipboard() -> &'static Mutex<String> {
    static CB: OnceLock<Mutex<String>> = OnceLock::new();
    CB.get_or_init(|| Mutex::new(String::new()))
}

pub fn clipboard_hash(text: &str) -> String {
    let mut h = Sha256::new();
    h.update(text.as_bytes());
    hex::encode(h.finalize())
}

#[cfg(target_os = "linux")]
pub fn clipboard_get(owner_user: Option<&str>) -> String {
    let u = owner_user.filter(|s| !s.is_empty() && *s != "root");
    let script = if let Some(user) = u {
        format!(
            "UID_NUM=$(id -u {user} 2>/dev/null || echo 1000); \
             XAUTH=/run/user/$UID_NUM/gdm/Xauthority; [ -f \"$XAUTH\" ] || XAUTH=/home/{user}/.Xauthority; \
             if command -v xclip >/dev/null 2>&1; then \
               sudo -u {user} DISPLAY=:0 XAUTHORITY=\"$XAUTH\" xclip -o -selection clipboard 2>/dev/null; \
             elif command -v xsel >/dev/null 2>&1; then \
               sudo -u {user} DISPLAY=:0 XAUTHORITY=\"$XAUTH\" xsel -ob 2>/dev/null; \
             elif command -v wl-paste >/dev/null 2>&1; then \
               sudo -u {user} XDG_RUNTIME_DIR=/run/user/$UID_NUM wl-paste --no-newline 2>/dev/null; \
             else exit 1; fi"
        )
    } else {
        "if command -v xclip >/dev/null 2>&1; then DISPLAY=${DISPLAY:-:0} xclip -o -selection clipboard 2>/dev/null; \
         elif command -v xsel >/dev/null 2>&1; then DISPLAY=${DISPLAY:-:0} xsel -ob 2>/dev/null; \
         elif command -v wl-paste >/dev/null 2>&1; then wl-paste --no-newline 2>/dev/null; \
         else exit 1; fi"
            .to_string()
    };
    if let Ok(out) = std::process::Command::new("sh").args(["-c", &script]).output() {
        if out.status.success() {
            let txt = String::from_utf8_lossy(&out.stdout).into_owned();
            if !txt.is_empty() {
                if let Ok(mut g) = fallback_clipboard().lock() {
                    *g = txt.clone();
                }
                return txt;
            }
        }
    }
    fallback_clipboard().lock().map(|g| g.clone()).unwrap_or_default()
}

#[cfg(not(target_os = "linux"))]
pub fn clipboard_get(_owner_user: Option<&str>) -> String {
    fallback_clipboard().lock().map(|g| g.clone()).unwrap_or_default()
}

#[cfg(target_os = "linux")]
pub fn clipboard_set(owner_user: Option<&str>, text: &str) -> bool {
    if let Ok(mut g) = fallback_clipboard().lock() {
        *g = text.to_string();
    }
    let u = owner_user.filter(|s| !s.is_empty() && *s != "root");
    let script = if let Some(user) = u {
        format!(
            "UID_NUM=$(id -u {user} 2>/dev/null || echo 1000); \
             XAUTH=/run/user/$UID_NUM/gdm/Xauthority; [ -f \"$XAUTH\" ] || XAUTH=/home/{user}/.Xauthority; \
             if command -v xclip >/dev/null 2>&1; then \
               sudo -u {user} DISPLAY=:0 XAUTHORITY=\"$XAUTH\" xclip -i -selection clipboard >/dev/null 2>&1; \
             elif command -v xsel >/dev/null 2>&1; then \
               sudo -u {user} DISPLAY=:0 XAUTHORITY=\"$XAUTH\" xsel -ib >/dev/null 2>&1; \
             elif command -v wl-copy >/dev/null 2>&1; then \
               sudo -u {user} XDG_RUNTIME_DIR=/run/user/$UID_NUM wl-copy >/dev/null 2>&1; \
             else exit 0; fi"
        )
    } else {
        "if command -v xclip >/dev/null 2>&1; then DISPLAY=${DISPLAY:-:0} xclip -i -selection clipboard >/dev/null 2>&1; \
         elif command -v xsel >/dev/null 2>&1; then DISPLAY=${DISPLAY:-:0} xsel -ib >/dev/null 2>&1; \
         elif command -v wl-copy >/dev/null 2>&1; then wl-copy >/dev/null 2>&1; \
         else exit 0; fi"
            .to_string()
    };
    if let Ok(mut child) = std::process::Command::new("sh")
        .args(["-c", &script])
        .stdin(std::process::Stdio::piped())
        .stdout(std::process::Stdio::null())
        .stderr(std::process::Stdio::null())
        .spawn()
    {
        if let Some(mut stdin) = child.stdin.take() {
            let _ = stdin.write_all(text.as_bytes());
        }
        let _ = child.wait();
    }
    true
}

#[cfg(not(target_os = "linux"))]
pub fn clipboard_set(_owner_user: Option<&str>, text: &str) -> bool {
    if let Ok(mut g) = fallback_clipboard().lock() {
        *g = text.to_string();
    }
    true
}

// ============================================================================
// Zero-SSH Persistent OS PTY Manager (Unix openpty + owner_user privilege drop)
// ============================================================================

#[derive(Debug, Clone, Serialize)]
pub struct PtySessionInfo {
    pub session_id: String,
    pub title: String,
    pub cols: u16,
    pub rows: u16,
    pub alive: bool,
    pub exit_code: Option<i32>,
    pub cursor: u64,
    pub created_at: u64,
}

#[derive(Debug, Clone, Serialize)]
pub struct PtyOpenResult {
    pub session_id: String,
    pub title: String,
    pub cols: u16,
    pub rows: u16,
    pub alive: bool,
    pub base_offset: u64,
    pub cursor: u64,
    pub data_b64: String,
}

#[derive(Debug, Clone, Serialize)]
pub struct PtyPollResult {
    pub session_id: String,
    pub cursor: u64,
    pub data_b64: String,
    pub alive: bool,
    pub exit_code: Option<i32>,
}

struct RingBuffer {
    buf: VecDeque<u8>,
    base_offset: u64,
}

impl RingBuffer {
    fn new() -> Self {
        Self {
            buf: VecDeque::with_capacity(16 * 1024),
            base_offset: 0,
        }
    }

    fn cursor(&self) -> u64 {
        self.base_offset + self.buf.len() as u64
    }

    fn push(&mut self, data: &[u8]) {
        if data.is_empty() {
            return;
        }
        if data.len() >= MAX_SCROLLBACK_BYTES {
            let skip = data.len() - MAX_SCROLLBACK_BYTES;
            self.base_offset = self
                .base_offset
                .saturating_add(self.buf.len() as u64)
                .saturating_add(skip as u64);
            self.buf.clear();
            self.buf.extend(&data[skip..]);
            return;
        }
        let total = self.buf.len() + data.len();
        if total > MAX_SCROLLBACK_BYTES {
            let drop_n = total - MAX_SCROLLBACK_BYTES;
            self.buf.drain(..drop_n);
            self.base_offset = self.base_offset.saturating_add(drop_n as u64);
        }
        self.buf.extend(data);
    }

    fn read_from(&self, cursor: u64) -> (u64, Vec<u8>) {
        let cur = self.cursor();
        if cursor >= cur {
            return (cur, Vec::new());
        }
        if cursor <= self.base_offset {
            let out: Vec<u8> = self.buf.iter().copied().collect();
            return (cur, out);
        }
        let start = (cursor - self.base_offset) as usize;
        let out: Vec<u8> = self.buf.iter().skip(start).copied().collect();
        (cur, out)
    }

    fn snapshot_all(&self) -> (u64, u64, Vec<u8>) {
        let out: Vec<u8> = self.buf.iter().copied().collect();
        (self.base_offset, self.cursor(), out)
    }
}

#[cfg(unix)]
struct PtySession {
    session_id: String,
    title: String,
    cols: AtomicU16,
    rows: AtomicU16,
    created_at: u64,
    alive: AtomicBool,
    exit_code: Mutex<Option<i32>>,
    exited_at: Mutex<Option<Instant>>,
    ring: Mutex<RingBuffer>,
    notify: Notify,
    master_fd: Mutex<Option<libc::c_int>>,
    child_pid: libc::pid_t,
}

#[cfg(unix)]
impl PtySession {
    fn write_input(&self, data: &[u8]) -> Result<usize> {
        if !self.alive.load(Ordering::SeqCst) {
            bail!("PTY session has exited");
        }
        let guard = self.master_fd.lock().unwrap();
        let Some(fd) = *guard else {
            bail!("PTY master fd closed");
        };
        let mut total = 0usize;
        while total < data.len() {
            let n = unsafe {
                libc::write(
                    fd,
                    data[total..].as_ptr() as *const libc::c_void,
                    data.len() - total,
                )
            };
            if n < 0 {
                let err = std::io::Error::last_os_error();
                if err.kind() == std::io::ErrorKind::Interrupted {
                    continue;
                }
                return Err(anyhow!("PTY write failed: {err}"));
            }
            if n == 0 {
                break;
            }
            total += n as usize;
        }
        Ok(total)
    }

    fn resize(&self, cols: u16, rows: u16) -> Result<(u16, u16)> {
        let c = cols.clamp(20, 500);
        let r = rows.clamp(5, 200);
        self.cols.store(c, Ordering::SeqCst);
        self.rows.store(r, Ordering::SeqCst);
        let guard = self.master_fd.lock().unwrap();
        if let Some(fd) = *guard {
            let ws = libc::winsize {
                ws_row: r,
                ws_col: c,
                ws_xpixel: 0,
                ws_ypixel: 0,
            };
            unsafe {
                let _ = libc::ioctl(fd, libc::TIOCSWINSZ, &ws);
            }
        }
        Ok((c, r))
    }

    fn terminate(&self) {
        self.alive.store(false, Ordering::SeqCst);
        if self.child_pid > 0 {
            unsafe {
                let _ = libc::kill(-self.child_pid, libc::SIGHUP);
                let _ = libc::kill(self.child_pid, libc::SIGTERM);
            }
        }
        if let Some(fd) = self.master_fd.lock().unwrap().take() {
            unsafe {
                let _ = libc::close(fd);
            }
        }
        self.notify.notify_waiters();
    }

    fn info(&self) -> PtySessionInfo {
        let cursor = self.ring.lock().unwrap().cursor();
        let exit_code = *self.exit_code.lock().unwrap();
        PtySessionInfo {
            session_id: self.session_id.clone(),
            title: self.title.clone(),
            cols: self.cols.load(Ordering::SeqCst),
            rows: self.rows.load(Ordering::SeqCst),
            alive: self.alive.load(Ordering::SeqCst),
            exit_code,
            cursor,
            created_at: self.created_at,
        }
    }
}

#[cfg(unix)]
impl Drop for PtySession {
    fn drop(&mut self) {
        self.terminate();
    }
}

fn sanitize_session_id(raw: Option<&str>) -> Option<String> {
    let s = raw?.trim();
    if s.is_empty() || s.len() > 64 {
        return None;
    }
    if s.bytes()
        .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_' || b == b'.')
    {
        Some(s.to_string())
    } else {
        None
    }
}

fn generate_session_id() -> String {
    let mut bytes = [0u8; 6];
    rand::rngs::OsRng.fill_bytes(&mut bytes);
    format!("pty-{}", hex::encode(bytes))
}

#[cfg(unix)]
pub struct HeadlessPtyManager {
    sessions: Mutex<HashMap<String, Arc<PtySession>>>,
}

#[cfg(unix)]
impl HeadlessPtyManager {
    pub fn new() -> Self {
        Self {
            sessions: Mutex::new(HashMap::new()),
        }
    }

    fn prune_locked(&self, map: &mut HashMap<String, Arc<PtySession>>) {
        let now = Instant::now();
        map.retain(|_, s| {
            if s.alive.load(Ordering::SeqCst) {
                return true;
            }
            match *s.exited_at.lock().unwrap() {
                Some(ts) => now.duration_since(ts) < EXITED_SESSION_TTL,
                None => true,
            }
        });
    }

    pub fn list_sessions(&self) -> Vec<PtySessionInfo> {
        let mut map = self.sessions.lock().unwrap();
        self.prune_locked(&mut map);
        let mut list: Vec<PtySessionInfo> = map.values().map(|s| s.info()).collect();
        list.sort_by_key(|s| s.created_at);
        list
    }

    pub fn open_or_attach(
        &self,
        owner_user: Option<&str>,
        session_id: Option<&str>,
        cols: Option<u16>,
        rows: Option<u16>,
        cwd: Option<&str>,
    ) -> Result<PtyOpenResult> {
        let c = cols.unwrap_or(80).clamp(20, 500);
        let r = rows.unwrap_or(24).clamp(5, 200);

        if let Some(req_id) = sanitize_session_id(session_id) {
            let existing = {
                let mut map = self.sessions.lock().unwrap();
                self.prune_locked(&mut map);
                map.get(&req_id).cloned()
            };
            if let Some(sess) = existing {
                if cols.is_some() || rows.is_some() {
                    let _ = sess.resize(c, r);
                }
                let (base_offset, cursor, data) = sess.ring.lock().unwrap().snapshot_all();
                return Ok(PtyOpenResult {
                    session_id: sess.session_id.clone(),
                    title: sess.title.clone(),
                    cols: sess.cols.load(Ordering::SeqCst),
                    rows: sess.rows.load(Ordering::SeqCst),
                    alive: sess.alive.load(Ordering::SeqCst),
                    base_offset,
                    cursor,
                    data_b64: base64::engine::general_purpose::STANDARD.encode(data),
                });
            }
        }

        let sid = sanitize_session_id(session_id).unwrap_or_else(generate_session_id);
        {
            let mut map = self.sessions.lock().unwrap();
            self.prune_locked(&mut map);
            if map.len() >= MAX_PTY_SESSIONS {
                bail!("已达到最大终端会话数量上限 ({MAX_PTY_SESSIONS})");
            }
        }

        let owner_info = lookup_unix_owner(owner_user);
        let shell_path = owner_info
            .as_ref()
            .map(|i| i.shell.clone())
            .filter(|s| Path::new(s).exists())
            .or_else(|| {
                ["/bin/bash", "/usr/bin/bash", "/bin/zsh", "/bin/sh"]
                    .iter()
                    .find(|p| Path::new(p).exists())
                    .map(|s| s.to_string())
            })
            .unwrap_or_else(|| "/bin/sh".to_string());

        let work_dir = match cwd.map(str::trim).filter(|s| !s.is_empty()) {
            Some(raw) => {
                let p = expand_owner_path(owner_user, raw);
                if p.is_dir() {
                    p
                } else {
                    owner_home_dir(owner_user)
                }
            }
            None => owner_home_dir(owner_user),
        };

        let title = Path::new(&shell_path)
            .file_name()
            .and_then(|s| s.to_str())
            .unwrap_or("shell")
            .to_string();

        let (master_fd, child_pid) = spawn_unix_pty_for_owner(
            &shell_path,
            &work_dir,
            c,
            r,
            owner_info.as_ref(),
        )?;

        let created_at = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map(|d| d.as_secs())
            .unwrap_or(0);

        let sess = Arc::new(PtySession {
            session_id: sid.clone(),
            title: title.clone(),
            cols: AtomicU16::new(c),
            rows: AtomicU16::new(r),
            created_at,
            alive: AtomicBool::new(true),
            exit_code: Mutex::new(None),
            exited_at: Mutex::new(None),
            ring: Mutex::new(RingBuffer::new()),
            notify: Notify::new(),
            master_fd: Mutex::new(Some(master_fd)),
            child_pid,
        });

        // Reader thread drains PTY output into ring buffer and notifies poll waiters.
        let read_fd = unsafe { libc::dup(master_fd) };
        if read_fd < 0 {
            sess.terminate();
            bail!("dup(master_fd) failed");
        }
        let sess_reader = Arc::clone(&sess);
        std::thread::Builder::new()
            .name(format!("nd-hpty-{sid}"))
            .spawn(move || {
                let mut buf = [0u8; 8192];
                loop {
                    let n = unsafe {
                        libc::read(read_fd, buf.as_mut_ptr() as *mut libc::c_void, buf.len())
                    };
                    if n > 0 {
                        {
                            let mut ring = sess_reader.ring.lock().unwrap();
                            ring.push(&buf[..n as usize]);
                        }
                        sess_reader.notify.notify_waiters();
                    } else if n == 0 {
                        break;
                    } else {
                        let err = std::io::Error::last_os_error();
                        if err.kind() == std::io::ErrorKind::Interrupted {
                            continue;
                        }
                        break;
                    }
                }
                unsafe {
                    let _ = libc::close(read_fd);
                }
                let mut status: libc::c_int = 0;
                let mut code: Option<i32> = None;
                if sess_reader.child_pid > 0 {
                    let waited = unsafe { libc::waitpid(sess_reader.child_pid, &mut status, 0) };
                    if waited == sess_reader.child_pid {
                        if libc::WIFEXITED(status) {
                            code = Some(libc::WEXITSTATUS(status));
                        } else if libc::WIFSIGNALED(status) {
                            code = Some(128 + libc::WTERMSIG(status));
                        }
                    }
                }
                *sess_reader.exit_code.lock().unwrap() = code;
                *sess_reader.exited_at.lock().unwrap() = Some(Instant::now());
                sess_reader.alive.store(false, Ordering::SeqCst);
                if let Some(fd) = sess_reader.master_fd.lock().unwrap().take() {
                    unsafe {
                        let _ = libc::close(fd);
                    }
                }
                sess_reader.notify.notify_waiters();
            })
            .context("Failed to spawn PTY reader thread")?;

        {
            let mut map = self.sessions.lock().unwrap();
            map.insert(sid.clone(), Arc::clone(&sess));
        }

        // Briefly wait up to 120ms for initial shell prompt bytes so open_or_attach returns them immediately.
        let deadline = Instant::now() + Duration::from_millis(120);
        while Instant::now() < deadline {
            if sess.ring.lock().unwrap().cursor() > 0 || !sess.alive.load(Ordering::SeqCst) {
                break;
            }
            std::thread::sleep(Duration::from_millis(15));
        }

        let (base_offset, cursor, data) = sess.ring.lock().unwrap().snapshot_all();
        Ok(PtyOpenResult {
            session_id: sid,
            title,
            cols: c,
            rows: r,
            alive: sess.alive.load(Ordering::SeqCst),
            base_offset,
            cursor,
            data_b64: base64::engine::general_purpose::STANDARD.encode(data),
        })
    }

    pub fn write_input_b64(&self, session_id: &str, data_b64: &str) -> Result<usize> {
        let raw = base64::engine::general_purpose::STANDARD
            .decode(data_b64.trim())
            .context("Invalid base64 PTY input")?;
        let sess = self
            .sessions
            .lock()
            .unwrap()
            .get(session_id)
            .cloned()
            .ok_or_else(|| anyhow!("PTY session not found: {session_id}"))?;
        sess.write_input(&raw)
    }

    pub async fn poll(&self, session_id: &str, cursor: u64, timeout_ms: u64) -> Result<PtyPollResult> {
        let sess = self
            .sessions
            .lock()
            .unwrap()
            .get(session_id)
            .cloned()
            .ok_or_else(|| anyhow!("PTY session not found: {session_id}"))?;

        let read_now = || {
            let (cur, bytes) = sess.ring.lock().unwrap().read_from(cursor);
            let alive = sess.alive.load(Ordering::SeqCst);
            let exit_code = *sess.exit_code.lock().unwrap();
            (cur, bytes, alive, exit_code)
        };

        let (cur, bytes, alive, exit_code) = read_now();
        if !bytes.is_empty() || !alive || timeout_ms == 0 {
            return Ok(PtyPollResult {
                session_id: sess.session_id.clone(),
                cursor: cur,
                data_b64: base64::engine::general_purpose::STANDARD.encode(bytes),
                alive,
                exit_code,
            });
        }

        let wait_ms = timeout_ms.min(5000);
        let notified = sess.notify.notified();
        let _ = tokio::time::timeout(Duration::from_millis(wait_ms), notified).await;

        let (cur2, bytes2, alive2, exit_code2) = read_now();
        Ok(PtyPollResult {
            session_id: sess.session_id.clone(),
            cursor: cur2,
            data_b64: base64::engine::general_purpose::STANDARD.encode(bytes2),
            alive: alive2,
            exit_code: exit_code2,
        })
    }

    pub fn resize(&self, session_id: &str, cols: u16, rows: u16) -> Result<(u16, u16)> {
        let sess = self
            .sessions
            .lock()
            .unwrap()
            .get(session_id)
            .cloned()
            .ok_or_else(|| anyhow!("PTY session not found: {session_id}"))?;
        sess.resize(cols, rows)
    }

    pub fn close(&self, session_id: &str) -> bool {
        let removed = self.sessions.lock().unwrap().remove(session_id);
        if let Some(sess) = removed {
            sess.terminate();
            true
        } else {
            false
        }
    }

    pub fn close_all(&self) {
        let all: Vec<Arc<PtySession>> = self.sessions.lock().unwrap().drain().map(|(_, v)| v).collect();
        for s in all {
            s.terminate();
        }
    }
}

#[cfg(unix)]
pub fn headless_pty_manager() -> &'static HeadlessPtyManager {
    static MGR: OnceLock<HeadlessPtyManager> = OnceLock::new();
    MGR.get_or_init(HeadlessPtyManager::new)
}

#[cfg(unix)]
fn spawn_unix_pty_for_owner(
    shell_path: &str,
    work_dir: &Path,
    cols: u16,
    rows: u16,
    owner: Option<&UnixOwnerInfo>,
) -> Result<(libc::c_int, libc::pid_t)> {
    use std::ffi::CString;

    let mut master: libc::c_int = -1;
    let mut slave: libc::c_int = -1;
    let ws = libc::winsize {
        ws_row: rows,
        ws_col: cols,
        ws_xpixel: 0,
        ws_ypixel: 0,
    };
    let rc = unsafe {
        libc::openpty(
            &mut master,
            &mut slave,
            std::ptr::null_mut(),
            std::ptr::null_mut(),
            &ws as *const libc::winsize as *mut libc::winsize,
        )
    };
    if rc != 0 || master < 0 || slave < 0 {
        bail!("openpty() failed: {}", std::io::Error::last_os_error());
    }

    unsafe {
        let _ = libc::fcntl(master, libc::F_SETFD, libc::FD_CLOEXEC);
    }

    let c_shell = CString::new(shell_path).context("Invalid shell path")?;
    let arg0_str = format!(
        "-{}",
        Path::new(shell_path)
            .file_name()
            .and_then(|s| s.to_str())
            .unwrap_or("bash")
    );
    let c_arg0 = CString::new(arg0_str).unwrap_or_else(|_| CString::new("-bash").unwrap());
    let c_cwd = CString::new(work_dir.to_string_lossy().as_bytes()).ok();

    let is_root = unsafe { libc::geteuid() == 0 };
    if is_root && owner.is_none() {
        bail!("Refusing to spawn remote PTY shell as root without a resolved non-root desktop user");
    }
    let drop_privs = is_root && owner.is_some();
    let c_user = owner.and_then(|o| CString::new(o.username.as_str()).ok());
    let c_home = owner.and_then(|o| CString::new(o.home.to_string_lossy().as_bytes()).ok());
    let target_uid = owner.map(|o| o.uid).unwrap_or(0);
    let target_gid = owner.map(|o| o.gid).unwrap_or(0);

    let c_term = CString::new("TERM=xterm-256color").unwrap();
    let c_colorterm = CString::new("COLORTERM=truecolor").unwrap();
    let c_lang = CString::new("LANG=C.UTF-8").unwrap();
    let c_shell_env = CString::new(format!("SHELL={shell_path}")).ok();
    let c_path = CString::new("PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin").unwrap();
    let c_home_env = owner.and_then(|o| CString::new(format!("HOME={}", o.home.display())).ok());
    let c_user_env = owner.and_then(|o| CString::new(format!("USER={}", o.username)).ok());
    let c_logname_env = owner.and_then(|o| CString::new(format!("LOGNAME={}", o.username)).ok());

    let pid = unsafe { libc::fork() };
    if pid < 0 {
        unsafe {
            let _ = libc::close(master);
            let _ = libc::close(slave);
        }
        bail!("fork() failed: {}", std::io::Error::last_os_error());
    }

    if pid == 0 {
        unsafe {
            let _ = libc::close(master);
            let _ = libc::setsid();
            let _ = libc::ioctl(slave, libc::TIOCSCTTY as _, 0);
            let _ = libc::dup2(slave, 0);
            let _ = libc::dup2(slave, 1);
            let _ = libc::dup2(slave, 2);
            if slave > 2 {
                let _ = libc::close(slave);
            }
            if drop_privs {
                if let Some(ref cu) = c_user {
                    if libc::initgroups(cu.as_ptr(), target_gid as _) != 0 {
                        libc::_exit(126);
                    }
                }
                if libc::setgid(target_gid) != 0 || libc::setuid(target_uid) != 0 || libc::geteuid() == 0 {
                    libc::_exit(126);
                }
            }
            if let Some(ref cd) = c_cwd {
                if libc::chdir(cd.as_ptr()) != 0 {
                    if let Some(ref ch) = c_home {
                        let _ = libc::chdir(ch.as_ptr());
                    }
                }
            }
            let _ = libc::putenv(c_term.as_ptr() as *mut libc::c_char);
            let _ = libc::putenv(c_colorterm.as_ptr() as *mut libc::c_char);
            let _ = libc::putenv(c_lang.as_ptr() as *mut libc::c_char);
            let _ = libc::putenv(c_path.as_ptr() as *mut libc::c_char);
            if let Some(ref e) = c_shell_env {
                let _ = libc::putenv(e.as_ptr() as *mut libc::c_char);
            }
            if let Some(ref e) = c_home_env {
                let _ = libc::putenv(e.as_ptr() as *mut libc::c_char);
            }
            if let Some(ref e) = c_user_env {
                let _ = libc::putenv(e.as_ptr() as *mut libc::c_char);
            }
            if let Some(ref e) = c_logname_env {
                let _ = libc::putenv(e.as_ptr() as *mut libc::c_char);
            }
            let argv = [c_arg0.as_ptr(), std::ptr::null()];
            libc::execv(c_shell.as_ptr(), argv.as_ptr());
            libc::_exit(127);
        }
    }

    unsafe {
        let _ = libc::close(slave);
    }
    Ok((master, pid))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn query_map_parses_and_decodes_params() {
        let (path, q) = parse_query_map("/peer/v1/upload?dir=%7E%2FDesktop&name=my%20file+1.txt&conflict=rename");
        assert_eq!(path, "/peer/v1/upload");
        assert_eq!(q.get("dir").map(String::as_str), Some("~/Desktop"));
        assert_eq!(q.get("name").map(String::as_str), Some("my file 1.txt"));
        assert_eq!(q.get("conflict").map(String::as_str), Some("rename"));
    }

    #[test]
    fn protected_security_paths_are_blocked() {
        assert!(is_protected_security_path(Path::new("/home/u/.config/nodedeck/account.json")));
        assert!(is_protected_security_path(Path::new("/home/u/.ssh/id_ed25519")));
        assert!(!is_protected_security_path(Path::new("/home/u/.ssh/id_ed25519.pub")));
        assert!(!is_protected_security_path(Path::new("/home/u/notes.txt")));
    }

    #[test]
    fn non_colliding_name_appends_counter() {
        let mut ex = HashSet::new();
        ex.insert("report.pdf".to_string());
        ex.insert("report (1).pdf".to_string());
        assert_eq!(make_non_colliding_name("report.pdf", &ex), "report (2).pdf");
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn headless_pty_open_input_poll_resize_close_works() {
        let mgr = HeadlessPtyManager::new();
        let opened = mgr
            .open_or_attach(None, None, Some(100), Some(30), None)
            .expect("open pty");
        assert!(opened.alive);
        assert_eq!(opened.cols, 100);
        assert_eq!(opened.rows, 30);

        let marker = "ND_HEADLESS_PTY_OK_991";
        let cmd = base64::engine::general_purpose::STANDARD.encode(format!("echo {marker}\n"));
        let w = mgr.write_input_b64(&opened.session_id, &cmd).expect("write input");
        assert!(w > 0);

        let (c, r) = mgr.resize(&opened.session_id, 132, 42).expect("resize");
        assert_eq!((c, r), (132, 42));

        let mut cursor = opened.cursor;
        let mut collected = String::new();
        let deadline = Instant::now() + Duration::from_secs(4);
        while Instant::now() < deadline {
            let p = mgr.poll(&opened.session_id, cursor, 300).await.expect("poll");
            cursor = p.cursor;
            if !p.data_b64.is_empty() {
                let raw = base64::engine::general_purpose::STANDARD.decode(&p.data_b64).unwrap();
                collected.push_str(&String::from_utf8_lossy(&raw));
                if collected.contains(marker) {
                    break;
                }
            }
        }
        assert!(collected.contains(marker), "PTY output did not contain marker: {collected:?}");
        assert!(mgr.close(&opened.session_id));
        assert!(mgr.list_sessions().is_empty());
    }
}
