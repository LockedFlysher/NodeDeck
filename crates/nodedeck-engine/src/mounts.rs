//! Cross-platform Remote Folder Mount Manager (SMB / rclone SFTP / gio / net use).
//!
//! Persists mount configurations in `<state_dir>/mounts.json` using a schema compatible
//! with existing macOS `FolderMountConfig` files (camelCase keys with snake_case aliases).

use anyhow::{bail, Context, Result};
use serde::{Deserialize, Serialize};
use std::fs;
use std::path::{Path, PathBuf};
use std::process::Command;

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct FolderMountConfig {
    pub id: String,
    #[serde(default, alias = "host_id")]
    pub host_id: String,
    #[serde(default, alias = "host_alias")]
    pub host_alias: String,
    #[serde(default, alias = "name")]
    pub label: String,
    #[serde(alias = "remote_path")]
    pub remote_path: String,
    #[serde(alias = "local_path")]
    pub local_path: String,
    #[serde(default = "default_true", alias = "auto_mount")]
    pub auto_mount: bool,
    #[serde(default = "default_strategy")]
    pub strategy: String, // "smbFirst" | "smbOnly" | "sftpOnly"
    #[serde(default, alias = "smb_endpoints")]
    pub smb_endpoints: Vec<String>,
    #[serde(default, alias = "smb_share")]
    pub smb_share: Option<String>,
    #[serde(default, alias = "smb_user")]
    pub smb_user: Option<String>,
    #[serde(default, alias = "rclone_fallback_alias")]
    pub rclone_fallback_alias: Option<String>,
}

fn default_true() -> bool {
    true
}

