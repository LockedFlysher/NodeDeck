use std::io::{Read, Write};
use std::net::{SocketAddr, TcpStream};
use std::path::{Path, PathBuf};
use std::process::Command;
use std::time::{Duration, Instant};

use super::PlatformPaths;

#[cfg(target_os = "windows")]
use std::os::windows::process::CommandExt;

#[cfg(target_os = "windows")]
pub const CREATE_NO_WINDOW: u32 = 0x0800_0000;

fn exe_dir() -> Option<PathBuf> {
    std::env::current_exe()
        .ok()
        .and_then(|p| p.parent().map(|d| d.to_path_buf()))
}

pub fn default_paths() -> PlatformPaths {
    let mut core_cands = Vec::new();
    let mut cli_cands = Vec::new();

    if let Some(dir) = exe_dir() {
        core_cands.push(dir.join("easytier-core.exe"));
        core_cands.push(dir.join("bin").join("easytier-core.exe"));
        cli_cands.push(dir.join("easytier-cli.exe"));
        cli_cands.push(dir.join("bin").join("easytier-cli.exe"));
    }

    core_cands.push(PathBuf::from(r"C:\Program Files\NodeDeck\easytier-core.exe"));
    cli_cands.push(PathBuf::from(r"C:\Program Files\NodeDeck\easytier-cli.exe"));

    let state_dir = dirs::config_dir()
        .unwrap_or_else(|| PathBuf::from(r"C:\ProgramData"))
        .join("NodeDeck");

    PlatformPaths {
        state_dir,
        easytier_core_candidates: core_cands,
        easytier_cli_candidates: cli_cands,
    }
}

pub fn host_executable_candidates() -> Vec<PathBuf> {
    let mut out = Vec::new();
    if let Some(dir) = exe_dir() {
        out.push(dir.join("host").join("nodedeck-host.exe"));
        out.push(dir.join("host").join("sunshine.exe"));
        out.push(dir.join("nodedeck-host.exe"));
        out.push(dir.join("sunshine.exe"));
    }
    out.push(PathBuf::from(r"C:\Program Files\NodeDeck\host\sunshine.exe"));
    out.push(PathBuf::from(r"C:\Program Files\Sunshine\sunshine.exe"));
    out
}

pub fn resolve_host_executable() -> Option<PathBuf> {
    host_executable_candidates()
        .into_iter()
        .find(|p| p.is_file())
}

/// Checks whether the local host HTTP port is currently accepting TCP connections.
pub fn is_local_port_open(port: u16) -> bool {
    TcpStream::connect_timeout(
        &SocketAddr::from(([127, 0, 0, 1], port)),
        Duration::from_millis(250),
    )
    .is_ok()
}

/// Waits up to `timeout` until local host TCP `port` accepts connections.
pub fn wait_until_listening(port: u16, timeout: Duration) -> bool {
    let deadline = Instant::now() + timeout;
    while Instant::now() < deadline {
        if is_local_port_open(port) {
            return true;
        }
        std::thread::sleep(Duration::from_millis(250));
    }
    is_local_port_open(port)
}

/// Checks `http://127.0.0.1:<port>/serverinfo` for a non-zero `<currentgame>` tag so
/// background certificate syncs or wake commands never kill an active remote stream.
pub fn has_active_stream_session(port: u16) -> bool {
    let Ok(mut stream) = TcpStream::connect_timeout(
        &SocketAddr::from(([127, 0, 0, 1], port)),
        Duration::from_millis(350),
    ) else {
        return false;
    };
    let _ = stream.set_read_timeout(Some(Duration::from_millis(500)));
    let _ = stream.set_write_timeout(Some(Duration::from_millis(350)));
    let req = format!(
        "GET /serverinfo HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nConnection: close\r\n\r\n"
    );
    if stream.write_all(req.as_bytes()).is_err() {
        return false;
    }
    let mut buf = Vec::with_capacity(2048);
    let _ = stream.read_to_end(&mut buf);
    let xml = String::from_utf8_lossy(&buf);
    if let Some(start) = xml.find("<currentgame>") {
        let rest = &xml[start + "<currentgame>".len()..];
        if let Some(end) = rest.find("</currentgame>") {
            let val = rest[..end].trim();
            return !val.is_empty() && val != "0";
        }
    }
    false
}

