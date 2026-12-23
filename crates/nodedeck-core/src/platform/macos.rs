use std::fs::OpenOptions;
use std::io::{Read, Write};
use std::net::{SocketAddr, TcpStream};
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::sync::{Mutex, OnceLock};
use std::time::{Duration, Instant};

use super::PlatformPaths;

static CAFFEINATE_CHILD: OnceLock<Mutex<Option<Child>>> = OnceLock::new();

fn exe_dir() -> Option<PathBuf> {
    std::env::current_exe()
        .ok()
        .and_then(|p| p.parent().map(|d| d.to_path_buf()))
}

pub fn default_paths() -> PlatformPaths {
    let app_support = dirs::data_dir()
        .unwrap_or_else(|| PathBuf::from("/tmp"))
        .join("NodeDeck");
    let mut core_cands = Vec::new();
    let mut cli_cands = Vec::new();
    if let Some(dir) = exe_dir() {
        core_cands.push(dir.join("easytier-core"));
        cli_cands.push(dir.join("easytier-cli"));
        if let Some(contents) = dir.parent() {
            core_cands.push(contents.join("Helpers").join("easytier-core"));
            cli_cands.push(contents.join("Helpers").join("easytier-cli"));
        }
    }
    core_cands.extend([
        PathBuf::from("/Library/Application Support/NodeDeck/bin/easytier-core"),
        PathBuf::from("/Applications/NodeDeck.app/Contents/Helpers/easytier-core"),
        PathBuf::from("/usr/local/bin/easytier-core"),
        PathBuf::from("/opt/homebrew/bin/easytier-core"),
    ]);
    cli_cands.extend([
        PathBuf::from("/Library/Application Support/NodeDeck/bin/easytier-cli"),
        PathBuf::from("/Applications/NodeDeck.app/Contents/Helpers/easytier-cli"),
        PathBuf::from("/usr/local/bin/easytier-cli"),
        PathBuf::from("/opt/homebrew/bin/easytier-cli"),
    ]);
    PlatformPaths {
        state_dir: app_support,
        easytier_core_candidates: core_cands,
        easytier_cli_candidates: cli_cands,
    }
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

/// Checks `http://127.0.0.1:<port>/serverinfo` for an active stream session so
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
    super::is_serverinfo_stream_busy(&xml)
}

/// Returns the canonical macOS Sunshine/nodedeck-host config path (`<state_dir>/host/host.conf`).
pub fn host_conf_path(state_dir: &Path) -> PathBuf {
    state_dir.join("host").join("host.conf")
}

/// Returns the canonical macOS host log path (`~/Library/Logs/nodedeck-host.log`).
pub fn host_log_path() -> PathBuf {
    dirs::home_dir()
        .unwrap_or_else(|| PathBuf::from("/tmp"))
        .join("Library")
        .join("Logs")
        .join("nodedeck-host.log")
}

/// Candidate locations for the built-in `nodedeck-host` / `sunshine` binary on macOS.
pub fn sunshine_bin_candidates() -> Vec<PathBuf> {
    let mut cands = Vec::new();
    if let Some(dir) = exe_dir() {
        cands.push(dir.join("nodedeck-host"));
        cands.push(dir.join("host").join("bin").join("nodedeck-host"));
        if let Some(contents) = dir.parent() {
            cands.push(contents.join("MacOS").join("nodedeck-host"));
            cands.push(contents.join("Helpers").join("nodedeck-host"));
            cands.push(contents.join("Helpers").join("sunshine"));
        }
    }
    cands.extend([
        PathBuf::from("/Applications/NodeDeck.app/Contents/MacOS/nodedeck-host"),
        PathBuf::from("/Applications/NodeDeck.app/Contents/Helpers/nodedeck-host"),
        PathBuf::from("/Applications/NodeDeck.app/Contents/Helpers/sunshine"),
        PathBuf::from("/opt/nodedeck/host/bin/nodedeck-host"),
        PathBuf::from("/opt/homebrew/bin/sunshine"),
        PathBuf::from("/usr/local/bin/sunshine"),
        PathBuf::from("/usr/bin/sunshine"),
    ]);
    cands
}

/// Finds the first available executable `nodedeck-host` or `sunshine` binary on macOS.
pub fn find_sunshine_bin() -> Option<PathBuf> {
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        sunshine_bin_candidates().into_iter().find(|p| {
            p.is_file()
                && std::fs::metadata(p)
                    .map(|m| m.permissions().mode() & 0o111 != 0)
                    .unwrap_or(false)
        })
    }
    #[cfg(not(unix))]
    {
        sunshine_bin_candidates().into_iter().find(|p| p.is_file())
    }
}

