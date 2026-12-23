//! Zero-SSH Persistent OS PTY Terminal Manager (`pty_terminal.rs`)
//!
//! Provides real OS interactive shells (Unix `libc::openpty` with `setsid` + `TIOCSCTTY` +
//! `TIOCSWINSZ`, Windows `powershell.exe` with `CREATE_NO_WINDOW` + UTF-8 pipes) backed by a
//! 256 KB append-only scrollback ring buffer and `tokio::sync::Notify` waiters so clients can
//! disconnect and reconnect seamlessly without losing terminal output.

use anyhow::{anyhow, bail, Result};
use base64::Engine as _;
use rand::RngCore;
use serde::{Deserialize, Serialize};
use std::collections::{HashMap, VecDeque};
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, AtomicU16, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

pub const MAX_PTY_SESSIONS: usize = 16;
pub const MAX_SCROLLBACK_BYTES: usize = 256 * 1024;
pub const EXITED_SESSION_TTL: Duration = Duration::from_secs(600);
pub const DEFAULT_POLL_TIMEOUT_MS: u64 = 1500;

#[derive(Debug, Clone, Serialize, Deserialize)]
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

#[derive(Debug, Clone, Serialize, Deserialize)]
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

#[derive(Debug, Clone, Serialize, Deserialize)]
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

fn expand_cwd(cwd: Option<&str>) -> Option<PathBuf> {
    let raw = cwd.map(str::trim).unwrap_or("");
    if raw.is_empty() || raw == "~" {
        return dirs::home_dir().filter(|p| p.is_dir());
    }
    if let Some(rest) = raw.strip_prefix("~/").or_else(|| raw.strip_prefix("~\\")) {
        if let Some(home) = dirs::home_dir() {
            let joined = home.join(rest);
            if joined.is_dir() {
                return Some(joined);
            }
        }
    }
    let p = PathBuf::from(raw);
    if p.is_dir() {
        Some(p)
    } else {
        dirs::home_dir().filter(|h| h.is_dir())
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

fn clamp_dims(cols: Option<u16>, rows: Option<u16>) -> (u16, u16) {
    let c = cols.unwrap_or(80).clamp(20, 500);
    let r = rows.unwrap_or(24).clamp(5, 200);
    (c, r)
}

fn now_epoch_secs() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0)
}

#[cfg(unix)]
struct PlatformPty {
    master_fd: Arc<std::os::fd::OwnedFd>,
    child_pid: libc::pid_t,
    write_lock: Mutex<()>,
}

#[cfg(target_os = "windows")]
struct PlatformPty {
    stdin: Mutex<Option<std::process::ChildStdin>>,
    child_pid: u32,
}

pub struct PtySession {
    pub session_id: String,
    pub title: String,
    pub created_at: u64,
    cols: AtomicU16,
    rows: AtomicU16,
    alive: Arc<AtomicBool>,
    exit_code: Arc<Mutex<Option<i32>>>,
    exited_at: Arc<Mutex<Option<Instant>>>,
    ring: Arc<Mutex<RingBuffer>>,
    notify: Arc<tokio::sync::Notify>,
    platform: PlatformPty,
}

