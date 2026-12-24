//! Zero-SSH Persistent OS PTY Terminal Manager (`pty_terminal.rs`)
//!
//! Provides real OS interactive shells (Unix `libc::openpty` with `setsid` + `TIOCSCTTY` +
//! `TIOCSWINSZ`, Windows native Win32 ConPTY via `CreatePseudoConsole` with automatic piped
//! `powershell.exe` fallback on pre-Win10 1809) backed by a 256 KB append-only scrollback ring
//! buffer and `tokio::sync::Notify` waiters so clients can disconnect and reconnect seamlessly
//! without losing terminal output.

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

fn generate_session_id_with_prefix(prefix: &str) -> String {
    let mut bytes = [0u8; 6];
    rand::rngs::OsRng.fill_bytes(&mut bytes);
    format!("{prefix}-{}", hex::encode(bytes))
}

fn generate_session_id() -> String {
    generate_session_id_with_prefix("pty")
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
mod win_conpty {
    use anyhow::{anyhow, bail, Result};
    use std::ffi::c_void;
    use std::os::windows::ffi::OsStrExt;
    use std::path::PathBuf;

    type Handle = *mut c_void;
    type Hpcon = *mut c_void;
    type Hmodule = isize;
    type Hresult = i32;
    type Bool = i32;
    type Dword = u32;
    type Word = u16;
    type Lpcwstr = *const u16;
    type Lpwstr = *mut u16;
    type Lpcstr = *const i8;
    type Lpvoid = *mut c_void;
    type Lpcvoid = *const c_void;
    type SizeT = usize;
    type PProcThreadAttributeList = *mut c_void;

    const INVALID_HANDLE_VALUE: Handle = (-1isize) as Handle;
    const PROC_THREAD_ATTRIBUTE_PSEUDOCONSOLE: usize = 0x0002_0016;
    const EXTENDED_STARTUPINFO_PRESENT: Dword = 0x0008_0000;
    const STARTF_USESTDHANDLES: Dword = 0x0000_0100;
    const INFINITE: Dword = 0xFFFF_FFFF;

    #[repr(C)]
    #[derive(Clone, Copy)]
    struct Coord {
        x: i16,
        y: i16,
    }

    #[repr(C)]
    struct SecurityAttributes {
        n_length: Dword,
        lp_security_descriptor: Lpvoid,
        b_inherit_handle: Bool,
    }

    #[repr(C)]
    struct StartupInfoW {
        cb: Dword,
        lp_reserved: Lpwstr,
        lp_desktop: Lpwstr,
        lp_title: Lpwstr,
        dw_x: Dword,
        dw_y: Dword,
        dw_x_size: Dword,
        dw_y_size: Dword,
        dw_x_count_chars: Dword,
        dw_y_count_chars: Dword,
        dw_fill_attribute: Dword,
        dw_flags: Dword,
        w_show_window: Word,
        cb_reserved2: Word,
        lp_reserved2: *mut u8,
        h_std_input: Handle,
        h_std_output: Handle,
        h_std_error: Handle,
    }

    #[repr(C)]
    struct StartupInfoExW {
        startup_info: StartupInfoW,
        lp_attribute_list: PProcThreadAttributeList,
    }

    #[repr(C)]
    struct ProcessInformation {
        h_process: Handle,
        h_thread: Handle,
        dw_process_id: Dword,
        dw_thread_id: Dword,
    }

    type CreatePseudoConsoleFn = unsafe extern "system" fn(
        size: Coord,
        h_input: Handle,
        h_output: Handle,
        dw_flags: Dword,
        ph_pc: *mut Hpcon,
    ) -> Hresult;

    type ResizePseudoConsoleFn = unsafe extern "system" fn(h_pc: Hpcon, size: Coord) -> Hresult;

    type ClosePseudoConsoleFn = unsafe extern "system" fn(h_pc: Hpcon);

    #[link(name = "kernel32")]
    extern "system" {
        fn GetModuleHandleW(lp_module_name: Lpcwstr) -> Hmodule;
        fn GetProcAddress(h_module: Hmodule, lp_proc_name: Lpcstr) -> Lpcvoid;
        fn CreatePipe(
            h_read_pipe: *mut Handle,
            h_write_pipe: *mut Handle,
            lp_pipe_attributes: *const SecurityAttributes,
            n_size: Dword,
        ) -> Bool;
        fn ReadFile(
            h_file: Handle,
            lp_buffer: Lpvoid,
            n_number_of_bytes_to_read: Dword,
            lp_number_of_bytes_read: *mut Dword,
            lp_overlapped: Lpvoid,
        ) -> Bool;
        fn WriteFile(
            h_file: Handle,
            lp_buffer: Lpcvoid,
            n_number_of_bytes_to_write: Dword,
            lp_number_of_bytes_written: *mut Dword,
            lp_overlapped: Lpvoid,
        ) -> Bool;
        fn CloseHandle(h_object: Handle) -> Bool;
        fn InitializeProcThreadAttributeList(
            lp_attribute_list: PProcThreadAttributeList,
            dw_attribute_count: Dword,
            dw_flags: Dword,
            lp_size: *mut SizeT,
        ) -> Bool;
        fn UpdateProcThreadAttribute(
            lp_attribute_list: PProcThreadAttributeList,
            dw_flags: Dword,
            attribute: SizeT,
            lp_value: Lpvoid,
            cb_size: SizeT,
            lp_previous_value: Lpvoid,
            lp_return_size: *mut SizeT,
        ) -> Bool;
        fn DeleteProcThreadAttributeList(lp_attribute_list: PProcThreadAttributeList);
        fn CreateProcessW(
            lp_application_name: Lpcwstr,
            lp_command_line: Lpwstr,
            lp_process_attributes: *const SecurityAttributes,
            lp_thread_attributes: *const SecurityAttributes,
            b_inherit_handles: Bool,
            dw_creation_flags: Dword,
            lp_environment: Lpvoid,
            lp_current_directory: Lpcwstr,
            lp_startup_info: *const StartupInfoW,
            lp_process_information: *mut ProcessInformation,
        ) -> Bool;
        fn WaitForSingleObject(h_handle: Handle, dw_milliseconds: Dword) -> Dword;
        fn GetExitCodeProcess(h_process: Handle, lp_exit_code: *mut Dword) -> Bool;
        fn TerminateProcess(h_process: Handle, u_exit_code: u32) -> Bool;
    }

    pub(super) struct OwnedWinHandle(Handle);

    // Win32 kernel handles are safe to transfer and reference across threads.
    unsafe impl Send for OwnedWinHandle {}
    unsafe impl Sync for OwnedWinHandle {}

    impl OwnedWinHandle {
        fn new(raw: Handle) -> Option<Self> {
            if raw.is_null() || raw == INVALID_HANDLE_VALUE {
                None
            } else {
                Some(Self(raw))
            }
        }

        fn raw(&self) -> Handle {
            self.0
        }
    }

    impl Drop for OwnedWinHandle {
        fn drop(&mut self) {
            if !self.0.is_null() && self.0 != INVALID_HANDLE_VALUE {
                unsafe {
                    CloseHandle(self.0);
                }
            }
        }
    }

    pub(super) struct ConPtyHandle {
        hpcon: Hpcon,
        resize_fn: ResizePseudoConsoleFn,
        close_fn: ClosePseudoConsoleFn,
    }

    // Access to HPCON is synchronized by a Mutex.
    unsafe impl Send for ConPtyHandle {}

    impl ConPtyHandle {
        pub(super) fn resize(&self, cols: u16, rows: u16) -> Result<()> {
            let coord = Coord {
                x: cols.min(i16::MAX as u16) as i16,
                y: rows.min(i16::MAX as u16) as i16,
            };
            let hr = unsafe { (self.resize_fn)(self.hpcon, coord) };
            if hr < 0 {
                bail!("ResizePseudoConsole failed (HRESULT=0x{:08X})", hr as u32);
            }
            Ok(())
        }
    }

    impl Drop for ConPtyHandle {
        fn drop(&mut self) {
            if !self.hpcon.is_null() {
                unsafe {
                    (self.close_fn)(self.hpcon);
                }
                self.hpcon = std::ptr::null_mut();
            }
        }
    }

    struct AttrListGuard {
        ptr: PProcThreadAttributeList,
    }

    impl Drop for AttrListGuard {
        fn drop(&mut self) {
            if !self.ptr.is_null() {
                unsafe {
                    DeleteProcThreadAttributeList(self.ptr);
                }
            }
        }
    }

    pub(super) struct SpawnedConPty {
        pub(super) conpty: ConPtyHandle,
        pub(super) in_write: OwnedWinHandle,
        pub(super) out_read: OwnedWinHandle,
        pub(super) process: OwnedWinHandle,
    }

    fn create_pipe_pair() -> Result<(OwnedWinHandle, OwnedWinHandle)> {
        let mut r: Handle = std::ptr::null_mut();
        let mut w: Handle = std::ptr::null_mut();
        let ok = unsafe { CreatePipe(&mut r, &mut w, std::ptr::null(), 0) };
        if ok == 0 {
            bail!("CreatePipe failed: {}", std::io::Error::last_os_error());
        }
        let rh = OwnedWinHandle::new(r).ok_or_else(|| anyhow!("Invalid read pipe handle"))?;
        let wh = OwnedWinHandle::new(w).ok_or_else(|| anyhow!("Invalid write pipe handle"))?;
        Ok((rh, wh))
    }

    fn quote_windows_arg(arg: &str) -> String {
        if arg.is_empty() {
            return "\"\"".to_string();
        }
        let needs_quotes = arg.chars().any(|c| c == ' ' || c == '\t' || c == '"');
        if !needs_quotes {
            return arg.to_string();
        }
        let mut out = String::with_capacity(arg.len() + 2);
        out.push('"');
        let mut backslashes = 0usize;
        for ch in arg.chars() {
            if ch == '\\' {
                backslashes += 1;
            } else if ch == '"' {
                for _ in 0..(backslashes * 2 + 1) {
                    out.push('\\');
                }
                out.push('"');
                backslashes = 0;
            } else {
                for _ in 0..backslashes {
                    out.push('\\');
                }
                backslashes = 0;
                out.push(ch);
            }
        }
        for _ in 0..(backslashes * 2) {
            out.push('\\');
        }
        out.push('"');
        out
    }

    pub(super) fn format_windows_cmdline(program: &str, args: &[String]) -> String {
        let mut parts = Vec::with_capacity(1 + args.len());
        parts.push(quote_windows_arg(program));
        for a in args {
            parts.push(quote_windows_arg(a));
        }
        parts.join(" ")
    }

    pub(super) fn spawn_conpty_command(
        cols: u16,
        rows: u16,
        cwd: Option<PathBuf>,
        command_line: &str,
    ) -> Result<SpawnedConPty> {
        let k32_wide: Vec<u16> = "kernel32.dll\0".encode_utf16().collect();
        let h_mod = unsafe { GetModuleHandleW(k32_wide.as_ptr()) };
        if h_mod == 0 {
            bail!(
                "GetModuleHandleW(kernel32.dll) failed: {}",
                std::io::Error::last_os_error()
            );
        }

        let p_create =
            unsafe { GetProcAddress(h_mod, b"CreatePseudoConsole\0".as_ptr() as Lpcstr) };
        let p_resize =
            unsafe { GetProcAddress(h_mod, b"ResizePseudoConsole\0".as_ptr() as Lpcstr) };
        let p_close = unsafe { GetProcAddress(h_mod, b"ClosePseudoConsole\0".as_ptr() as Lpcstr) };
        if p_create.is_null() || p_resize.is_null() || p_close.is_null() {
            bail!("Win32 ConPTY APIs unavailable in kernel32.dll");
        }

        let create_fn: CreatePseudoConsoleFn = unsafe { std::mem::transmute(p_create) };
        let resize_fn: ResizePseudoConsoleFn = unsafe { std::mem::transmute(p_resize) };
        let close_fn: ClosePseudoConsoleFn = unsafe { std::mem::transmute(p_close) };

        let (in_read, in_write) = create_pipe_pair()?;
        let (out_read, out_write) = create_pipe_pair()?;

        let mut h_pc: Hpcon = std::ptr::null_mut();
        let coord = Coord {
            x: cols.min(i16::MAX as u16) as i16,
            y: rows.min(i16::MAX as u16) as i16,
        };
        let hr = unsafe { (create_fn)(coord, in_read.raw(), out_write.raw(), 0, &mut h_pc) };
        if hr < 0 || h_pc.is_null() {
            bail!("CreatePseudoConsole failed (HRESULT=0x{:08X})", hr as u32);
        }
        let conpty = ConPtyHandle {
            hpcon: h_pc,
            resize_fn,
            close_fn,
        };

        let mut attr_size: SizeT = 0;
        unsafe {
            InitializeProcThreadAttributeList(std::ptr::null_mut(), 1, 0, &mut attr_size);
        }
        if attr_size == 0 {
            bail!(
                "InitializeProcThreadAttributeList size query failed: {}",
                std::io::Error::last_os_error()
            );
        }
        let word_len = attr_size.div_ceil(std::mem::size_of::<usize>());
        let mut attr_buf = vec![0usize; word_len];
        let attr_ptr = attr_buf.as_mut_ptr() as PProcThreadAttributeList;

        let ok_init = unsafe { InitializeProcThreadAttributeList(attr_ptr, 1, 0, &mut attr_size) };
        if ok_init == 0 {
            bail!(
                "InitializeProcThreadAttributeList failed: {}",
                std::io::Error::last_os_error()
            );
        }
        let _attr_guard = AttrListGuard { ptr: attr_ptr };

        // Win32 ConPTY contract: lpValue is the HPCON handle value itself (not &hpcon).
        let ok_upd = unsafe {
            UpdateProcThreadAttribute(
                attr_ptr,
                0,
                PROC_THREAD_ATTRIBUTE_PSEUDOCONSOLE,
                conpty.hpcon,
                std::mem::size_of::<Hpcon>(),
                std::ptr::null_mut(),
                std::ptr::null_mut(),
            )
        };
        if ok_upd == 0 {
            bail!(
                "UpdateProcThreadAttribute(PSEUDOCONSOLE) failed: {}",
                std::io::Error::last_os_error()
            );
        }

        let mut si_ex: StartupInfoExW = unsafe { std::mem::zeroed() };
        si_ex.startup_info.cb = std::mem::size_of::<StartupInfoExW>() as Dword;
        // CRITICAL: When the parent (nodedeck-engine.exe) has redirected stdio pipes (e.g. spawned
        // by Flutter Process.start), Windows leaks those pipes into the child's PEB unless
        // STARTF_USESTDHANDLES is set with NULL std handles so ConPTY attaches stdin/stdout/stderr.
        si_ex.startup_info.dw_flags = STARTF_USESTDHANDLES;
        si_ex.lp_attribute_list = attr_ptr;

        let mut cmd_line: Vec<u16> = command_line
            .encode_utf16()
            .chain(std::iter::once(0u16))
            .collect();
        let cwd_wide: Option<Vec<u16>> = cwd.map(|p| {
            p.as_os_str()
                .encode_wide()
                .chain(std::iter::once(0u16))
                .collect()
        });
        let cwd_ptr = cwd_wide
            .as_ref()
            .map(|v| v.as_ptr())
            .unwrap_or(std::ptr::null());

        let mut pi: ProcessInformation = unsafe { std::mem::zeroed() };
        // Per Win32 ConPTY docs, pass EXTENDED_STARTUPINFO_PRESENT ONLY (never CREATE_NO_WINDOW,
        // which detaches the child from the pseudoconsole and yields 0 output bytes).
        let ok_spawn = unsafe {
            CreateProcessW(
                std::ptr::null(),
                cmd_line.as_mut_ptr(),
                std::ptr::null(),
                std::ptr::null(),
                0,
                EXTENDED_STARTUPINFO_PRESENT,
                std::ptr::null_mut(),
                cwd_ptr,
                &si_ex.startup_info,
                &mut pi,
            )
        };
        drop(_attr_guard);
        if ok_spawn == 0 {
            bail!(
                "CreateProcessW({command_line}) failed: {}",
                std::io::Error::last_os_error()
            );
        }

        // Parent closes the ConPTY-side pipe ends immediately after spawning so out_read observes
        // clean EOF when the ConPTY shuts down.
        drop(in_read);
        drop(out_write);
        let _thread_handle = OwnedWinHandle::new(pi.h_thread);
        let process = OwnedWinHandle::new(pi.h_process)
            .ok_or_else(|| anyhow!("CreateProcessW returned invalid process handle"))?;

        Ok(SpawnedConPty {
            conpty,
            in_write,
            out_read,
            process,
        })
    }

    pub(super) fn read_handle(handle: &OwnedWinHandle, buf: &mut [u8]) -> std::io::Result<usize> {
        let mut read_bytes: Dword = 0;
        let ok = unsafe {
            ReadFile(
                handle.raw(),
                buf.as_mut_ptr() as Lpvoid,
                buf.len().min(Dword::MAX as usize) as Dword,
                &mut read_bytes,
                std::ptr::null_mut(),
            )
        };
        if ok == 0 {
            Err(std::io::Error::last_os_error())
        } else {
            Ok(read_bytes as usize)
        }
    }

    pub(super) fn write_all_handle(handle: &OwnedWinHandle, data: &[u8]) -> Result<usize> {
        let mut offset = 0usize;
        while offset < data.len() {
            let chunk = &data[offset..];
            let mut written: Dword = 0;
            let ok = unsafe {
                WriteFile(
                    handle.raw(),
                    chunk.as_ptr() as Lpcvoid,
                    chunk.len().min(Dword::MAX as usize) as Dword,
                    &mut written,
                    std::ptr::null_mut(),
                )
            };
            if ok == 0 {
                bail!(
                    "ConPTY WriteFile failed: {}",
                    std::io::Error::last_os_error()
                );
            }
            if written == 0 {
                break;
            }
            offset += written as usize;
        }
        Ok(offset)
    }

    pub(super) fn wait_process_exit(handle: &OwnedWinHandle) -> Option<i32> {
        unsafe {
            WaitForSingleObject(handle.raw(), INFINITE);
        }
        let mut code: Dword = 0;
        let ok = unsafe { GetExitCodeProcess(handle.raw(), &mut code) };
        if ok != 0 {
            Some(code as i32)
        } else {
            Some(-1)
        }
    }

    pub(super) fn terminate_process(handle: &OwnedWinHandle) {
        unsafe {
            TerminateProcess(handle.raw(), 1);
        }
    }
}

#[cfg(target_os = "windows")]
enum PlatformPty {
    ConPty {
        hpcon: Arc<Mutex<Option<win_conpty::ConPtyHandle>>>,
        in_write: Mutex<Option<win_conpty::OwnedWinHandle>>,
        process: Arc<win_conpty::OwnedWinHandle>,
    },
    Piped {
        stdin: Mutex<Option<std::process::ChildStdin>>,
        child_pid: u32,
    },
}

pub struct PtySession {
    pub session_id: String,
    pub host_tag: Option<String>,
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

        Self::spawn_command(
            session_id,
            None,
            title,
            &shell_path,
            &[],
            cols,
            rows,
            expand_cwd(cwd),
        )
    }

    #[cfg(unix)]
    fn spawn_custom(
        session_id: String,
        host_tag: Option<String>,
        title: String,
        program: &str,
        args: &[String],
        cols: u16,
        rows: u16,
    ) -> Result<Arc<Self>> {
        Self::spawn_command(session_id, host_tag, title, program, args, cols, rows, None)
    }

    #[cfg(unix)]
    #[allow(clippy::too_many_arguments)]
    fn spawn_command(
        session_id: String,
        host_tag: Option<String>,
        title: String,
        program: &str,
        args: &[String],
        cols: u16,
        rows: u16,
        cwd: Option<PathBuf>,
    ) -> Result<Arc<Self>> {
        use std::os::fd::{AsRawFd, FromRawFd, OwnedFd};
        use std::os::unix::process::CommandExt;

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

        let mut cmd = std::process::Command::new(program);
        cmd.args(args);
        cmd.env("TERM", "xterm-256color");
        cmd.env("COLORTERM", "truecolor");
        if let Some(dir) = cwd {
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
                return Err(anyhow!("Failed to spawn '{program}': {e}"));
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
            host_tag,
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
        let dir = expand_cwd(cwd);
        match Self::spawn_windows_conpty_command(
            session_id.clone(),
            None,
            "powershell".to_string(),
            "powershell.exe -NoLogo",
            cols,
            rows,
            dir.clone(),
        ) {
            Ok(sess) => Ok(sess),
            Err(conpty_err) => {
                eprintln!(
                    "[pty_terminal] Win32 ConPTY unavailable for session {session_id} ({conpty_err}); falling back to piped PowerShell"
                );
                let ps_args: Vec<String> = ["-NoLogo", "-NoExit", "-Command", "-"]
                    .iter()
                    .map(|s| (*s).to_string())
                    .collect();
                Self::spawn_windows_piped_command(
                    session_id,
                    None,
                    "powershell".to_string(),
                    "powershell.exe",
                    &ps_args,
                    cols,
                    rows,
                    dir,
                    true,
                )
            }
        }
    }

    #[cfg(target_os = "windows")]
    fn spawn_custom(
        session_id: String,
        host_tag: Option<String>,
        title: String,
        program: &str,
        args: &[String],
        cols: u16,
        rows: u16,
    ) -> Result<Arc<Self>> {
        let cmd_line = win_conpty::format_windows_cmdline(program, args);
        match Self::spawn_windows_conpty_command(
            session_id.clone(),
            host_tag.clone(),
            title.clone(),
            &cmd_line,
            cols,
            rows,
            None,
        ) {
            Ok(sess) => Ok(sess),
            Err(conpty_err) => {
                eprintln!(
                    "[pty_terminal] Win32 ConPTY unavailable for custom session {session_id} ({conpty_err}); falling back to piped process"
                );
                Self::spawn_windows_piped_command(
                    session_id,
                    host_tag,
                    title,
                    program,
                    args,
                    cols,
                    rows,
                    None,
                    false,
                )
            }
        }
    }

    #[cfg(target_os = "windows")]
    #[allow(clippy::too_many_arguments)]
    fn spawn_windows_conpty_command(
        session_id: String,
        host_tag: Option<String>,
        title: String,
        command_line: &str,
        cols: u16,
        rows: u16,
        cwd: Option<PathBuf>,
    ) -> Result<Arc<Self>> {
        let spawned = win_conpty::spawn_conpty_command(cols, rows, cwd, command_line)?;
        let alive = Arc::new(AtomicBool::new(true));
        let exit_code = Arc::new(Mutex::new(None));
        let exited_at = Arc::new(Mutex::new(None));
        let ring = Arc::new(Mutex::new(RingBuffer::new()));
        let notify = Arc::new(tokio::sync::Notify::new());

        let hpcon = Arc::new(Mutex::new(Some(spawned.conpty)));
        let process = Arc::new(spawned.process);
        let out_read = spawned.out_read;

        let rd_ring = Arc::clone(&ring);
        let rd_notify = Arc::clone(&notify);
        let reader_handle = std::thread::Builder::new()
            .name(format!("nd-conpty-rd-{session_id}"))
            .spawn(move || {
                let mut buf = [0u8; 4096];
                loop {
                    match win_conpty::read_handle(&out_read, &mut buf) {
                        Ok(0) | Err(_) => break,
                        Ok(n) => {
                            if let Ok(mut g) = rd_ring.lock() {
                                g.push(&buf[..n]);
                            }
                            rd_notify.notify_waiters();
                        }
                    }
                }
            })
            .ok();

        let wait_proc = Arc::clone(&process);
        let wait_hpcon = Arc::clone(&hpcon);
        let wait_alive = Arc::clone(&alive);
        let wait_exit = Arc::clone(&exit_code);
        let wait_exited_at = Arc::clone(&exited_at);
        let wait_notify = Arc::clone(&notify);
        let _ = std::thread::Builder::new()
            .name(format!("nd-conpty-wait-{session_id}"))
            .spawn(move || {
                let code = win_conpty::wait_process_exit(&wait_proc);
                // Close HPCON so ConPTY flushes remaining output and closes out_read cleanly.
                if let Ok(mut g) = wait_hpcon.lock() {
                    *g = None;
                }
                if let Some(rh) = reader_handle {
                    let _ = rh.join();
                }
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
            host_tag,
            title,
            created_at: now_epoch_secs(),
            cols: AtomicU16::new(cols),
            rows: AtomicU16::new(rows),
            alive,
            exit_code,
            exited_at,
            ring,
            notify,
            platform: PlatformPty::ConPty {
                hpcon,
                in_write: Mutex::new(Some(spawned.in_write)),
                process,
            },
        }))
    }

    #[cfg(target_os = "windows")]
    #[allow(clippy::too_many_arguments)]
    fn spawn_windows_piped_command(
        session_id: String,
        host_tag: Option<String>,
        title: String,
        program: &str,
        args: &[String],
        cols: u16,
        rows: u16,
        cwd: Option<PathBuf>,
        init_powershell_utf8: bool,
    ) -> Result<Arc<Self>> {
        use std::io::{Read, Write};
        use std::os::windows::process::CommandExt;
        use std::process::Stdio;

        const CREATE_NO_WINDOW: u32 = 0x0800_0000;

        let mut cmd = std::process::Command::new(program);
        cmd.args(args);
        cmd.creation_flags(CREATE_NO_WINDOW);
        cmd.stdin(Stdio::piped());
        cmd.stdout(Stdio::piped());
        cmd.stderr(Stdio::piped());
        if let Some(dir) = cwd {
            cmd.current_dir(dir);
        }

        let mut child = cmd
            .spawn()
            .map_err(|e| anyhow!("Failed to spawn '{program}': {e}"))?;
        let child_pid = child.id();
        let mut stdin = child
            .stdin
            .take()
            .ok_or_else(|| anyhow!("Failed to capture process stdin"))?;
        let stdout = child
            .stdout
            .take()
            .ok_or_else(|| anyhow!("Failed to capture process stdout"))?;
        let stderr = child
            .stderr
            .take()
            .ok_or_else(|| anyhow!("Failed to capture process stderr"))?;

        if init_powershell_utf8 {
            // Configure UTF-8 input/output encoding for piped PowerShell fallback.
            let _ = stdin.write_all(
                b"[Console]::InputEncoding = [Text.UTF8Encoding]::new($false); [Console]::OutputEncoding = [Text.UTF8Encoding]::new($false); $OutputEncoding = [Console]::OutputEncoding\r\n",
            );
            let _ = stdin.flush();
        }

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
            host_tag,
            title,
            created_at: now_epoch_secs(),
            cols: AtomicU16::new(cols),
            rows: AtomicU16::new(rows),
            alive,
            exit_code,
            exited_at,
            ring,
            notify,
            platform: PlatformPty::Piped {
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
            match &self.platform {
                PlatformPty::ConPty { in_write, .. } => {
                    let guard = in_write.lock().unwrap();
                    let Some(ref handle) = *guard else {
                        bail!("ConPTY input pipe closed");
                    };
                    win_conpty::write_all_handle(handle, data)
                }
                PlatformPty::Piped { stdin, .. } => {
                    use std::io::Write;
                    let mut guard = stdin.lock().unwrap();
                    let Some(ref mut stdin) = *guard else {
                        bail!("PTY stdin closed");
                    };
                    // Normalize standalone CR to CRLF for piped PowerShell fallback.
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
        #[cfg(target_os = "windows")]
        {
            if self.alive.load(Ordering::SeqCst) {
                if let PlatformPty::ConPty { hpcon, .. } = &self.platform {
                    let guard = hpcon.lock().unwrap();
                    if let Some(ref pc) = *guard {
                        pc.resize(c, r)?;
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
            match &self.platform {
                PlatformPty::ConPty {
                    hpcon,
                    in_write,
                    process,
                } => {
                    if let Ok(mut g) = in_write.lock() {
                        *g = None;
                    }
                    if self.alive.load(Ordering::SeqCst) {
                        win_conpty::terminate_process(process);
                        let deadline = Instant::now() + Duration::from_millis(120);
                        while self.alive.load(Ordering::SeqCst) && Instant::now() < deadline {
                            std::thread::sleep(Duration::from_millis(15));
                        }
                    }
                    if let Ok(mut g) = hpcon.lock() {
                        *g = None;
                    }
                }
                PlatformPty::Piped { stdin, child_pid } => {
                    use std::os::windows::process::CommandExt;
                    const CREATE_NO_WINDOW: u32 = 0x0800_0000;
                    if let Ok(mut g) = stdin.lock() {
                        *g = None;
                    }
                    if self.alive.load(Ordering::SeqCst) {
                        let _ = std::process::Command::new("taskkill")
                            .args(["/F", "/T", "/PID", &child_pid.to_string()])
                            .creation_flags(CREATE_NO_WINDOW)
                            .output();
                    }
                }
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

#[cfg(target_os = "windows")]
impl Drop for PtySession {
    fn drop(&mut self) {
        if let PlatformPty::ConPty {
            hpcon,
            in_write,
            process,
        } = &self.platform
        {
            if let Ok(mut g) = in_write.lock() {
                *g = None;
            }
            if self.alive.load(Ordering::SeqCst) {
                win_conpty::terminate_process(process);
            }
            if let Ok(mut g) = hpcon.lock() {
                *g = None;
            }
        }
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
            .map(|m| {
                m.values()
                    .filter(|s| s.host_tag.is_none())
                    .map(|s| s.info())
                    .collect()
            })
            .unwrap_or_default();
        list.sort_by_key(|s| s.created_at);
        list
    }

    pub fn list_sessions_for_host(&self, host_id: &str) -> Vec<PtySessionInfo> {
        self.prune_expired();
        let target = host_id.trim();
        if target.is_empty() {
            return Vec::new();
        }
        let mut list: Vec<PtySessionInfo> = self
            .sessions
            .lock()
            .map(|m| {
                m.values()
                    .filter(|s| s.host_tag.as_deref() == Some(target))
                    .map(|s| s.info())
                    .collect()
            })
            .unwrap_or_default();
        list.sort_by_key(|s| s.created_at);
        list
    }

    pub fn has_session(&self, session_id: &str) -> bool {
        self.prune_expired();
        let sid = session_id.trim();
        if sid.is_empty() {
            return false;
        }
        self.sessions
            .lock()
            .map(|m| m.contains_key(sid))
            .unwrap_or(false)
    }

    fn ensure_capacity(&self) -> Result<()> {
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
        Ok(())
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

        self.ensure_capacity()?;

        let sid = requested_id.unwrap_or_else(generate_session_id);
        let (c, r) = clamp_dims(cols, rows);
        let sess = PtySession::spawn(sid.clone(), c, r, cwd)?;
        let snap = sess.snapshot_open();
        self.sessions.lock().unwrap().insert(sid, sess);
        Ok(snap)
    }

    #[allow(clippy::too_many_arguments)]
    pub fn open_custom_command(
        &self,
        session_id: Option<&str>,
        host_tag: Option<&str>,
        title: &str,
        program: &str,
        args: &[String],
        cols: Option<u16>,
        rows: Option<u16>,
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

        self.ensure_capacity()?;

        let clean_tag = host_tag
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(ToString::to_string);

        let sid = requested_id.unwrap_or_else(|| {
            if clean_tag.is_some() {
                generate_session_id_with_prefix("ssh")
            } else {
                generate_session_id()
            }
        });
        let clean_title = if title.trim().is_empty() {
            std::path::Path::new(program)
                .file_name()
                .and_then(|s| s.to_str())
                .unwrap_or("terminal")
                .to_string()
        } else {
            title.trim().to_string()
        };
        let (c, r) = clamp_dims(cols, rows);
        let sess = PtySession::spawn_custom(sid.clone(), clean_tag, clean_title, program, args, c, r)?;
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

    #[cfg(unix)]
    #[tokio::test]
    async fn open_custom_command_has_session_and_host_tag_isolation() {
        let mgr = PtyManager::new();

        // 1. Open one local (host_tag = None) session
        let local = mgr
            .open_or_attach(None, Some(80), Some(24), None)
            .expect("open local session");
        assert!(local.session_id.starts_with("pty-"));
        assert!(mgr.has_session(&local.session_id));
        assert!(!mgr.has_session(""));
        assert!(!mgr.has_session("ssh-nonexistent"));

        // 2. Open two custom-command SSH-tagged sessions for distinct remote hosts
        let host_a_args = vec![
            "-c".to_string(),
            "echo SSH_BRIDGE_A_READY; cat".to_string(),
        ];
        let sess_a = mgr
            .open_custom_command(
                None,
                Some("ssh-cloud-vm-0-10-ubuntu"),
                "ssh:cloud-vm-0-10-ubuntu",
                "/bin/sh",
                &host_a_args,
                Some(96),
                Some(28),
            )
            .expect("open_custom_command host A");
        assert!(
            sess_a.session_id.starts_with("ssh-"),
            "SSH-bridge session ID must start with ssh-, got: {}",
            sess_a.session_id
        );
        assert_eq!(sess_a.title, "ssh:cloud-vm-0-10-ubuntu");
        assert_eq!(sess_a.cols, 96);
        assert_eq!(sess_a.rows, 28);
        assert!(mgr.has_session(&sess_a.session_id));

        let host_b_args = vec![
            "-c".to_string(),
            "echo SSH_BRIDGE_B_READY; cat".to_string(),
        ];
        let sess_b = mgr
            .open_custom_command(
                None,
                Some("host-5090"),
                "ssh:5090",
                "/bin/sh",
                &host_b_args,
                Some(100),
                Some(30),
            )
            .expect("open_custom_command host B");
        assert!(sess_b.session_id.starts_with("ssh-"));
        assert!(mgr.has_session(&sess_b.session_id));

        // 3. Verify strict isolation between list_sessions() and list_sessions_for_host()
        let local_list = mgr.list_sessions();
        assert_eq!(local_list.len(), 1);
        assert_eq!(local_list[0].session_id, local.session_id);

        let list_a = mgr.list_sessions_for_host("ssh-cloud-vm-0-10-ubuntu");
        assert_eq!(list_a.len(), 1);
        assert_eq!(list_a[0].session_id, sess_a.session_id);
        assert_eq!(list_a[0].title, "ssh:cloud-vm-0-10-ubuntu");

        let list_b = mgr.list_sessions_for_host("host-5090");
        assert_eq!(list_b.len(), 1);
        assert_eq!(list_b[0].session_id, sess_b.session_id);

        assert!(mgr.list_sessions_for_host("other-host").is_empty());
        assert!(mgr.list_sessions_for_host("").is_empty());

        // 4. Verify live output + input echo + re-attach on custom command session A
        let mut cursor = sess_a.cursor;
        let mut out = String::new();
        if let Ok(b) = base64::engine::general_purpose::STANDARD.decode(&sess_a.data_b64) {
            out.push_str(&String::from_utf8_lossy(&b));
        }
        let deadline = tokio::time::Instant::now() + Duration::from_secs(4);
        while !out.contains("SSH_BRIDGE_A_READY") && tokio::time::Instant::now() < deadline {
            let p = mgr.poll(&sess_a.session_id, cursor, 300).await.expect("poll A");
            cursor = p.cursor;
            if let Ok(b) = base64::engine::general_purpose::STANDARD.decode(&p.data_b64) {
                out.push_str(&String::from_utf8_lossy(&b));
            }
        }
        assert!(
            out.contains("SSH_BRIDGE_A_READY"),
            "Expected custom command output, got: {out:?}"
        );

        let reattached = mgr
            .open_or_attach(Some(&sess_a.session_id), Some(110), Some(32), None)
            .expect("reattach custom session");
        assert_eq!(reattached.session_id, sess_a.session_id);
        assert_eq!(reattached.cols, 110);
        assert_eq!(reattached.rows, 32);

        // 5. Closing removes from has_session and list_sessions_for_host
        assert!(mgr.close(&sess_a.session_id));
        assert!(!mgr.has_session(&sess_a.session_id));
        assert!(mgr.list_sessions_for_host("ssh-cloud-vm-0-10-ubuntu").is_empty());
        assert_eq!(mgr.list_sessions_for_host("host-5090").len(), 1);
        assert_eq!(mgr.list_sessions().len(), 1);

        assert!(mgr.close(&sess_b.session_id));
        assert!(mgr.close(&local.session_id));
        assert!(mgr.list_sessions().is_empty());
    }
}