/// Starts (or restarts) the local Sunshine / `nodedeck-host` process on macOS using
/// `<state_dir>/host/host.conf` and logging to `~/Library/Logs/nodedeck-host.log`.
pub fn start_local_sunshine(state_dir: &Path, restart: bool) -> bool {
    let Some(host_bin) = find_sunshine_bin() else {
        return false;
    };

    if restart {
        let _ = stop_local_sunshine();
        std::thread::sleep(Duration::from_millis(400));
    }

    let host_dir = state_dir.join("host");
    let conf_path = host_dir.join("host.conf");
    if crate::sunshine::write_host_conf(
        &host_dir,
        &conf_path,
        &crate::sunshine::HostConfPatch::default(),
    )
    .is_err()
    {
        return false;
    }

    let log_path = host_log_path();
    if let Some(parent) = log_path.parent() {
        let _ = std::fs::create_dir_all(parent);
    }
    let log_file = OpenOptions::new()
        .create(true)
        .write(true)
        .truncate(true)
        .open(&log_path)
        .ok();

    let (stdout_cfg, stderr_cfg) = match log_file {
        Some(f) => match f.try_clone() {
            Ok(f2) => (Stdio::from(f), Stdio::from(f2)),
            Err(_) => (Stdio::from(f), Stdio::null()),
        },
        None => (Stdio::null(), Stdio::null()),
    };

    let mut cmd = Command::new(&host_bin);
    cmd.arg(&conf_path)
        .current_dir(&host_dir)
        .stdin(Stdio::null())
        .stdout(stdout_cfg)
        .stderr(stderr_cfg);

    cmd.spawn().is_ok()
}

/// Stops any running local `nodedeck-host` or `sunshine` process on macOS.
pub fn stop_local_sunshine() -> bool {
    let pattern = r"NodeDeckHost\.app/Contents/MacOS/nodedeck-host|(^|/)nodedeck-host($| )|(^|/)sunshine($| )";
    let term_ok = Command::new("/usr/bin/pkill")
        .args(["-TERM", "-f", pattern])
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status()
        .map(|s| s.success())
        .unwrap_or(false);

    if term_ok {
        std::thread::sleep(Duration::from_millis(300));
        // Best-effort SIGKILL if any stubborn instance survived SIGTERM
        let _ = Command::new("/usr/bin/pkill")
            .args(["-KILL", "-f", pattern])
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .status();
    }
    term_ok
}

/// Wakes the macOS display (promoting Dark Wake to Full Wake) and prevents sleep
/// using `/usr/bin/caffeinate -u -d -i -m -t <seconds>`.
/// Replaces any previous caffeinate process so repeated calls never accumulate children.
pub fn wake_display_and_prevent_sleep(seconds: u32) {
    let clamped = seconds.clamp(3, 120);
    let slot = CAFFEINATE_CHILD.get_or_init(|| Mutex::new(None));
    let prev = {
        let mut g = slot.lock().unwrap();
        g.take()
    };
    if let Some(mut old) = prev {
        let _ = old.kill();
        let _ = old.wait();
    }
    if let Ok(child) = Command::new("/usr/bin/caffeinate")
        .args(["-u", "-d", "-i", "-m", "-t", &clamped.to_string()])
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()
    {
        if let Ok(mut g) = slot.lock() {
            *g = Some(child);
        }
    }
}

/// Safe remote `activate_host` handler for macOS:
/// 1. Wakes display & prevents sleep via `caffeinate -u -d -i -m -t 30`.
/// 2. Starts local `nodedeck-host` ONLY if `port` is not already listening (never kills an active stream!).
/// 3. Waits up to 14s until `port` is listening before returning `true`.
pub fn activate_local_sunshine(state_dir: &Path, port: u16) -> bool {
    wake_display_and_prevent_sleep(30);
    if is_local_port_open(port) {
        return true;
    }
    if !start_local_sunshine(state_dir, false) {
        return false;
    }
    wait_until_listening(port, Duration::from_secs(14))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::net::TcpListener;

    #[test]
    fn port_open_and_wait_listening_detect_loopback_listener() {
        let listener = TcpListener::bind("127.0.0.1:0").expect("bind loopback");
        let port = listener.local_addr().unwrap().port();
        assert!(is_local_port_open(port));
        assert!(wait_until_listening(port, Duration::from_millis(500)));
        drop(listener);
        // Allow kernel teardown (or any parallel test that momentarily grabbed the same ephemeral port)
        let closed = (0..20).any(|_| {
            if !is_local_port_open(port) {
                true
            } else {
                std::thread::sleep(Duration::from_millis(15));
                false
            }
        });
        assert!(closed, "port {port} should be closed after dropping listener");
    }

    #[test]
    fn has_active_stream_session_parses_mock_serverinfo() {
        let listener = TcpListener::bind("127.0.0.1:0").expect("bind mock sunshine");
        let port = listener.local_addr().unwrap().port();
        let handle = std::thread::spawn(move || {
            for body in [
                "<root><state>SUNSHINE_SERVER_BUSY</state><currentgame>12345</currentgame></root>",
                "<root><state>SUNSHINE_SERVER_FREE</state><currentgame>12345</currentgame></root>",
            ] {
                if let Ok((mut s, _)) = listener.accept() {
                    let mut buf = [0u8; 512];
                    let _ = s.read(&mut buf);
                    let resp = format!(
                        "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                        body.len(),
                        body
                    );
                    let _ = s.write_all(resp.as_bytes());
                }
            }
        });
        assert!(has_active_stream_session(port));
        assert!(!has_active_stream_session(port));
        let _ = handle.join();
    }

    #[test]
    fn host_conf_and_log_paths_match_macos_layout() {
        let dir = PathBuf::from("/tmp/nd-mac-test");
        assert_eq!(host_conf_path(&dir), PathBuf::from("/tmp/nd-mac-test/host/host.conf"));
        assert!(host_log_path().to_string_lossy().ends_with("Library/Logs/nodedeck-host.log"));
    }
}