impl PtySession {
    #[cfg(unix)]
    fn spawn(session_id: String, cols: u16, rows: u16, cwd: Option<&str>) -> Result<Arc<Self>> {
        use std::os::fd::{AsRawFd, FromRawFd, OwnedFd};
        use std::os::unix::process::CommandExt;

        let shell_path = std::env::var("SHELL")
            .ok()
            .filter(|s| !s.trim().is_empty() && std::path::Path::new(s.trim()).is_file())
            .unwrap_or_else(|| {
                #[cfg(target_os = "macos")]
                {
                    "/bin/zsh".to_string()
                }
                #[cfg(not(target_os = "macos"))]
                {
                    if std::path::Path::new("/bin/bash").is_file() {
                        "/bin/bash".to_string()
                    } else {
                        "/bin/sh".to_string()
                    }
                }
            });

        let title = std::path::Path::new(&shell_path)
            .file_name()
            .and_then(|s| s.to_str())
            .unwrap_or("shell")
            .to_string();

        let mut master_raw: libc::c_int = -1;
        let mut slave_raw: libc::c_int = -1;
        let ws = libc::winsize {
            ws_row: rows,
            ws_col: cols,
            ws_xpixel: 0,
            ws_ypixel: 0,
        };
        let rc = unsafe {
            libc::openpty(
                &mut master_raw,
                &mut slave_raw,
                std::ptr::null_mut(),
                std::ptr::null_mut(),
                &ws as *const libc::winsize as *mut libc::winsize,
            )
        };
        if rc != 0 || master_raw < 0 || slave_raw < 0 {
            bail!(
                "openpty failed: {}",
                std::io::Error::last_os_error()
            );
        }

        // Prevent FD leaks across unrelated child spawns.
        unsafe {
            libc::fcntl(master_raw, libc::F_SETFD, libc::FD_CLOEXEC);
            libc::fcntl(slave_raw, libc::F_SETFD, libc::FD_CLOEXEC);
        }
        let master_fd = Arc::new(unsafe { OwnedFd::from_raw_fd(master_raw) });
        let slave_fd = unsafe { OwnedFd::from_raw_fd(slave_raw) };
        let slave_raw_for_child = slave_fd.as_raw_fd();
        let master_raw_for_child = master_fd.as_raw_fd();

        let mut cmd = std::process::Command::new(&shell_path);
        cmd.env("TERM", "xterm-256color");
        cmd.env("COLORTERM", "truecolor");
        if let Some(dir) = expand_cwd(cwd) {
            cmd.current_dir(dir);
        }

        // Safety: only async-signal-safe libc calls inside pre_exec.
        unsafe {
            cmd.pre_exec(move || {
                if libc::setsid() == -1 {
                    return Err(std::io::Error::last_os_error());
                }
                if libc::ioctl(slave_raw_for_child, libc::TIOCSCTTY as _, 0) == -1 {
                    return Err(std::io::Error::last_os_error());
                }
                if libc::dup2(slave_raw_for_child, libc::STDIN_FILENO) == -1 {
                    return Err(std::io::Error::last_os_error());
                }
                if libc::dup2(slave_raw_for_child, libc::STDOUT_FILENO) == -1 {
                    return Err(std::io::Error::last_os_error());
                }
                if libc::dup2(slave_raw_for_child, libc::STDERR_FILENO) == -1 {
                    return Err(std::io::Error::last_os_error());
                }
                if slave_raw_for_child > 2 {
                    libc::close(slave_raw_for_child);
                }
                if master_raw_for_child > 2 {
                    libc::close(master_raw_for_child);
                }
                Ok(())
            });
        }

        let mut child = match cmd.spawn() {
            Ok(c) => c,
            Err(e) => {
                drop(slave_fd);
                drop(master_fd);
                return Err(anyhow!("Failed to spawn shell '{shell_path}': {e}"));
            }
        };
        // Parent MUST close slave FD immediately so master sees EOF when child exits.
        drop(slave_fd);

        let child_pid = child.id() as libc::pid_t;
        let alive = Arc::new(AtomicBool::new(true));
        let exit_code = Arc::new(Mutex::new(None));
        let exited_at = Arc::new(Mutex::new(None));
        let ring = Arc::new(Mutex::new(RingBuffer::new()));
        let notify = Arc::new(tokio::sync::Notify::new());

        let reader_fd = Arc::clone(&master_fd);
        let reader_ring = Arc::clone(&ring);
        let reader_notify = Arc::clone(&notify);
        let reader_alive = Arc::clone(&alive);
        let reader_exit = Arc::clone(&exit_code);
        let reader_exited_at = Arc::clone(&exited_at);
        let reader_sid = session_id.clone();

        let _ = std::thread::Builder::new()
            .name(format!("nd-pty-rd-{reader_sid}"))
            .spawn(move || {
                let mut buf = [0u8; 4096];
                let fd = reader_fd.as_raw_fd();
                loop {
                    let n = unsafe { libc::read(fd, buf.as_mut_ptr() as *mut libc::c_void, buf.len()) };
                    if n > 0 {
                        if let Ok(mut g) = reader_ring.lock() {
                            g.push(&buf[..n as usize]);
                        }
                        reader_notify.notify_waiters();
                    } else if n == 0 {
                        break;
                    } else {
                        let err = std::io::Error::last_os_error();
                        if err.raw_os_error() == Some(libc::EINTR) {
                            continue;
                        }
                        // On Linux, slave close yields EIO on master FD; treat as clean EOF.
                        break;
                    }
                }
                let code = child
                    .wait()
                    .ok()
                    .and_then(|st| st.code())
                    .or(Some(-1));
                if let Ok(mut ec) = reader_exit.lock() {
                    *ec = code;
                }
                if let Ok(mut ea) = reader_exited_at.lock() {
                    *ea = Some(Instant::now());
                }
                reader_alive.store(false, Ordering::SeqCst);
                reader_notify.notify_waiters();
                drop(reader_fd);
            });

        Ok(Arc::new(Self {
            session_id,
            title,
            created_at: now_epoch_secs(),
            cols: AtomicU16::new(cols),
            rows: AtomicU16::new(rows),
            alive,
            exit_code,
            exited_at,
            ring,
            notify,
            platform: PlatformPty {
                master_fd,
                child_pid,
                write_lock: Mutex::new(()),
            },
        }))
    }