fn default_strategy() -> String {
    "smbFirst".to_string()
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SystemMountEntry {
    pub source: String,
    pub local_path: String,
    pub fs_type: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct MountStatusItem {
    #[serde(flatten)]
    pub config: FolderMountConfig,
    pub mounted: bool,
    pub active_source: String,
    pub active_fs_type: String,
}

pub fn mounts_file_path(state_dir: &Path) -> PathBuf {
    state_dir.join("mounts.json")
}

pub fn load_mount_configs(state_dir: &Path) -> Vec<FolderMountConfig> {
    let path = mounts_file_path(state_dir);
    fs::read_to_string(path)
        .ok()
        .and_then(|raw| serde_json::from_str::<Vec<FolderMountConfig>>(&raw).ok())
        .unwrap_or_default()
}

pub fn save_mount_configs(state_dir: &Path, configs: &[FolderMountConfig]) -> Result<()> {
    fs::create_dir_all(state_dir)?;
    let json = serde_json::to_string_pretty(configs)?;
    fs::write(mounts_file_path(state_dir), json).context("write mounts.json")?;
    Ok(())
}

pub fn expand_tilde(raw: &str) -> String {
    let trimmed = raw.trim();
    if trimmed == "~" {
        return dirs::home_dir()
            .map(|h| h.to_string_lossy().into_owned())
            .unwrap_or_else(|| trimmed.to_string());
    }
    if let Some(rest) = trimmed.strip_prefix("~/") {
        if let Some(h) = dirs::home_dir() {
            return h.join(rest).to_string_lossy().into_owned();
        }
    }
    trimmed.to_string()
}

pub fn find_rclone_executable() -> Option<PathBuf> {
    #[cfg(target_os = "macos")]
    {
        for c in ["/opt/homebrew/bin/rclone", "/usr/local/bin/rclone"] {
            let p = PathBuf::from(c);
            if p.is_file() {
                return Some(p);
            }
        }
        Command::new("/usr/bin/which")
            .arg("rclone")
            .output()
            .ok()
            .filter(|o| o.status.success())
            .map(|o| PathBuf::from(String::from_utf8_lossy(&o.stdout).trim()))
            .filter(|p| p.is_file())
    }
    #[cfg(target_os = "windows")]
    {
        use std::os::windows::process::CommandExt;
        Command::new("where.exe")
            .arg("rclone")
            .creation_flags(0x0800_0000)
            .output()
            .ok()
            .filter(|o| o.status.success())
            .and_then(|o| {
                String::from_utf8_lossy(&o.stdout)
                    .lines()
                    .next()
                    .map(|l| PathBuf::from(l.trim()))
            })
            .filter(|p| p.is_file())
    }
    #[cfg(all(not(target_os = "macos"), not(target_os = "windows")))]
    {
        for c in ["/usr/bin/rclone", "/usr/local/bin/rclone"] {
            let p = PathBuf::from(c);
            if p.is_file() {
                return Some(p);
            }
        }
        Command::new("sh")
            .args(["-c", "command -v rclone"])
            .output()
            .ok()
            .filter(|o| o.status.success())
            .map(|o| PathBuf::from(String::from_utf8_lossy(&o.stdout).trim()))
            .filter(|p| p.is_file())
    }
}

/// Parses BSD/macOS and Linux `mount` stdout lines (`<source> on <local_path> (<fs>, ...)` or
/// `<source> on <local_path> type <fs> (...)`).
pub fn parse_unix_mount_table(output: &str) -> Vec<SystemMountEntry> {
    let mut entries = Vec::new();
    for line in output.lines() {
        let Some(on_pos) = line.find(" on ") else {
            continue;
        };
        let source = line[..on_pos].trim().to_string();
        let rest = &line[on_pos + 4..];

        let (local_path, fs_type) = if let Some(type_pos) = rest.rfind(" type ") {
            let lp = rest[..type_pos].trim().to_string();
            let after_type = rest[type_pos + 6..].trim();
            let fs = after_type
                .split_whitespace()
                .next()
                .unwrap_or("mount")
                .to_string();
            (lp, fs)
        } else if let Some(paren_pos) = rest.rfind(" (") {
            let lp = rest[..paren_pos].trim().to_string();
            let attrs = &rest[paren_pos + 2..];
            let fs = attrs
                .split(',')
                .next()
                .map(|s| s.trim_matches(|c: char| c == ' ' || c == ')'))
                .unwrap_or("mount")
                .to_string();
            (lp, fs)
        } else {
            continue;
        };

        if local_path.is_empty()
            || local_path == "/"
            || local_path == "/dev"
            || local_path.starts_with("/System/")
        {
            continue;
        }
        entries.push(SystemMountEntry {
            source,
            local_path,
            fs_type,
        });
    }
    entries
}

pub fn list_active_system_mounts() -> Vec<SystemMountEntry> {
    #[cfg(target_os = "macos")]
    {
        let out = Command::new("/sbin/mount").output();
        match out {
            Ok(o) if o.status.success() => parse_unix_mount_table(&String::from_utf8_lossy(&o.stdout)),
            _ => Vec::new(),
        }
    }
    #[cfg(target_os = "linux")]
    {
        let out = Command::new("mount").output();
        match out {
            Ok(o) if o.status.success() => parse_unix_mount_table(&String::from_utf8_lossy(&o.stdout)),
            _ => Vec::new(),
        }
    }
    #[cfg(target_os = "windows")]
    {
        use std::os::windows::process::CommandExt;
        let out = Command::new("net.exe")
            .arg("use")
            .creation_flags(0x0800_0000)
            .output();
        let mut entries = Vec::new();
        if let Ok(o) = out {
            let text = String::from_utf8_lossy(&o.stdout);
            for line in text.lines() {
                let toks: Vec<&str> = line.split_whitespace().collect();
                if toks.len() >= 3 && toks[1].ends_with(':') && toks[2].starts_with(r"\\") {
                    entries.push(SystemMountEntry {
                        source: toks[2].to_string(),
                        local_path: toks[1].to_string(),
                        fs_type: "smb".to_string(),
                    });
                }
            }
        }
        entries
    }
    #[cfg(not(any(target_os = "macos", target_os = "linux", target_os = "windows")))]
    {
        Vec::new()
    }
}

pub fn build_mount_statuses(configs: &[FolderMountConfig]) -> Vec<MountStatusItem> {
    let active = list_active_system_mounts();
    configs
        .iter()
        .map(|cfg| {
            let expanded = expand_tilde(&cfg.local_path);
            let normalized = expanded.trim_end_matches(['/', '\\']);
            let hit = active.iter().find(|m| {
                let ml = m.local_path.trim_end_matches(['/', '\\']);
                ml == normalized || m.local_path == expanded
            });
            MountStatusItem {
                config: cfg.clone(),
                mounted: hit.is_some(),
                active_source: hit.map(|h| h.source.clone()).unwrap_or_default(),
                active_fs_type: hit.map(|h| h.fs_type.clone()).unwrap_or_default(),
            }
        })
        .collect()
}

pub fn mount_folder(
    cfg: &FolderMountConfig,
    ssh_host: &str,
    ssh_user: &str,
    ssh_port: u16,
    identity_file: &str,
) -> Result<String> {
    let local_path = expand_tilde(&cfg.local_path);
    if local_path.trim().is_empty() {
        bail!("Local mount path cannot be empty");
    }

    let is_smb_only = cfg.strategy.eq_ignore_ascii_case("smbOnly");
    let has_smb_meta = !cfg.smb_endpoints.is_empty()
        || cfg.smb_share.as_deref().map(|s| !s.is_empty()).unwrap_or(false);
    let prefer_smb = is_smb_only || (!cfg.strategy.eq_ignore_ascii_case("sftpOnly") && has_smb_meta);

    #[cfg(target_os = "macos")]
    {
        fs::create_dir_all(&local_path).context("create local mount point")?;
        if prefer_smb {
            let host = cfg
                .smb_endpoints
                .first()
                .map(|s| s.trim())
                .filter(|s| !s.is_empty())
                .unwrap_or(ssh_host);
            let share = cfg
                .smb_share
                .as_deref()
                .map(|s| s.trim().trim_matches('/'))
                .filter(|s| !s.is_empty())
                .or_else(|| {
                    cfg.remote_path
                        .trim()
                        .trim_matches('/')
                        .rsplit('/')
                        .next()
                        .filter(|s| !s.is_empty())
                })
                .unwrap_or("share");
            let user = cfg
                .smb_user
                .as_deref()
                .map(|s| s.trim())
                .filter(|s| !s.is_empty())
                .unwrap_or(ssh_user);
            let url = if user.is_empty() {
                format!("//{host}/{share}")
            } else {
                format!("//{user}@{host}/{share}")
            };
            let out = Command::new("/sbin/mount_smbfs")
                .args([&url, &local_path])
                .output()
                .context("invoke mount_smbfs")?;
            if out.status.success() {
                return Ok(format!("Mounted SMB {url} at {local_path}"));
            }
            if is_smb_only {
                let err = String::from_utf8_lossy(&out.stderr).trim().to_string();
                bail!("mount_smbfs failed: {err}");
            }
        }

        let rclone = find_rclone_executable()
            .ok_or_else(|| anyhow::anyhow!("rclone not found. Install via `brew install rclone`."))?;
        let remote_spec = format!(":sftp:{}", cfg.remote_path.trim());
        let mut cmd = Command::new(&rclone);
        cmd.args([
            "nfsmount",
            &remote_spec,
            &local_path,
            "--sftp-host",
            ssh_host,
            "--sftp-port",
            &if ssh_port > 0 { ssh_port } else { 22 }.to_string(),
            "--vfs-cache-mode",
            "writes",
            "--daemon",
        ]);
        if !ssh_user.trim().is_empty() {
            cmd.args(["--sftp-user", ssh_user.trim()]);
        }
        if !identity_file.trim().is_empty() {
            cmd.args(["--sftp-key-file", &expand_tilde(identity_file)]);
        }
        let out = cmd.output().context("invoke rclone nfsmount")?;
        if !out.status.success() {
            let err = String::from_utf8_lossy(&out.stderr).trim().to_string();
            bail!("rclone nfsmount failed: {err}");
        }
        return Ok(format!("Mounted SFTP {ssh_host}:{} at {local_path}", cfg.remote_path));
    }

    #[cfg(target_os = "linux")]
    {
        fs::create_dir_all(&local_path).context("create local mount point")?;
        if prefer_smb {
            let host = cfg
                .smb_endpoints
                .first()
                .map(|s| s.trim())
                .filter(|s| !s.is_empty())
                .unwrap_or(ssh_host);
            let share = cfg
                .smb_share
                .as_deref()
                .map(|s| s.trim().trim_matches('/'))
                .filter(|s| !s.is_empty())
                .unwrap_or("share");
            let uri = format!("smb://{host}/{share}");
            match Command::new("gio").args(["mount", &uri]).output() {
                Ok(o) if o.status.success() => return Ok(format!("Mounted {uri} via gio")),
                Ok(o) if is_smb_only => {
                    let err = String::from_utf8_lossy(&o.stderr).trim().to_string();
                    bail!("gio mount {uri} failed: {err}");
                }
                Err(e) if is_smb_only => bail!("gio mount {uri} failed: {e}"),
                _ => {}
            }
        }
        let rclone = find_rclone_executable()
            .ok_or_else(|| anyhow::anyhow!("rclone not found. Install rclone to mount remote folders."))?;
        let remote_spec = format!(":sftp:{}", cfg.remote_path.trim());
        let mut cmd = Command::new(&rclone);
        cmd.args([
            "mount",
            &remote_spec,
            &local_path,
            "--sftp-host",
            ssh_host,
            "--sftp-port",
            &if ssh_port > 0 { ssh_port } else { 22 }.to_string(),
            "--vfs-cache-mode",
            "writes",
            "--daemon",
        ]);
        if !ssh_user.trim().is_empty() {
            cmd.args(["--sftp-user", ssh_user.trim()]);
        }
        if !identity_file.trim().is_empty() {
            cmd.args(["--sftp-key-file", &expand_tilde(identity_file)]);
        }
        let out = cmd.output().context("invoke rclone mount")?;
        if !out.status.success() {
            let err = String::from_utf8_lossy(&out.stderr).trim().to_string();
            bail!("rclone mount failed: {err}");
        }
        return Ok(format!("Mounted SFTP {ssh_host}:{} at {local_path}", cfg.remote_path));
    }

    #[cfg(target_os = "windows")]
    {
        use std::os::windows::process::CommandExt;
        const CREATE_NO_WINDOW: u32 = 0x0800_0000;
        if prefer_smb {
            let host = cfg
                .smb_endpoints
                .first()
                .map(|s| s.trim())
                .filter(|s| !s.is_empty())
                .unwrap_or(ssh_host);
            let share = cfg
                .smb_share
                .as_deref()
                .map(|s| s.trim().trim_matches(['/', '\\']))
                .filter(|s| !s.is_empty())
                .unwrap_or("share");
            let unc = format!(r"\\{host}\{share}");
            let out = Command::new("net.exe")
                .args(["use", &local_path, &unc])
                .creation_flags(CREATE_NO_WINDOW)
                .output()
                .context("invoke net use")?;
            if out.status.success() {
                return Ok(format!("Mounted {unc} on {local_path}"));
            }
            if cfg.strategy.eq_ignore_ascii_case("smbOnly") {
                let err = String::from_utf8_lossy(&out.stderr).trim().to_string();
                bail!("net use failed: {err}");
            }
        }
        let rclone = find_rclone_executable()
            .ok_or_else(|| anyhow::anyhow!("rclone.exe not found in PATH"))?;
        let remote_spec = format!(":sftp:{}", cfg.remote_path.trim());
        let mut cmd = Command::new(&rclone);
        cmd.args([
            "mount",
            &remote_spec,
            &local_path,
            "--sftp-host",
            ssh_host,
            "--sftp-port",
            &if ssh_port > 0 { ssh_port } else { 22 }.to_string(),
            "--vfs-cache-mode",
            "writes",
        ])
        .creation_flags(CREATE_NO_WINDOW)
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::null())
        .stderr(std::process::Stdio::null());
        if !ssh_user.trim().is_empty() {
            cmd.args(["--sftp-user", ssh_user.trim()]);
        }
        if !identity_file.trim().is_empty() {
            cmd.args(["--sftp-key-file", &expand_tilde(identity_file)]);
        }
        cmd.spawn().context("spawn rclone mount")?;
        return Ok(format!("Mounting SFTP {ssh_host}:{} on {local_path}", cfg.remote_path));
    }

    #[cfg(not(any(target_os = "macos", target_os = "linux", target_os = "windows")))]
    {
        let _ = (prefer_smb, ssh_host, ssh_user, ssh_port, identity_file);
        bail!("Folder mounting is not supported on this platform")
    }
}

pub fn unmount_folder(local_path_raw: &str) -> Result<String> {
    let local_path = expand_tilde(local_path_raw);
    if local_path.trim().is_empty() {
        bail!("Local mount path cannot be empty");
    }

    #[cfg(target_os = "macos")]
    {
        let ok = Command::new("/sbin/umount")
            .arg(&local_path)
            .status()
            .map(|s| s.success())
            .unwrap_or(false)
            || Command::new("/usr/sbin/diskutil")
                .args(["unmount", "force", &local_path])
                .status()
                .map(|s| s.success())
                .unwrap_or(false)
            || Command::new("/sbin/umount")
                .args(["-f", &local_path])
                .status()
                .map(|s| s.success())
                .unwrap_or(false);
        let _ = Command::new("/usr/bin/pkill")
            .args(["-f", &format!("rclone.*{local_path}")])
            .stdin(std::process::Stdio::null())
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::null())
            .status();
        if ok {
            return Ok(format!("Unmounted {local_path}"));
        }
        bail!("Failed to unmount {local_path}");
    }

    #[cfg(target_os = "linux")]
    {
        let ok = Command::new("fusermount")
            .args(["-u", &local_path])
            .status()
            .map(|s| s.success())
            .unwrap_or(false)
            || Command::new("umount")
                .arg(&local_path)
                .status()
                .map(|s| s.success())
                .unwrap_or(false)
            || Command::new("gio")
                .args(["mount", "-u", &local_path])
                .status()
                .map(|s| s.success())
                .unwrap_or(false);
        if ok {
            return Ok(format!("Unmounted {local_path}"));
        }
        bail!("Failed to unmount {local_path}");
    }

    #[cfg(target_os = "windows")]
    {
        use std::os::windows::process::CommandExt;
        const CREATE_NO_WINDOW: u32 = 0x0800_0000;
        let _ = Command::new("net.exe")
            .args(["use", &local_path, "/delete", "/yes"])
            .creation_flags(CREATE_NO_WINDOW)
            .status();
        Ok(format!("Unmounted {local_path}"))
    }

    #[cfg(not(any(target_os = "macos", target_os = "linux", target_os = "windows")))]
    {
        bail!("Folder unmounting is not supported on this platform")
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_macos_and_linux_mount_table_outputs() {
        let mac_sample = "\
/dev/disk3s1s1 on / (apfs, sealed, local, read-only, journaled)
//alice@10.144.0.5/projects on /Users/alice/Mounts/gpu (smbfs, nodev, nosuid, mounted by alice)
localhost:/ on /Users/alice/Mounts/ml (nfs, nodev, nosuid, synchronous)
";
        let entries = parse_unix_mount_table(mac_sample);
        assert_eq!(entries.len(), 2);
        assert_eq!(entries[0].local_path, "/Users/alice/Mounts/gpu");
        assert_eq!(entries[0].fs_type, "smbfs");
        assert_eq!(entries[1].local_path, "/Users/alice/Mounts/ml");
        assert_eq!(entries[1].fs_type, "nfs");

        let linux_sample = "\
/dev/nvme0n1p2 on / type ext4 (rw,relatime)
:sftp:/data on /home/alice/mnt/data type fuse.rclone (rw,nosuid,nodev)
";
        let l_entries = parse_unix_mount_table(linux_sample);
        assert_eq!(l_entries.len(), 1);
        assert_eq!(l_entries[0].local_path, "/home/alice/mnt/data");
        assert_eq!(l_entries[0].fs_type, "fuse.rclone");
    }

    #[test]
    fn roundtrips_mounts_json_with_camel_and_snake_case_compatibility() {
        let dir = std::env::temp_dir().join(format!("nd-mounts-test-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        let cfg = FolderMountConfig {
            id: "m1".into(),
            host_id: "host-gpu-1".into(),
            host_alias: "gpu-box".into(),
            label: "Projects".into(),
            remote_path: "/home/dev/projects".into(),
            local_path: "~/Mounts/projects".into(),
            auto_mount: true,
            strategy: "smbFirst".into(),
            smb_endpoints: vec!["10.144.0.5".into()],
            smb_share: Some("projects".into()),
            smb_user: Some("dev".into()),
            rclone_fallback_alias: None,
        };
        save_mount_configs(&dir, &[cfg.clone()]).unwrap();
        let loaded = load_mount_configs(&dir);
        assert_eq!(loaded, vec![cfg]);

        // Also accepts snake_case payloads from REST/Flutter clients (including `host_id` and `name`)
        let snake_json = r#"{
            "id": "m2",
            "host_id": "host-mac-2",
            "host_alias": "mac-mini",
            "name": "Data",
            "remote_path": "/Volumes/Data",
            "local_path": "/tmp/data",
            "auto_mount": false
        }"#;
        let parsed: FolderMountConfig = serde_json::from_str(snake_json).unwrap();
        assert_eq!(parsed.host_id, "host-mac-2");
        assert_eq!(parsed.host_alias, "mac-mini");
        assert_eq!(parsed.label, "Data");
        assert!(!parsed.auto_mount);

        let _ = fs::remove_dir_all(&dir);
    }
}
