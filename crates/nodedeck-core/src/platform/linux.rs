use std::io::{Read, Write};
use std::net::{SocketAddr, TcpStream};
use std::path::PathBuf;
use std::process::{Command, Stdio};
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use super::PlatformPaths;

static LAST_INHIBIT_EPOCH: AtomicU64 = AtomicU64::new(0);

pub fn default_paths() -> PlatformPaths {
    let home = dirs::home_dir().unwrap_or_else(|| PathBuf::from("/tmp"));
    PlatformPaths {
        state_dir: home.join(".config").join("nodedeck"),
        easytier_core_candidates: vec![
            PathBuf::from("/opt/nodedeck/easytier/easytier-core"),
            home.join(".local/share/nodedeck/easytier/easytier-core"),
            PathBuf::from("/usr/local/bin/easytier-core"),
            PathBuf::from("/usr/bin/easytier-core"),
        ],
        easytier_cli_candidates: vec![
            PathBuf::from("/opt/nodedeck/easytier/easytier-cli"),
            home.join(".local/share/nodedeck/easytier/easytier-cli"),
            PathBuf::from("/usr/local/bin/easytier-cli"),
            PathBuf::from("/usr/bin/easytier-cli"),
        ],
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

/// Checks `http://127.0.0.1:<port>/serverinfo` for a non-zero `<currentgame>` tag so
/// background certificate syncs never kill an active remote stream.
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

/// Actively wakes the Linux display (X11 DPMS + GNOME/KDE/Freedesktop D-Bus Wayland & X11)
/// and spawns a brief `systemd-inhibit` lock so the screen stays awake during remote connection.
pub fn wake_display_and_prevent_sleep(seconds: u32) {
    let clamped = seconds.clamp(5, 120);
    let display = std::env::var("DISPLAY")
        .ok()
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| ":0".to_string());
    let home = dirs::home_dir().unwrap_or_else(|| PathBuf::from("/tmp"));
    let xauth = std::env::var("XAUTHORITY")
        .ok()
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| home.join(".Xauthority").to_string_lossy().into_owned());
    let uid = std::env::var("UID")
        .ok()
        .filter(|s| !s.is_empty())
        .or_else(|| {
            Command::new("id")
                .arg("-u")
                .output()
                .ok()
                .map(|o| String::from_utf8_lossy(&o.stdout).trim().to_string())
        })
        .unwrap_or_else(|| "1000".to_string());
    let dbus_addr = std::env::var("DBUS_SESSION_BUS_ADDRESS")
        .ok()
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| format!("unix:path=/run/user/{uid}/bus"));

    // 1. X11 DPMS force on + reset screensaver timer (best-effort across :0 / :1 / $DISPLAY)
    let mut displays = vec![display];
    for fallback in [":0", ":1"] {
        if !displays.iter().any(|d| d == fallback) {
            displays.push(fallback.to_string());
        }
    }
    for disp in &displays {
        let _ = Command::new("xset")
            .args(["-display", disp, "dpms", "force", "on"])
            .env("DISPLAY", disp)
            .env("XAUTHORITY", &xauth)
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .status();
        let _ = Command::new("xset")
            .args(["-display", disp, "s", "reset"])
            .env("DISPLAY", disp)
            .env("XAUTHORITY", &xauth)
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .status();
    }

    // 2. Wayland / GNOME / KDE / Freedesktop D-Bus wake signals
    let dbus_calls: &[(&str, &str, &str, Option<&str>)] = &[
        (
            "org.gnome.ScreenSaver",
            "/org/gnome/ScreenSaver",
            "org.gnome.ScreenSaver.SimulateUserActivity",
            None,
        ),
        (
            "org.gnome.ScreenSaver",
            "/org/gnome/ScreenSaver",
            "org.gnome.ScreenSaver.SetActive",
            Some("boolean:false"),
        ),
        (
            "org.freedesktop.ScreenSaver",
            "/org/freedesktop/ScreenSaver",
            "org.freedesktop.ScreenSaver.SimulateUserActivity",
            None,
        ),
        (
            "org.freedesktop.ScreenSaver",
            "/ScreenSaver",
            "org.freedesktop.ScreenSaver.SimulateUserActivity",
            None,
        ),
    ];
    for (dest, path, method, arg) in dbus_calls {
        let mut cmd = Command::new("dbus-send");
        cmd.args([
            "--session",
            "--type=method_call",
            &format!("--dest={dest}"),
            path,
            method,
        ]);
        if let Some(a) = arg {
            cmd.arg(a);
        }
        let _ = cmd
            .env("DBUS_SESSION_BUS_ADDRESS", &dbus_addr)
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .status();
    }

    // 3. Keep system + idle sleep inhibited briefly while remote client connects (rate-limited to
    //    at most once every 25s and reaped in a lightweight background thread to prevent <defunct> zombies).
    let now_epoch = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0);
    let should_spawn_inhibit = LAST_INHIBIT_EPOCH
        .fetch_update(Ordering::SeqCst, Ordering::SeqCst, |prev| {
            if now_epoch == 0 || prev == 0 || now_epoch.saturating_sub(prev) >= 25 {
                Some(now_epoch.max(1))
            } else {
                None
            }
        })
        .is_ok();
    if should_spawn_inhibit {
        if let Ok(mut child) = Command::new("systemd-inhibit")
            .args([
                "--what=idle:sleep",
                "--who=NodeDeck",
                "--why=Remote desktop wake",
                "--mode=block",
                "sleep",
                &clamped.to_string(),
            ])
            .env("DBUS_SESSION_BUS_ADDRESS", &dbus_addr)
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()
        {
            std::thread::spawn(move || {
                let _ = child.wait();
            });
        }
    }
}

pub fn reload_user_sunshine(start_if_stopped: bool) -> bool {
    let active = Command::new("systemctl")
        .args(["--user", "is-active", "--quiet", "nodedeck-host.service"])
        .status()
        .map(|s| s.success())
        .unwrap_or(false);
    if active {
        return Command::new("systemctl")
            .args(["--user", "restart", "nodedeck-host.service"])
            .status()
            .map(|s| s.success())
            .unwrap_or(false);
    }
    if start_if_stopped {
        return Command::new("systemctl")
            .args(["--user", "start", "nodedeck-host.service"])
            .status()
            .map(|s| s.success())
            .unwrap_or(false);
    }
    false
}

/// Safe remote `activate_host` handler for Linux:
/// 1. Actively wakes X11 / Wayland display & inhibits idle sleep for 30s.
/// 2. Starts `nodedeck-host.service` ONLY if `port` is not already listening (never kills an active stream!).
/// 3. Waits up to 14s until `port` is actually listening before returning `true`.
pub fn activate_user_sunshine(port: u16) -> bool {
    wake_display_and_prevent_sleep(30);
    if is_local_port_open(port) {
        return true;
    }
    let _ = reload_user_sunshine(true);
    wait_until_listening(port, Duration::from_secs(14))
}