    #[cfg(target_os = "windows")]
    fn spawn(session_id: String, cols: u16, rows: u16, cwd: Option<&str>) -> Result<Arc<Self>> {
        use std::io::{Read, Write};
        use std::os::windows::process::CommandExt;
        use std::process::Stdio;

        const CREATE_NO_WINDOW: u32 = 0x0800_0000;

        let mut cmd = std::process::Command::new("powershell.exe");
        cmd.args(["-NoLogo", "-NoExit", "-Command", "-"]);
        cmd.creation_flags(CREATE_NO_WINDOW);
        cmd.stdin(Stdio::piped());
        cmd.stdout(Stdio::piped());
        cmd.stderr(Stdio::piped());
        if let Some(dir) = expand_cwd(cwd) {
            cmd.current_dir(dir);
        }

        let mut child = cmd
            .spawn()
            .map_err(|e| anyhow!("Failed to spawn powershell.exe: {e}"))?;
        let child_pid = child.id();
        let mut stdin = child
            .stdin
            .take()
            .ok_or_else(|| anyhow!("Failed to capture PowerShell stdin"))?;
        let stdout = child
            .stdout
            .take()
            .ok_or_else(|| anyhow!("Failed to capture PowerShell stdout"))?;
        let stderr = child
            .stderr
            .take()
            .ok_or_else(|| anyhow!("Failed to capture PowerShell stderr"))?;

        // Configure UTF-8 input/output encoding cleanly without WinSDK ConPTY header requirements.
        let _ = stdin.write_all(
            b"[Console]::InputEncoding = [Text.UTF8Encoding]::new($false); [Console]::OutputEncoding = [Text.UTF8Encoding]::new($false); $OutputEncoding = [Console]::OutputEncoding\r\n",
        );
        let _ = stdin.flush();

        let alive = Arc::new(AtomicBool::new(true));
        let exit_code = Arc::new(Mutex::new(None));
        let exited_at = Arc::new(Mutex::new(None));
        let ring = Arc::new(Mutex::new(RingBuffer::new()));
        let notify = Arc::new(tokio::sync::Notify::new());

        let out_ring = Arc::clone(&ring);
        let out_notify = Arc::clone(&notify);
        let _ = std::thread::Builder::new()
            .name(format!("nd-pty-out-{session_id}"))
            .spawn(move || {
                let mut rdr = stdout;
                let mut buf = [0u8; 4096];
                loop {
                    match rdr.read(&mut buf) {
                        Ok(0) | Err(_) => break,
                        Ok(n) => {
                            if let Ok(mut g) = out_ring.lock() {
                                g.push(&buf[..n]);
                            }
                            out_notify.notify_waiters();
                        }
                    }
                }
            });

        let err_ring = Arc::clone(&ring);
        let err_notify = Arc::clone(&notify);
        let _ = std::thread::Builder::new()
            .name(format!("nd-pty-err-{session_id}"))
            .spawn(move || {
                let mut rdr = stderr;
                let mut buf = [0u8; 4096];
                loop {
                    match rdr.read(&mut buf) {
                        Ok(0) | Err(_) => break,
                        Ok(n) => {
                            if let Ok(mut g) = err_ring.lock() {
                                g.push(&buf[..n]);
                            }
                            err_notify.notify_waiters();
                        }
                    }
                }
            });

        let wait_alive = Arc::clone(&alive);
        let wait_exit = Arc::clone(&exit_code);
        let wait_exited_at = Arc::clone(&exited_at);
        let wait_notify = Arc::clone(&notify);
        let _ = std::thread::Builder::new()
            .name(format!("nd-pty-wait-{session_id}"))
            .spawn(move || {
                let code = child
                    .wait()
                    .ok()
                    .and_then(|st| st.code())
                    .or(Some(-1));
                if let Ok(mut ec) = wait_exit.lock() {
                    *ec = code;
                }
                if let Ok(mut ea) = wait_exited_at.lock() {
                    *ea = Some(Instant::now());
                }
                wait_alive.store(false, Ordering::SeqCst);
                wait_notify.notify_waiters();
            });

        Ok(Arc::new(Self {
            session_id,
            title: "powershell".to_string(),
            created_at: now_epoch_secs(),
            cols: AtomicU16::new(cols),
            rows: AtomicU16::new(rows),
            alive,
            exit_code,
            exited_at,
            ring,
            notify,
            platform: PlatformPty {
                stdin: Mutex::new(Some(stdin)),
                child_pid,
            },
        }))
    }