/// Actively wakes the Windows display (DPMS / monitor-off / Modern Standby screen blank)
/// and resets the system/display idle timers so DXGI Desktop Duplication can capture frames.
#[cfg(target_os = "windows")]
pub fn wake_display_and_prevent_sleep() {
    const ES_SYSTEM_REQUIRED: u32 = 0x0000_0001;
    const ES_DISPLAY_REQUIRED: u32 = 0x0000_0002;
    const INPUT_MOUSE: u32 = 0;
    const MOUSEEVENTF_MOVE: u32 = 0x0001;
    const HWND_BROADCAST: isize = 0xFFFF;
    const WM_SYSCOMMAND: u32 = 0x0112;
    const SC_MONITORPOWER: usize = 0xF170;

    #[repr(C)]
    struct MouseInput {
        dx: i32,
        dy: i32,
        mouse_data: u32,
        dw_flags: u32,
        time: u32,
        dw_extra_info: usize,
    }

    #[repr(C)]
    struct Input {
        input_type: u32,
        mi: MouseInput,
    }

    extern "system" {
        fn SetThreadExecutionState(es_flags: u32) -> u32;
        fn SendInput(c_inputs: u32, p_inputs: *const Input, cb_size: i32) -> u32;
        fn PostMessageW(hwnd: isize, msg: u32, wparam: usize, lparam: isize) -> i32;
    }

    unsafe {
        // 1. Reset Windows system + display idle timers immediately.
        let _ = SetThreadExecutionState(ES_SYSTEM_REQUIRED | ES_DISPLAY_REQUIRED);
        // 2. Non-blocking broadcast to power monitors ON (-1).
        let _ = PostMessageW(HWND_BROADCAST, WM_SYSCOMMAND, SC_MONITORPOWER, -1);
        // 3. Synthetic 1px mouse nudge and return to physically wake DPMS-off displays.
        let inputs = [
            Input {
                input_type: INPUT_MOUSE,
                mi: MouseInput {
                    dx: 1,
                    dy: 0,
                    mouse_data: 0,
                    dw_flags: MOUSEEVENTF_MOVE,
                    time: 0,
                    dw_extra_info: 0,
                },
            },
            Input {
                input_type: INPUT_MOUSE,
                mi: MouseInput {
                    dx: -1,
                    dy: 0,
                    mouse_data: 0,
                    dw_flags: MOUSEEVENTF_MOVE,
                    time: 0,
                    dw_extra_info: 0,
                },
            },
        ];
        let _ = SendInput(
            inputs.len() as u32,
            inputs.as_ptr(),
            std::mem::size_of::<Input>() as i32,
        );
    }
}

#[cfg(not(target_os = "windows"))]
pub fn wake_display_and_prevent_sleep() {}

/// Refreshes Windows idle timer while an active remote stream is running so the display
/// does not power off mid-session.
#[cfg(target_os = "windows")]
pub fn pulse_keep_display_awake() {
    const ES_SYSTEM_REQUIRED: u32 = 0x0000_0001;
    const ES_DISPLAY_REQUIRED: u32 = 0x0000_0002;
    extern "system" {
        fn SetThreadExecutionState(es_flags: u32) -> u32;
    }
    unsafe {
        let _ = SetThreadExecutionState(ES_SYSTEM_REQUIRED | ES_DISPLAY_REQUIRED);
    }
}

#[cfg(not(target_os = "windows"))]
pub fn pulse_keep_display_awake() {}

pub fn start_local_sunshine(state_dir: &Path, restart: bool) -> bool {
    let Some(host_bin) = resolve_host_executable() else {
        return false;
    };
    let conf_path = state_dir.join("host.conf");
    let _ = crate::sunshine::write_host_conf(state_dir, &conf_path, &crate::sunshine::HostConfPatch::default());

    if restart {
        let mut kill = Command::new("taskkill");
        kill.args(["/F", "/IM", "sunshine.exe", "/IM", "nodedeck-host.exe"]);
        #[cfg(target_os = "windows")]
        kill.creation_flags(CREATE_NO_WINDOW);
        let _ = kill.status();
        std::thread::sleep(Duration::from_millis(450));
    }

    let mut cmd = Command::new(&host_bin);
    cmd.arg(&conf_path);
    if let Some(parent) = host_bin.parent() {
        let _ = std::fs::create_dir_all(parent.join("config"));
        cmd.current_dir(parent);
    }
    #[cfg(target_os = "windows")]
    cmd.creation_flags(CREATE_NO_WINDOW);
    cmd.spawn().is_ok()
}

/// Safe remote `activate_host` handler for Windows:
/// 1. Actively wakes the display (`SetThreadExecutionState` + `SC_MONITORPOWER` + `SendInput`).
/// 2. Starts `sunshine.exe` ONLY if `port` is not already listening (never kills an active stream!).
/// 3. Waits up to 14s until `port` is actually listening before returning `true`.
pub fn activate_local_sunshine(state_dir: &Path, port: u16) -> bool {
    wake_display_and_prevent_sleep();
    if is_local_port_open(port) {
        return true;
    }
    if !start_local_sunshine(state_dir, false) {
        return false;
    }
    wait_until_listening(port, Duration::from_secs(14))
}

pub fn stop_local_sunshine() -> bool {
    let mut kill = Command::new("taskkill");
    kill.args(["/F", "/IM", "sunshine.exe", "/IM", "nodedeck-host.exe"]);
    #[cfg(target_os = "windows")]
    kill.creation_flags(CREATE_NO_WINDOW);
    kill.status().map(|s| s.success()).unwrap_or(false)
}
