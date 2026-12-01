use std::path::{Path, PathBuf};
use std::process::Command;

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
        std::thread::sleep(std::time::Duration::from_millis(450));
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

pub fn stop_local_sunshine() -> bool {
    let mut kill = Command::new("taskkill");
    kill.args(["/F", "/IM", "sunshine.exe", "/IM", "nodedeck-host.exe"]);
    #[cfg(target_os = "windows")]
    kill.creation_flags(CREATE_NO_WINDOW);
    kill.status().map(|s| s.success()).unwrap_or(false)
}