    pub fn info(&self) -> PtySessionInfo {
        let cursor = self.ring.lock().map(|g| g.cursor()).unwrap_or(0);
        PtySessionInfo {
            session_id: self.session_id.clone(),
            title: self.title.clone(),
            cols: self.cols.load(Ordering::Relaxed),
            rows: self.rows.load(Ordering::Relaxed),
            alive: self.alive.load(Ordering::SeqCst),
            exit_code: self.exit_code.lock().ok().and_then(|g| *g),
            cursor,
            created_at: self.created_at,
        }
    }

    pub fn snapshot_open(&self) -> PtyOpenResult {
        let (base_offset, cursor, bytes) = self
            .ring
            .lock()
            .map(|g| g.snapshot_all())
            .unwrap_or_else(|_| (0, 0, Vec::new()));
        PtyOpenResult {
            session_id: self.session_id.clone(),
            title: self.title.clone(),
            cols: self.cols.load(Ordering::Relaxed),
            rows: self.rows.load(Ordering::Relaxed),
            alive: self.alive.load(Ordering::SeqCst),
            base_offset,
            cursor,
            data_b64: base64::engine::general_purpose::STANDARD.encode(bytes),
        }
    }

    pub fn write_input(&self, data: &[u8]) -> Result<usize> {
        if !self.alive.load(Ordering::SeqCst) {
            bail!("PTY session has exited");
        }
        if data.is_empty() {
            return Ok(0);
        }
        #[cfg(unix)]
        {
            use std::os::fd::AsRawFd;
            let _guard = self.platform.write_lock.lock().unwrap();
            let fd = self.platform.master_fd.as_raw_fd();
            let mut offset = 0usize;
            while offset < data.len() {
                let n = unsafe {
                    libc::write(
                        fd,
                        data[offset..].as_ptr() as *const libc::c_void,
                        data.len() - offset,
                    )
                };
                if n > 0 {
                    offset += n as usize;
                } else if n == 0 {
                    break;
                } else {
                    let err = std::io::Error::last_os_error();
                    if err.raw_os_error() == Some(libc::EINTR) {
                        continue;
                    }
                    bail!("PTY write failed: {err}");
                }
            }
            Ok(offset)
        }
        #[cfg(target_os = "windows")]
        {
            use std::io::Write;
            let mut guard = self.platform.stdin.lock().unwrap();
            let Some(ref mut stdin) = *guard else {
                bail!("PTY stdin closed");
            };
            // Normalize standalone CR to CRLF for piped PowerShell execution.
            let mut normalized = Vec::with_capacity(data.len() + 8);
            for i in 0..data.len() {
                if data[i] == b'\r' && data.get(i + 1) != Some(&b'\n') {
                    normalized.extend_from_slice(b"\r\n");
                } else {
                    normalized.push(data[i]);
                }
            }
            stdin.write_all(&normalized)?;
            stdin.flush()?;
            Ok(data.len())
        }
    }

    pub fn resize(&self, cols: u16, rows: u16) -> Result<(u16, u16)> {
        let (c, r) = clamp_dims(Some(cols), Some(rows));
        self.cols.store(c, Ordering::Relaxed);
        self.rows.store(r, Ordering::Relaxed);
        #[cfg(unix)]
        {
            use std::os::fd::AsRawFd;
            if self.alive.load(Ordering::SeqCst) {
                let ws = libc::winsize {
                    ws_row: r,
                    ws_col: c,
                    ws_xpixel: 0,
                    ws_ypixel: 0,
                };
                let rc = unsafe {
                    libc::ioctl(
                        self.platform.master_fd.as_raw_fd(),
                        libc::TIOCSWINSZ as _,
                        &ws,
                    )
                };
                if rc != 0 {
                    let err = std::io::Error::last_os_error();
                    if self.alive.load(Ordering::SeqCst) {
                        bail!("PTY resize failed: {err}");
                    }
                }
            }
        }
        Ok((c, r))
    }

    pub async fn poll(&self, cursor: u64, timeout_ms: u64) -> PtyPollResult {
        let wait_ms = timeout_ms.clamp(50, 5000);
        let notified = self.notify.notified();
        tokio::pin!(notified);
        notified.as_mut().enable();

        let (cur, data) = self
            .ring
            .lock()
            .map(|g| g.read_from(cursor))
            .unwrap_or_else(|_| (cursor, Vec::new()));

        if !data.is_empty() || !self.alive.load(Ordering::SeqCst) {
            return PtyPollResult {
                session_id: self.session_id.clone(),
                cursor: cur,
                data_b64: base64::engine::general_purpose::STANDARD.encode(data),
                alive: self.alive.load(Ordering::SeqCst),
                exit_code: self.exit_code.lock().ok().and_then(|g| *g),
            };
        }

        let _ = tokio::time::timeout(Duration::from_millis(wait_ms), notified).await;

        let (cur2, data2) = self
            .ring
            .lock()
            .map(|g| g.read_from(cursor))
            .unwrap_or_else(|_| (cursor, Vec::new()));

        PtyPollResult {
            session_id: self.session_id.clone(),
            cursor: cur2,
            data_b64: base64::engine::general_purpose::STANDARD.encode(data2),
            alive: self.alive.load(Ordering::SeqCst),
            exit_code: self.exit_code.lock().ok().and_then(|g| *g),
        }
    }

    pub fn kill(&self) {
        #[cfg(unix)]
        {
            let pid = self.platform.child_pid;
            if pid > 0 && self.alive.load(Ordering::SeqCst) {
                unsafe {
                    libc::kill(-pid, libc::SIGHUP);
                    libc::kill(pid, libc::SIGHUP);
                    libc::kill(-pid, libc::SIGTERM);
                    libc::kill(pid, libc::SIGTERM);
                }
                let deadline = Instant::now() + Duration::from_millis(120);
                while self.alive.load(Ordering::SeqCst) && Instant::now() < deadline {
                    std::thread::sleep(Duration::from_millis(15));
                }
                if self.alive.load(Ordering::SeqCst) {
                    unsafe {
                        libc::kill(-pid, libc::SIGKILL);
                        libc::kill(pid, libc::SIGKILL);
                    }
                }
            }
        }
        #[cfg(target_os = "windows")]
        {
            use std::os::windows::process::CommandExt;
            const CREATE_NO_WINDOW: u32 = 0x0800_0000;
            if let Ok(mut g) = self.platform.stdin.lock() {
                *g = None;
            }
            if self.alive.load(Ordering::SeqCst) {
                let _ = std::process::Command::new("taskkill")
                    .args(["/F", "/T", "/PID", &self.platform.child_pid.to_string()])
                    .creation_flags(CREATE_NO_WINDOW)
                    .output();
            }
        }
        self.notify.notify_waiters();
    }

    fn is_expired(&self) -> bool {
        if self.alive.load(Ordering::SeqCst) {
            return false;
        }
        self.exited_at
            .lock()
            .ok()
            .and_then(|g| *g)
            .map(|t| t.elapsed() >= EXITED_SESSION_TTL)
            .unwrap_or(false)
    }

    fn exited_since(&self) -> Option<Instant> {
        if self.alive.load(Ordering::SeqCst) {
            return None;
        }
        self.exited_at.lock().ok().and_then(|g| *g)
    }
}

pub struct PtyManager {
    sessions: Mutex<HashMap<String, Arc<PtySession>>>,
}

impl Default for PtyManager {
    fn default() -> Self {
        Self::new()
    }
}

impl PtyManager {
    pub fn new() -> Self {
        Self {
            sessions: Mutex::new(HashMap::new()),
        }
    }

    pub fn prune_expired(&self) {
        if let Ok(mut map) = self.sessions.lock() {
            map.retain(|_, s| !s.is_expired());
        }
    }

    pub fn list_sessions(&self) -> Vec<PtySessionInfo> {
        self.prune_expired();
        let mut list: Vec<PtySessionInfo> = self
            .sessions
            .lock()
            .map(|m| m.values().map(|s| s.info()).collect())
            .unwrap_or_default();
        list.sort_by_key(|s| s.created_at);
        list
    }

    pub fn open_or_attach(
        &self,
        session_id: Option<&str>,
        cols: Option<u16>,
        rows: Option<u16>,
        cwd: Option<&str>,
    ) -> Result<PtyOpenResult> {
        self.prune_expired();
        let requested_id = sanitize_session_id(session_id);

        if let Some(ref sid) = requested_id {
            let existing = self
                .sessions
                .lock()
                .ok()
                .and_then(|m| m.get(sid).cloned());
            if let Some(sess) = existing {
                if cols.is_some() || rows.is_some() {
                    let c = cols.unwrap_or_else(|| sess.cols.load(Ordering::Relaxed));
                    let r = rows.unwrap_or_else(|| sess.rows.load(Ordering::Relaxed));
                    let _ = sess.resize(c, r);
                }
                return Ok(sess.snapshot_open());
            }
        }

        // Enforce concurrent session limit (evict oldest exited session if full).
        {
            let mut map = self.sessions.lock().unwrap();
            if map.len() >= MAX_PTY_SESSIONS {
                let oldest_exited = map
                    .iter()
                    .filter_map(|(k, s)| s.exited_since().map(|t| (k.clone(), t)))
                    .min_by_key(|(_, t)| *t)
                    .map(|(k, _)| k);
                if let Some(evict_key) = oldest_exited {
                    map.remove(&evict_key);
                } else {
                    bail!("Maximum {MAX_PTY_SESSIONS} concurrent PTY sessions reached");
                }
            }
        }

        let sid = requested_id.unwrap_or_else(generate_session_id);
        let (c, r) = clamp_dims(cols, rows);
        let sess = PtySession::spawn(sid.clone(), c, r, cwd)?;
        let snap = sess.snapshot_open();
        self.sessions.lock().unwrap().insert(sid, sess);
        Ok(snap)
    }

    pub fn write_input_b64(&self, session_id: &str, data_b64: &str) -> Result<usize> {
        let sess = self
            .sessions
            .lock()
            .unwrap()
            .get(session_id)
            .cloned()
            .ok_or_else(|| anyhow!("PTY session not found: {session_id}"))?;
        let bytes = base64::engine::general_purpose::STANDARD
            .decode(data_b64.trim())
            .map_err(|e| anyhow!("Invalid base64 input: {e}"))?;
        sess.write_input(&bytes)
    }

    pub async fn poll(
        &self,
        session_id: &str,
        cursor: u64,
        timeout_ms: u64,
    ) -> Result<PtyPollResult> {
        let sess = self
            .sessions
            .lock()
            .unwrap()
            .get(session_id)
            .cloned()
            .ok_or_else(|| anyhow!("PTY session not found: {session_id}"))?;
        Ok(sess.poll(cursor, timeout_ms).await)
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
            sess.kill();
            true
        } else {
            false
        }
    }

    pub fn close_all(&self) {
        let all: Vec<Arc<PtySession>> = {
            let mut map = self.sessions.lock().unwrap();
            map.drain().map(|(_, s)| s).collect()
        };
        for sess in all {
            sess.kill();
        }
    }
}

impl Drop for PtyManager {
    fn drop(&mut self) {
        self.close_all();
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn ring_buffer_tracks_base_offset_and_reads_slices() {
        let mut rb = RingBuffer::new();
        rb.push(b"hello ");
        rb.push(b"world");
        assert_eq!(rb.cursor(), 11);
        let (cur, slice) = rb.read_from(6);
        assert_eq!(cur, 11);
        assert_eq!(slice, b"world");

        // Overflow past MAX_SCROLLBACK_BYTES trims front cleanly
        let big = vec![b'X'; MAX_SCROLLBACK_BYTES + 100];
        rb.push(&big);
        assert_eq!(rb.buf.len(), MAX_SCROLLBACK_BYTES);
        assert_eq!(rb.base_offset, 11 + 100);
        assert_eq!(rb.cursor(), 11 + MAX_SCROLLBACK_BYTES as u64 + 100);
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn real_unix_pty_echo_replay_resize_and_clean_close() {
        let mgr = PtyManager::new();
        let opened = mgr
            .open_or_attach(None, Some(100), Some(30), None)
            .expect("open_or_attach");
        assert!(opened.alive);
        assert_eq!(opened.cols, 100);
        assert_eq!(opened.rows, 30);
        let sid = opened.session_id.clone();

        // Send marker command
        let cmd_b64 = base64::engine::general_purpose::STANDARD.encode(b"echo NODEDECK_PTY_LIVE_OK\n");
        let written = mgr.write_input_b64(&sid, &cmd_b64).expect("write_input_b64");
        assert!(written > 0);

        // Poll until marker appears in live PTY output
        let mut cursor = opened.cursor;
        let mut collected = String::new();
        if let Ok(init_bytes) = base64::engine::general_purpose::STANDARD.decode(&opened.data_b64) {
            collected.push_str(&String::from_utf8_lossy(&init_bytes));
        }
        let deadline = tokio::time::Instant::now() + Duration::from_secs(5);
        while !collected.contains("NODEDECK_PTY_LIVE_OK") && tokio::time::Instant::now() < deadline {
            let poll = mgr.poll(&sid, cursor, 400).await.expect("poll");
            cursor = poll.cursor;
            let bytes = base64::engine::general_purpose::STANDARD
                .decode(&poll.data_b64)
                .unwrap_or_default();
            collected.push_str(&String::from_utf8_lossy(&bytes));
        }
        assert!(
            collected.contains("NODEDECK_PTY_LIVE_OK"),
            "Expected live PTY marker in output, got: {collected:?}"
        );

        // Re-open same session_id -> scrollback replay MUST preserve marker!
        let reattached = mgr
            .open_or_attach(Some(&sid), None, None, None)
            .expect("reattach");
        assert_eq!(reattached.session_id, sid);
        let replay_bytes = base64::engine::general_purpose::STANDARD
            .decode(&reattached.data_b64)
            .expect("decode replay");
        let replay_text = String::from_utf8_lossy(&replay_bytes);
        assert!(
            replay_text.contains("NODEDECK_PTY_LIVE_OK"),
            "Expected scrollback replay to preserve marker, got: {replay_text:?}"
        );

        // Resize PTY
        let (nc, nr) = mgr.resize(&sid, 132, 42).expect("resize");
        assert_eq!((nc, nr), (132, 42));
        let sessions = mgr.list_sessions();
        assert_eq!(sessions.len(), 1);
        assert_eq!(sessions[0].cols, 132);
        assert_eq!(sessions[0].rows, 42);

        // Close cleanly
        assert!(mgr.close(&sid));
        assert!(mgr.list_sessions().is_empty());
    }
}
