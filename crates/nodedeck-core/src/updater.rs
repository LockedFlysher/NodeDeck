use anyhow::{anyhow, bail, Context, Result};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::collections::HashMap;
use std::fs::{self, File};
use std::io::Write;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

pub const REPO_OWNER: &str = "LockedFlysher";
pub const REPO_NAME: &str = "NodeDeck";
pub const CURRENT_VERSION: &str = env!("CARGO_PKG_VERSION");

pub const REMOTE_UPDATE_TRIGGER_FILE: &str = "remote-update-trigger.json";
pub const REMOTE_UPDATE_STATUS_FILE: &str = "remote-update-status.json";
const REMOTE_UPDATE_TRIGGER_MAX_AGE_SECS: i64 = 120;
const REMOTE_UPDATE_STATUS_MAX_AGE_SECS: i64 = 180;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum UpdateInstallMode {
    Interactive,
    Unattended,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct RemoteUpdateTrigger {
    pub action: String,
    pub requested_at: i64,
    pub nonce: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct RemoteUpdateStatusEnvelope {
    updated_at: i64,
    snapshot: UpdateSnapshot,
}

pub fn current_platform_slug() -> &'static str {
    if cfg!(target_os = "windows") {
        "windows"
    } else if cfg!(target_os = "macos") {
        "macos"
    } else if cfg!(target_os = "android") {
        "android"
    } else if cfg!(target_os = "ios") {
        "ios"
    } else {
        "linux"
    }
}

fn unix_now_secs() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs() as i64)
        .unwrap_or(0)
}

#[cfg(target_os = "linux")]
fn is_unix_root() -> bool {
    fs::read_to_string("/proc/self/status")
        .ok()
        .and_then(|txt| {
            txt.lines().find_map(|line| {
                line.strip_prefix("Uid:").and_then(|rest| {
                    let mut cols = rest.split_whitespace();
                    let _real = cols.next()?;
                    let eff = cols.next()?;
                    Some(eff == "0")
                })
            })
        })
        .unwrap_or(false)
}

#[cfg(target_os = "macos")]
fn macos_target_app_bundle() -> PathBuf {
    std::env::current_exe()
        .ok()
        .and_then(|exe| {
            let mut cur = exe.as_path();
            while let Some(parent) = cur.parent() {
                if parent.extension().and_then(|e| e.to_str()) == Some("app") {
                    return Some(parent.to_path_buf());
                }
                cur = parent;
            }
            None
        })
        .unwrap_or_else(|| PathBuf::from("/Applications/NodeDeck.app"))
}

#[cfg(target_os = "macos")]
fn is_dir_writable(dir: &Path) -> bool {
    let probe = dir.join(format!(".nodedeck-write-probe-{}", std::process::id()));
    match fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .open(&probe)
    {
        Ok(_) => {
            let _ = fs::remove_file(&probe);
            true
        }
        Err(_) => false,
    }
}

#[cfg(target_os = "windows")]
fn is_windows_privileged() -> bool {
    let user = std::env::var("USERNAME").unwrap_or_default();
    if user.eq_ignore_ascii_case("SYSTEM") {
        return true;
    }
    let pf = std::env::var("ProgramFiles").unwrap_or_else(|_| r"C:\Program Files".to_string());
    let dir = PathBuf::from(pf).join("NodeDeck");
    if dir.is_dir() {
        let probe = dir.join(format!(".nodedeck-write-probe-{}", std::process::id()));
        if fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .open(&probe)
            .is_ok()
        {
            let _ = fs::remove_file(&probe);
            return true;
        }
    }
    false
}

/// Returns true when the current process can install an official NodeDeck update
/// silently without prompting the user for admin/UAC/pkexec credentials.
pub fn is_privileged_updater_process() -> bool {
    #[cfg(target_os = "linux")]
    {
        is_unix_root()
    }
    #[cfg(target_os = "macos")]
    {
        let target = macos_target_app_bundle();
        let parent = target.parent().unwrap_or_else(|| Path::new("/Applications"));
        is_dir_writable(parent)
    }
    #[cfg(target_os = "windows")]
    {
        is_windows_privileged()
    }
    #[cfg(any(target_os = "android", target_os = "ios"))]
    {
        false
    }
}

pub fn write_remote_update_trigger(state_dir: &Path) -> Result<RemoteUpdateTrigger> {
    fs::create_dir_all(state_dir).context("create state_dir for remote update trigger")?;
    let now = unix_now_secs();
    let trigger = RemoteUpdateTrigger {
        action: "install_latest".to_string(),
        requested_at: now,
        nonce: format!("{}-{}-{}", std::process::id(), now, SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.subsec_nanos()).unwrap_or(0)),
    };
    let path = state_dir.join(REMOTE_UPDATE_TRIGGER_FILE);
    let tmp = state_dir.join(format!("{REMOTE_UPDATE_TRIGGER_FILE}.tmp.{}", std::process::id()));
    let bytes = serde_json::to_vec(&trigger)?;
    fs::write(&tmp, bytes).context("write remote update trigger temp file")?;
    #[cfg(windows)]
    {
        let _ = fs::remove_file(&path);
    }
    fs::rename(&tmp, &path).context("rename remote update trigger atomically")?;
    Ok(trigger)
}

pub fn take_remote_update_trigger(state_dir: &Path) -> Option<RemoteUpdateTrigger> {
    let path = state_dir.join(REMOTE_UPDATE_TRIGGER_FILE);
    let raw = fs::read_to_string(&path).ok()?;
    let _ = fs::remove_file(&path);
    let trigger: RemoteUpdateTrigger = serde_json::from_str(&raw).ok()?;
    if trigger.action != "install_latest" {
        return None;
    }
    let age = unix_now_secs().saturating_sub(trigger.requested_at);
    if !(0..=REMOTE_UPDATE_TRIGGER_MAX_AGE_SECS).contains(&age) {
        return None;
    }
    Some(trigger)
}

pub fn write_remote_update_status(state_dir: &Path, snap: &UpdateSnapshot) -> Result<()> {
    fs::create_dir_all(state_dir).context("create state_dir for remote update status")?;
    let env = RemoteUpdateStatusEnvelope {
        updated_at: unix_now_secs(),
        snapshot: snap.clone(),
    };
    let path = state_dir.join(REMOTE_UPDATE_STATUS_FILE);
    let tmp = state_dir.join(format!("{REMOTE_UPDATE_STATUS_FILE}.tmp.{}", std::process::id()));
    fs::write(&tmp, serde_json::to_vec(&env)?).context("write remote update status temp file")?;
    #[cfg(windows)]
    {
        let _ = fs::remove_file(&path);
    }
    fs::rename(&tmp, &path).context("rename remote update status atomically")?;
    Ok(())
}

pub fn read_remote_update_status(state_dir: &Path) -> Option<UpdateSnapshot> {
    let path = state_dir.join(REMOTE_UPDATE_STATUS_FILE);
    let raw = fs::read_to_string(&path).ok()?;
    let env: RemoteUpdateStatusEnvelope = serde_json::from_str(&raw).ok()?;
    let age = unix_now_secs().saturating_sub(env.updated_at);
    if !(0..=REMOTE_UPDATE_STATUS_MAX_AGE_SECS).contains(&age) {
        return None;
    }
    Some(env.snapshot)
}

#[derive(Debug, Clone, Deserialize)]
pub struct GhAsset {
    pub name: String,
    pub size: u64,
    pub browser_download_url: String,
}

#[derive(Debug, Clone, Deserialize)]
struct GhRelease {
    tag_name: String,
    #[serde(default)]
    name: Option<String>,
    #[serde(default)]
    body: Option<String>,
    html_url: String,
    #[serde(default)]
    draft: bool,
    #[serde(default)]
    assets: Vec<GhAsset>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct UpdateSnapshot {
    pub current_version: String,
    pub latest_version: String,
    pub has_update: bool,
    pub state: String, // "idle" | "checking" | "up_to_date" | "available" | "downloading" | "verifying" | "ready_to_install" | "installing" | "error"
    pub release_title: String,
    pub release_notes: String,
    pub release_url: String,
    pub asset_name: String,
    pub download_url: String,
    pub expected_sha256: String,
    pub bytes_received: u64,
    pub total_bytes: u64,
    pub message: String,
    #[serde(default)]
    pub downloaded_path: String,
    #[serde(default)]
    pub platform: String,
    #[serde(default)]
    pub privileged_updater: bool,
}

impl Default for UpdateSnapshot {
    fn default() -> Self {
        Self {
            current_version: normalize_version(CURRENT_VERSION),
            latest_version: String::new(),
            has_update: false,
            state: "idle".to_string(),
            release_title: String::new(),
            release_notes: String::new(),
            release_url: format!("https://github.com/{REPO_OWNER}/{REPO_NAME}/releases/latest"),
            asset_name: String::new(),
            download_url: String::new(),
            expected_sha256: String::new(),
            bytes_received: 0,
            total_bytes: 0,
            message: String::new(),
            downloaded_path: String::new(),
            platform: current_platform_slug().to_string(),
            privileged_updater: is_privileged_updater_process(),
        }
    }
}

pub fn normalize_version(raw: &str) -> String {
    raw.trim()
        .trim_start_matches(|c| c == 'v' || c == 'V')
        .to_string()
}

pub fn parse_version_components(raw: &str) -> Vec<u64> {
    let base = normalize_version(raw);
    let core = base.split('-').next().unwrap_or("");
    core.split('.')
        .filter(|p| !p.is_empty())
        .map(|p| p.parse::<u64>().unwrap_or(0))
        .collect()
}

pub fn is_newer_version(candidate: &str, current: &str) -> bool {
    let a = parse_version_components(candidate);
    let b = parse_version_components(current);
    if a.is_empty() || b.is_empty() {
        return false;
    }
    let n = a.len().max(b.len());
    for i in 0..n {
        let av = *a.get(i).unwrap_or(&0);
        let bv = *b.get(i).unwrap_or(&0);
        if av != bv {
            return av > bv;
        }
    }
    false
}

pub fn parse_sha256_sums(text: &str) -> HashMap<String, String> {
    let mut map = HashMap::new();
    for line in text.lines() {
        let trimmed = line.trim();
        if trimmed.is_empty() || trimmed.starts_with('#') {
            continue;
        }
        let mut parts = trimmed.splitn(2, char::is_whitespace);
        let Some(hash) = parts.next() else { continue };
        let Some(rest) = parts.next() else { continue };
        let hash_lc = hash.trim().to_ascii_lowercase();
        let fname = rest.trim().trim_start_matches('*');
        if hash_lc.len() == 64 && !fname.is_empty() {
            map.insert(fname.to_string(), hash_lc);
        }
    }
    map
}

pub fn select_platform_asset<'a>(assets: &'a [GhAsset], platform: &str) -> Option<&'a GhAsset> {
    if platform.eq_ignore_ascii_case("windows") {
        assets
            .iter()
            .find(|a| {
                let n = a.name.to_ascii_lowercase();
                n.starts_with("nodedeck-windows") && n.ends_with(".msi")
            })
            .or_else(|| {
                assets
                    .iter()
                    .find(|a| a.name.to_ascii_lowercase().ends_with(".msi"))
            })
    } else if platform.eq_ignore_ascii_case("macos") {
        assets
            .iter()
            .find(|a| {
                let n = a.name.to_ascii_lowercase();
                n.starts_with("nodedeck-macos-arm64") && n.ends_with(".zip")
            })
            .or_else(|| {
                assets.iter().find(|a| {
                    let n = a.name.to_ascii_lowercase();
                    n.starts_with("nodedeck-macos") && n.ends_with(".zip")
                })
            })
    } else if platform.eq_ignore_ascii_case("android") {
        assets
            .iter()
            .find(|a| {
                let n = a.name.to_ascii_lowercase();
                n.starts_with("nodedeck-android-arm64") && n.ends_with(".apk")
            })
            .or_else(|| {
                assets.iter().find(|a| {
                    let n = a.name.to_ascii_lowercase();
                    n.starts_with("nodedeck-android") && n.ends_with(".apk")
                })
            })
            .or_else(|| {
                assets
                    .iter()
                    .find(|a| a.name.to_ascii_lowercase().ends_with(".apk"))
            })
    } else if platform.eq_ignore_ascii_case("ios") {
        assets
            .iter()
            .find(|a| {
                let n = a.name.to_ascii_lowercase();
                n.starts_with("nodedeck-ios-arm64") && n.ends_with(".ipa")
            })
            .or_else(|| {
                assets
                    .iter()
                    .find(|a| a.name.to_ascii_lowercase().ends_with(".ipa"))
            })
    } else {
        assets
            .iter()
            .find(|a| {
                let n = a.name.to_ascii_lowercase();
                n.starts_with("nodedeck_") && n.ends_with("_amd64.deb")
            })
            .or_else(|| {
                assets
                    .iter()
                    .find(|a| a.name.to_ascii_lowercase().ends_with(".deb"))
            })
    }
}

pub struct UpdateManager {
    http: reqwest::Client,
    snapshot: Mutex<UpdateSnapshot>,
    cancel_flag: AtomicBool,
}

impl UpdateManager {
    pub fn new() -> Arc<Self> {
        let http = reqwest::Client::builder()
            .connect_timeout(Duration::from_secs(10))
            .timeout(Duration::from_secs(1800))
            .user_agent(format!("NodeDeck/{}", normalize_version(CURRENT_VERSION)))
            .build()
            .unwrap_or_else(|_| reqwest::Client::new());
        Arc::new(Self {
            http,
            snapshot: Mutex::new(UpdateSnapshot::default()),
            cancel_flag: AtomicBool::new(false),
        })
    }

    pub fn snapshot(&self) -> UpdateSnapshot {
        self.snapshot.lock().unwrap().clone()
    }

    pub fn cancel_download(&self) {
        self.cancel_flag.store(true, Ordering::SeqCst);
    }

    fn gh_mirror_urls(url: &str) -> Vec<String> {
        if url.starts_with("https://github.com/") {
            vec![
                url.to_string(),
                format!("https://edgeone.gh-proxy.com/{url}"),
                format!("https://hk.gh-proxy.com/{url}"),
                format!("https://gh-proxy.org/{url}"),
            ]
        } else {
            vec![url.to_string()]
        }
    }

    async fn fetch_text_with_mirrors(&self, url: &str, timeout_secs: u64) -> Option<String> {
        for cand in Self::gh_mirror_urls(url) {
            if let Ok(r) = self
                .http
                .get(&cand)
                .timeout(Duration::from_secs(timeout_secs))
                .send()
                .await
            {
                if r.status().is_success() {
                    if let Ok(txt) = r.text().await {
                        if !txt.trim().is_empty() {
                            return Some(txt);
                        }
                    }
                }
            }
        }
        None
    }

    /// Rate-limit-free fallback when `api.github.com` returns HTTP 403/429 or is blocked in China.
    /// Follows `github.com/<owner>/<repo>/releases/latest` -> `/releases/tag/<tag>`
    /// (with China mirror fallback) and reads `SHA256SUMS.txt` to reconstruct the exact asset list.
    async fn fetch_latest_release_via_web_redirect(&self) -> Result<GhRelease> {
        let latest_url = format!("https://github.com/{REPO_OWNER}/{REPO_NAME}/releases/latest");
        let mut tag_name = String::new();
        let mut final_url = latest_url.clone();
        let mut last_err = String::from("redirect probe failed");
        for cand in Self::gh_mirror_urls(&latest_url) {
            match self
                .http
                .get(&cand)
                .timeout(Duration::from_secs(10))
                .send()
                .await
            {
                Ok(resp) => {
                    let resolved = resp.url().to_string();
                    if let Some(tag) = resolved
                        .split("/releases/tag/")
                        .nth(1)
                        .map(|s| s.split(['?', '#']).next().unwrap_or("").trim().to_string())
                        .filter(|s| !s.is_empty())
                    {
                        tag_name = tag;
                        final_url = format!("https://github.com/{REPO_OWNER}/{REPO_NAME}/releases/tag/{tag_name}");
                        break;
                    }
                    last_err = format!("no tag in redirect URL: {resolved}");
                }
                Err(e) => {
                    last_err = e.to_string();
                }
            }
        }
        if tag_name.is_empty() {
            bail!("Could not resolve latest release tag ({last_err})");
        }

        let ver = normalize_version(&tag_name);
        let dl_base = format!("https://github.com/{REPO_OWNER}/{REPO_NAME}/releases/download/{tag_name}");
        let sums_url = format!("{dl_base}/SHA256SUMS.txt");

        let mut assets: Vec<GhAsset> = Vec::new();
        if let Some(text) = self.fetch_text_with_mirrors(&sums_url, 10).await {
            for line in text.lines() {
                let parts: Vec<&str> = line.split_whitespace().collect();
                if parts.len() >= 2 {
                    let name = parts[1].trim_start_matches('*').trim().to_string();
                    if !name.is_empty() {
                        assets.push(GhAsset {
                            browser_download_url: format!("{dl_base}/{name}"),
                            name,
                            size: 0,
                        });
                    }
                }
            }
            if !assets.is_empty() {
                assets.push(GhAsset {
                    name: "SHA256SUMS.txt".to_string(),
                    size: 0,
                    browser_download_url: sums_url,
                });
            }
        }
        // Always include standard release asset names as fallback if SHA256SUMS.txt was absent.
        if assets.is_empty() {
            for name in [
                format!("NodeDeck-macos-arm64-v{ver}.zip"),
                format!("NodeDeck-windows-x86_64-v{ver}.msi"),
                format!("NodeDeck-windows-x64-v{ver}.zip"),
                format!("nodedeck_{ver}_amd64.deb"),
                format!("NodeDeck-android-arm64-v{ver}.apk"),
                format!("NodeDeck-ios-arm64-v{ver}.ipa"),
            ] {
                assets.push(GhAsset {
                    browser_download_url: format!("{dl_base}/{name}"),
                    name,
                    size: 0,
                });
            }
        }

        Ok(GhRelease {
            tag_name: tag_name.clone(),
            name: Some(format!("NodeDeck {tag_name}")),
            body: None,
            html_url: final_url,
            draft: false,
            assets,
        })
    }

    pub async fn check_latest(&self, user_initiated: bool) -> Result<UpdateSnapshot> {
        {
            let mut s = self.snapshot.lock().unwrap();
            if matches!(s.state.as_str(), "downloading" | "verifying" | "installing") {
                return Ok(s.clone());
            }
            if user_initiated || s.state == "idle" {
                s.state = "checking".to_string();
                s.message.clear();
            }
        }

        let api_url = format!("https://api.github.com/repos/{REPO_OWNER}/{REPO_NAME}/releases/latest");
        let release: GhRelease = match self
            .http
            .get(&api_url)
            .header("Accept", "application/vnd.github+json")
            .timeout(Duration::from_secs(15))
            .send()
            .await
        {
            Ok(resp) if resp.status().is_success() => {
                resp.json().await.context("parse GitHub Release JSON")?
            }
            Ok(resp) => {
                let status_code = resp.status().as_u16();
                // GitHub unauthenticated API often returns HTTP 403/429 on shared/NAT IPs.
                // Fall back to the rate-limit-free web redirect + SHA256SUMS.txt manifest.
                match self.fetch_latest_release_via_web_redirect().await {
                    Ok(rel) => rel,
                    Err(_) => {
                        let msg = format!("GitHub Releases API returned HTTP {status_code}");
                        let mut s = self.snapshot.lock().unwrap();
                        if user_initiated {
                            s.state = "error".to_string();
                            s.message = msg.clone();
                        } else if s.state == "checking" {
                            s.state = "idle".to_string();
                        }
                        bail!(msg);
                    }
                }
            }
            Err(e) => match self.fetch_latest_release_via_web_redirect().await {
                Ok(rel) => rel,
                Err(_) => {
                    let msg = format!("Unable to reach GitHub Releases: {e}");
                    let mut s = self.snapshot.lock().unwrap();
                    if user_initiated {
                        s.state = "error".to_string();
                        s.message = msg.clone();
                    } else if s.state == "checking" {
                        s.state = "idle".to_string();
                    }
                    return Err(anyhow!(msg));
                }
            },
        };
        if release.draft {
            let mut s = self.snapshot.lock().unwrap();
            s.state = "up_to_date".to_string();
            s.has_update = false;
            return Ok(s.clone());
        }

        let current = normalize_version(CURRENT_VERSION);
        let latest = normalize_version(&release.tag_name);
        if !is_newer_version(&latest, &current) {
            let mut s = self.snapshot.lock().unwrap();
            s.current_version = current;
            s.latest_version = latest;
            s.has_update = false;
            s.state = "up_to_date".to_string();
            s.release_url = release.html_url;
            s.message.clear();
            return Ok(s.clone());
        }

        let platform = current_platform_slug();
        let Some(asset) = select_platform_asset(&release.assets, platform) else {
            let msg = format!("No compatible {platform} package found in v{latest}.");
            let mut s = self.snapshot.lock().unwrap();
            if user_initiated {
                s.state = "error".to_string();
                s.message = msg.clone();
            } else {
                s.state = "idle".to_string();
            }
            bail!(msg);
        };

        let mut expected_sha = String::new();
        if let Some(sums_asset) = release
            .assets
            .iter()
            .find(|a| a.name.eq_ignore_ascii_case("SHA256SUMS.txt"))
        {
            if let Some(txt) = self
                .fetch_text_with_mirrors(&sums_asset.browser_download_url, 8)
                .await
            {
                if let Some(h) = parse_sha256_sums(&txt).get(&asset.name) {
                    expected_sha = h.clone();
                }
            }
        }

        let mut s = self.snapshot.lock().unwrap();
        s.current_version = current;
        s.latest_version = latest.clone();
        s.has_update = true;
        s.state = "available".to_string();
        s.release_title = release
            .name
            .filter(|n| !n.trim().is_empty())
            .unwrap_or_else(|| format!("NodeDeck v{latest}"));
        s.release_notes = release.body.unwrap_or_default();
        s.release_url = release.html_url;
        s.asset_name = asset.name.clone();
        s.download_url = asset.browser_download_url.clone();
        s.expected_sha256 = expected_sha;
        s.bytes_received = 0;
        s.total_bytes = asset.size;
        s.message.clear();
        s.platform = platform.to_string();
        s.privileged_updater = is_privileged_updater_process();
        Ok(s.clone())
    }

    pub async fn start_download_and_install(
        self: &Arc<Self>,
        on_request_quit: impl Fn() + Send + Sync + 'static,
    ) -> Result<()> {
        self.start_download_and_install_with_mode(UpdateInstallMode::Interactive, on_request_quit)
            .await
    }

    pub async fn start_download_and_install_with_mode(
        self: &Arc<Self>,
        mode: UpdateInstallMode,
        on_request_quit: impl Fn() + Send + Sync + 'static,
    ) -> Result<()> {
        let info = {
            let mut s = self.snapshot.lock().unwrap();
            if !s.has_update || s.download_url.is_empty() {
                bail!("No pending update available.");
            }
            if matches!(s.state.as_str(), "downloading" | "verifying" | "installing") {
                return Ok(());
            }
            s.state = "downloading".to_string();
            s.bytes_received = 0;
            s.downloaded_path.clear();
            s.message.clear();
            s.platform = current_platform_slug().to_string();
            s.privileged_updater = is_privileged_updater_process();
            s.clone()
        };

        self.cancel_flag.store(false, Ordering::SeqCst);
        let mgr = Arc::clone(self);
        tokio::spawn(async move {
            if let Err(err) = mgr
                .run_download_and_install_inner(info, mode, on_request_quit)
                .await
            {
                let mut s = mgr.snapshot.lock().unwrap();
                if mgr.cancel_flag.load(Ordering::SeqCst) {
                    s.state = "available".to_string();
                    s.bytes_received = 0;
                    s.message.clear();
                } else {
                    s.state = "error".to_string();
                    s.message = err.to_string();
                }
            }
        });
        Ok(())
    }

    async fn run_download_and_install_inner(
        &self,
        info: UpdateSnapshot,
        mode: UpdateInstallMode,
        on_request_quit: impl Fn() + Send + Sync + 'static,
    ) -> Result<()> {
        let base_dir = std::env::var_os("NODEDECK_UPDATE_DIR")
            .filter(|v| !v.is_empty())
            .map(PathBuf::from)
            .unwrap_or_else(std::env::temp_dir);
        let work_dir_name = format!("nodedeck-update-{}", info.latest_version);
        cleanup_stale_update_dirs(&base_dir, &work_dir_name);
        let work_dir = base_dir.join(&work_dir_name);
        fs::create_dir_all(&work_dir).context("create update staging directory")?;
        let pkg_path = work_dir.join(&info.asset_name);

        let download_candidates = Self::gh_mirror_urls(&info.download_url);

        let mut actual_sha = String::new();
        let mut download_ok = false;
        let mut last_dl_err = String::new();
        for url in &download_candidates {
            if self.cancel_flag.load(Ordering::SeqCst) {
                let _ = fs::remove_file(&pkg_path);
                bail!("cancelled");
            }
            let send_fut = self.http.get(url).send();
            let resp = match tokio::time::timeout(Duration::from_secs(15), send_fut).await {
                Ok(Ok(r)) if r.status().is_success() => r,
                Ok(Ok(r)) => {
                    last_dl_err = format!("HTTP {}", r.status().as_u16());
                    continue;
                }
                Ok(Err(e)) => {
                    last_dl_err = e.to_string();
                    continue;
                }
                Err(_) => {
                    last_dl_err = "connect/header timeout".to_string();
                    continue;
                }
            };
            let mut resp = resp;
            let total = resp.content_length().unwrap_or(info.total_bytes);
            {
                let mut s = self.snapshot.lock().unwrap();
                s.bytes_received = 0;
                if total > 0 {
                    s.total_bytes = total;
                }
            }

            let mut file = File::create(&pkg_path).context("create temp package file")?;
            let mut hasher = Sha256::new();
            let mut received: u64 = 0;
            let mut stream_ok = true;

            loop {
                match tokio::time::timeout(Duration::from_secs(30), resp.chunk()).await {
                    Ok(Ok(Some(chunk))) => {
                        if self.cancel_flag.load(Ordering::SeqCst) {
                            drop(file);
                            let _ = fs::remove_file(&pkg_path);
                            bail!("cancelled");
                        }
                        file.write_all(&chunk).context("write update chunk")?;
                        hasher.update(&chunk);
                        received += chunk.len() as u64;
                        let mut s = self.snapshot.lock().unwrap();
                        s.bytes_received = received;
                    }
                    Ok(Ok(None)) => break,
                    Ok(Err(e)) => {
                        last_dl_err = format!("read chunk: {e}");
                        stream_ok = false;
                        break;
                    }
                    Err(_) => {
                        last_dl_err = "chunk read stalled".to_string();
                        stream_ok = false;
                        break;
                    }
                }
            }
            file.flush()?;
            drop(file);
            if !stream_ok {
                let _ = fs::remove_file(&pkg_path);
                continue;
            }
            let digest = hasher.finalize();
            let candidate_sha: String = digest.iter().map(|b| format!("{b:02x}")).collect();
            if info.expected_sha256.is_empty() {
                last_dl_err = "Refusing unverified update package: missing SHA256SUMS.txt checksum".to_string();
                let _ = fs::remove_file(&pkg_path);
                break;
            }
            if !candidate_sha.eq_ignore_ascii_case(&info.expected_sha256) {
                last_dl_err = format!(
                    "SHA-256 verification failed (expected {}..., got {}...)",
                    &info.expected_sha256[..info.expected_sha256.len().min(12)],
                    &candidate_sha[..candidate_sha.len().min(12)]
                );
                let _ = fs::remove_file(&pkg_path);
                continue;
            }
            actual_sha = candidate_sha;
            download_ok = true;
            break;
        }
        if !download_ok {
            bail!("Download failed ({last_dl_err})");
        }
        {
            let mut s = self.snapshot.lock().unwrap();
            s.state = "verifying".to_string();
        }
        let _ = actual_sha;

        {
            let mut s = self.snapshot.lock().unwrap();
            s.downloaded_path = pkg_path.to_string_lossy().to_string();
            if cfg!(target_os = "android") {
                s.state = "ready_to_install".to_string();
                s.message = "APK 已下载并完成 SHA-256 校验，正在调起系统安装器…".to_string();
            } else if cfg!(target_os = "ios") {
                s.state = "ready_to_install".to_string();
                s.message = "IPA 已下载并完成 SHA-256 校验，正在调起系统安装菜单（可直接选 LiveContainer / SideStore / AltStore / 巨魔安装）。".to_string();
            } else {
                s.state = "installing".to_string();
                s.message = "Launching installer…".to_string();
            }
        }

        launch_platform_installer(&pkg_path, mode, &on_request_quit)?;
        Ok(())
    }
}

#[cfg(target_os = "windows")]
fn launch_platform_installer(
    pkg_path: &PathBuf,
    mode: UpdateInstallMode,
    on_request_quit: &(impl Fn() + Send + Sync + 'static),
) -> Result<()> {
    use std::os::windows::process::CommandExt;
    const CREATE_NO_WINDOW: u32 = 0x0800_0000;
    const DETACHED_PROCESS: u32 = 0x0000_0008;

    let current_exe = std::env::current_exe()
        .ok()
        .and_then(|cur| {
            cur.parent()
                .map(|d| d.join("NodeDeck.exe"))
                .filter(|p| p.is_file())
                .or(Some(cur))
        })
        .unwrap_or_else(|| PathBuf::from("NodeDeck.exe"));
    let script_path = pkg_path
        .parent()
        .unwrap_or_else(|| std::path::Path::new("."))
        .join("nodedeck-apply-update.cmd");

    let script = if mode == UpdateInstallMode::Unattended {
        let is_system = std::env::var("USERNAME")
            .map(|u| u.eq_ignore_ascii_case("SYSTEM"))
            .unwrap_or(false);
        let relaunch = if is_system {
            String::new()
        } else {
            format!(
                "if \"%WAS_GUI%\"==\"1\" (\r\n\
                   if exist \"%ProgramFiles%\\NodeDeck\\NodeDeck.exe\" (\r\n\
                     start \"\" \"%ProgramFiles%\\NodeDeck\\NodeDeck.exe\" --silent\r\n\
                   ) else if exist \"{cur}\" (\r\n\
                     start \"\" \"{cur}\" --silent\r\n\
                   )\r\n\
                 )\r\n",
                cur = current_exe.display()
            )
        };
        format!(
            "@echo off\r\n\
             set WAS_GUI=0\r\n\
             tasklist /FI \"IMAGENAME eq NodeDeck.exe\" /NH 2>nul | find /I \"NodeDeck.exe\" >nul && set WAS_GUI=1\r\n\
             ping 127.0.0.1 -n 3 >nul\r\n\
             taskkill /F /IM NodeDeck.exe >nul 2>&1\r\n\
             taskkill /F /IM nodedeck-engine.exe >nul 2>&1\r\n\
             taskkill /F /IM nodedeck-stream.exe >nul 2>&1\r\n\
             taskkill /F /IM sunshine.exe >nul 2>&1\r\n\
             msiexec.exe /i \"{msi}\" /qn /norestart\r\n\
             {relaunch}\
             del /f /q \"%~f0\" >nul 2>&1\r\n",
            msi = pkg_path.display(),
            relaunch = relaunch
        )
    } else {
        format!(
            "@echo off\r\n\
             ping 127.0.0.1 -n 3 >nul\r\n\
             taskkill /F /IM NodeDeck.exe >nul 2>&1\r\n\
             taskkill /F /IM nodedeck-engine.exe >nul 2>&1\r\n\
             taskkill /F /IM nodedeck-stream.exe >nul 2>&1\r\n\
             taskkill /F /IM sunshine.exe >nul 2>&1\r\n\
             msiexec.exe /i \"{msi}\" /passive /norestart\r\n\
             if exist \"%ProgramFiles%\\NodeDeck\\NodeDeck.exe\" (\r\n\
               start \"\" \"%ProgramFiles%\\NodeDeck\\NodeDeck.exe\" --show\r\n\
             ) else if exist \"{cur}\" (\r\n\
               start \"\" \"{cur}\" --show\r\n\
             )\r\n\
             del /f /q \"%~f0\" >nul 2>&1\r\n",
            msi = pkg_path.display(),
            cur = current_exe.display()
        )
    };
    fs::write(&script_path, script).context("write Windows update script")?;

    std::process::Command::new("cmd.exe")
        .args(["/C", &script_path.to_string_lossy()])
        .creation_flags(CREATE_NO_WINDOW | DETACHED_PROCESS)
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::null())
        .stderr(std::process::Stdio::null())
        .spawn()
        .context("launch Windows MSI updater")?;

    std::thread::sleep(Duration::from_millis(300));
    if mode == UpdateInstallMode::Interactive {
        on_request_quit();
    }
    Ok(())
}

#[cfg(target_os = "macos")]
fn launch_platform_installer(
    pkg_path: &PathBuf,
    mode: UpdateInstallMode,
    on_request_quit: &(impl Fn() + Send + Sync + 'static),
) -> Result<()> {
    use std::os::unix::fs::PermissionsExt;

    let staging_dir = pkg_path
        .parent()
        .unwrap_or_else(|| std::path::Path::new("/tmp"));
    let extract_dir = staging_dir.join("extracted");
    let _ = fs::remove_dir_all(&extract_dir);
    fs::create_dir_all(&extract_dir).context("create macOS update extract directory")?;

    let target_app = macos_target_app_bundle();
    let target_dir = target_app
        .parent()
        .unwrap_or_else(|| Path::new("/Applications"));
    if mode == UpdateInstallMode::Unattended && !is_dir_writable(target_dir) {
        bail!(
            "Target directory {} is not writable for unattended remote update.",
            target_dir.display()
        );
    }

    let script_path = staging_dir.join("nodedeck-apply-update.sh");
    let esc = |p: &std::path::Path| p.to_string_lossy().replace('\'', "'\\''");
    let zip_esc = esc(pkg_path);
    let ext_esc = esc(&extract_dir);
    let target_esc = esc(&target_app);
    let self_esc = esc(&script_path);
    let pid = std::process::id();
    let open_cmd = if mode == UpdateInstallMode::Unattended {
        "/usr/bin/open -g \"$TARGET\""
    } else {
        "/usr/bin/open \"$TARGET\""
    };
    let replace_block = if mode == UpdateInstallMode::Unattended {
        "/bin/rm -rf \"$TARGET\"\n         /bin/mv \"$NEW_APP\" \"$TARGET\"".to_string()
    } else {
        "TARGET_DIR=\"$(/usr/bin/dirname \"$TARGET\")\"\n\
         if [ -w \"$TARGET_DIR\" ]; then\n\
           /bin/rm -rf \"$TARGET\"\n\
           /bin/mv \"$NEW_APP\" \"$TARGET\"\n\
         else\n\
           /usr/bin/osascript -e \"do shell script \\\"rm -rf '$TARGET' && mv '$NEW_APP' '$TARGET'\\\" with administrator privileges\"\n\
         fi".to_string()
    };

    let script = format!(
        "#!/bin/sh\n\
         set -e\n\
         # Wait up to 8s for NodeDeck engine + GUI to exit cleanly\n\
         i=0\n\
         while kill -0 {pid} 2>/dev/null && [ $i -lt 32 ]; do\n\
           sleep 0.25\n\
           i=$((i + 1))\n\
         done\n\
         TARGET='{target_esc}'\n\
         /usr/bin/pkill -TERM -f \"$TARGET/Contents/MacOS/NodeDeck\" >/dev/null 2>&1 || true\n\
         sleep 0.5\n\
         /usr/bin/ditto -xk '{zip_esc}' '{ext_esc}'\n\
         NEW_APP=\"$(/usr/bin/find '{ext_esc}' -maxdepth 3 -name '*.app' -type d | /usr/bin/head -n 1)\"\n\
         if [ -z \"$NEW_APP\" ]; then\n\
           exit 1\n\
         fi\n\
         /usr/bin/xattr -dr com.apple.quarantine \"$NEW_APP\" >/dev/null 2>&1 || true\n\
         {replace_block}\n\
         {open_cmd}\n\
         /bin/rm -rf '{ext_esc}' '{self_esc}'\n"
    );
    fs::write(&script_path, script).context("write macOS update script")?;
    let _ = fs::set_permissions(&script_path, fs::Permissions::from_mode(0o700));

    std::process::Command::new("/bin/sh")
        .args(["-c", &format!("nohup '{}' >/dev/null 2>&1 &", self_esc)])
        .spawn()
        .context("launch macOS zip updater")?;

    std::thread::sleep(Duration::from_millis(250));
    on_request_quit();
    Ok(())
}

#[cfg(any(target_os = "android", target_os = "ios"))]
fn launch_platform_installer(
    _pkg_path: &PathBuf,
    _mode: UpdateInstallMode,
    _on_request_quit: &(impl Fn() + Send + Sync + 'static),
) -> Result<()> {
    // On Android/iOS the Flutter shell observes `state == "ready_to_install"` with
    // `downloaded_path` and invokes Android FileProvider ACTION_VIEW / iOS `installIpa`
    // (`UIActivityViewController` handoff to LiveContainer / SideStore / AltStore / TrollStore / Files).
    Ok(())
}

fn cleanup_stale_update_dirs(base_dir: &std::path::Path, keep_dir_name: &str) {
    let Ok(entries) = fs::read_dir(base_dir) else {
        return;
    };
    for entry in entries.flatten() {
        let path = entry.path();
        if !path.is_dir() {
            continue;
        }
        let Some(name) = path.file_name().and_then(|n| n.to_str()) else {
            continue;
        };
        if name.starts_with("nodedeck-update-") && name != keep_dir_name {
            let _ = fs::remove_dir_all(&path);
        }
    }
}

#[cfg(all(
    not(target_os = "windows"),
    not(target_os = "macos"),
    not(target_os = "android"),
    not(target_os = "ios")
))]
fn launch_platform_installer(
    pkg_path: &PathBuf,
    mode: UpdateInstallMode,
    on_request_quit: &(impl Fn() + Send + Sync + 'static),
) -> Result<()> {
    use std::os::unix::fs::PermissionsExt;

    let is_root = is_unix_root();
    let has_nopasswd_sudo = !is_root
        && std::process::Command::new("sudo")
            .args(["-n", "true"])
            .stdin(std::process::Stdio::null())
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::null())
            .status()
            .map(|s| s.success())
            .unwrap_or(false);

    if is_root || has_nopasswd_sudo {
        let staging_dir = pkg_path
            .parent()
            .unwrap_or_else(|| std::path::Path::new("/tmp"));
        let script_path = staging_dir.join("nodedeck-apply-update.sh");
        let deb_escaped = pkg_path.to_string_lossy().replace('\'', "'\\''");
        let dir_escaped = staging_dir.to_string_lossy().replace('\'', "'\\''");
        let sudo_prefix = if is_root { "" } else { "sudo -n " };

        let script = format!(
            "#!/bin/sh\n\
             sleep 1\n\
             WAS_GUI=0\n\
             GUI_USER=\"\"\n\
             GUI_PID=$(pgrep -f '/opt/nodedeck/nodedeck_flutter' 2>/dev/null | head -n 1 || true)\n\
             if [ -n \"$GUI_PID\" ]; then\n\
               WAS_GUI=1\n\
               GUI_USER=$(ps -o user= -p \"$GUI_PID\" 2>/dev/null | awk '{{print $1}}')\n\
             fi\n\
             DEBIAN_FRONTEND=noninteractive {sudo}dpkg -i '{deb}' || (DEBIAN_FRONTEND=noninteractive {sudo}apt-get update -qq && DEBIAN_FRONTEND=noninteractive {sudo}apt-get install -f -y && DEBIAN_FRONTEND=noninteractive {sudo}dpkg -i '{deb}')\n\
             RC=$?\n\
             if [ \"$RC\" -eq 0 ] && [ \"$WAS_GUI\" = \"1\" ] && [ -n \"$GUI_USER\" ]; then\n\
               UID_NUM=$(id -u \"$GUI_USER\" 2>/dev/null || echo 1000)\n\
               su -s /bin/sh \"$GUI_USER\" -c \"export XDG_RUNTIME_DIR=/run/user/$UID_NUM DISPLAY=${{DISPLAY:-:0}}; nohup /usr/local/bin/nodedeck --silent >/dev/null 2>&1 &\" 2>/dev/null || true\n\
             fi\n\
             rm -rf '{dir}'\n\
             exit \"$RC\"\n",
            sudo = sudo_prefix,
            deb = deb_escaped,
            dir = dir_escaped
        );
        fs::write(&script_path, script).context("write Linux unattended update script")?;
        let _ = fs::set_permissions(&script_path, fs::Permissions::from_mode(0o700));

        // Run outside nodedeck-mesh.service's cgroup so postinst restarting the service
        // does NOT kill dpkg mid-install!
        let has_systemd_run = std::process::Command::new("sh")
            .args(["-c", "command -v systemd-run >/dev/null 2>&1"])
            .status()
            .map(|s| s.success())
            .unwrap_or(false);
        let launched_via_systemd = if has_systemd_run {
            let unit = format!("nodedeck-remote-update-{}-{}", std::process::id(), unix_now_secs());
            let mut cmd = if is_root {
                let mut c = std::process::Command::new("systemd-run");
                c.args(["--unit", &unit, "--collect", "/bin/sh"]);
                c
            } else {
                let mut c = std::process::Command::new("sudo");
                c.args(["-n", "systemd-run", "--unit", &unit, "--collect", "/bin/sh"]);
                c
            };
            cmd.arg(&script_path)
                .stdin(std::process::Stdio::null())
                .stdout(std::process::Stdio::null())
                .stderr(std::process::Stdio::null())
                .status()
                .map(|s| s.success())
                .unwrap_or(false)
        } else {
            false
        };
        if !launched_via_systemd {
            let self_escaped = script_path.to_string_lossy().replace('\'', "'\\''");
            std::process::Command::new("/bin/sh")
                .args(["-c", &format!("nohup setsid /bin/sh '{self_escaped}' >/dev/null 2>&1 &")])
                .stdin(std::process::Stdio::null())
                .stdout(std::process::Stdio::null())
                .stderr(std::process::Stdio::null())
                .spawn()
                .context("spawn Linux unattended deb updater")?;
        }
        let _ = on_request_quit;
        return Ok(());
    }

    if mode == UpdateInstallMode::Unattended {
        bail!(
            "Linux unattended remote update requires privileged updater (root nodedeck-mesh.service or NOPASSWD sudo). Downloaded {}",
            pkg_path.display()
        );
    }

    let has_pkexec = std::process::Command::new("sh")
        .args(["-c", "command -v pkexec >/dev/null 2>&1"])
        .status()
        .map(|s| s.success())
        .unwrap_or(false);

    if !has_pkexec {
        bail!(
            "Downloaded & verified {}. Run `sudo dpkg -i '{}'` in terminal to complete installation.",
            pkg_path.display(),
            pkg_path.display()
        );
    }

    let script_path = pkg_path
        .parent()
        .unwrap_or_else(|| std::path::Path::new("/tmp"))
        .join("nodedeck-apply-update.sh");
    let deb_escaped = pkg_path.to_string_lossy().replace('\'', "'\\''");
    let self_escaped = script_path.to_string_lossy().replace('\'', "'\\''");

    let script = format!(
        "#!/bin/sh\n\
         sleep 0.6\n\
         pkexec sh -c \"dpkg -i '{deb}' || (apt-get install -f -y && dpkg -i '{deb}')\"\n\
         RC=$?\n\
         if [ \"$RC\" -eq 0 ]; then\n\
           systemctl --user try-restart nodedeck-host.service >/dev/null 2>&1 || true\n\
           pkill -TERM -f '/opt/nodedeck/nodedeck_flutter' >/dev/null 2>&1 || true\n\
           pkill -TERM -f '/opt/nodedeck/nodedeck-engine' >/dev/null 2>&1 || true\n\
           sleep 0.5\n\
           nohup /usr/local/bin/nodedeck >/dev/null 2>&1 &\n\
         fi\n\
         rm -f '{self_script}'\n\
         exit \"$RC\"\n",
        deb = deb_escaped,
        self_script = self_escaped
    );
    fs::write(&script_path, script).context("write Linux update script")?;
    let _ = fs::set_permissions(&script_path, fs::Permissions::from_mode(0o700));

    let status = std::process::Command::new("sh")
        .arg(&script_path)
        .status()
        .context("launch Linux pkexec deb updater")?;

    if !status.success() {
        let _ = fs::remove_file(&script_path);
        anyhow::bail!(
            "Update installation was cancelled or failed (exit {:?})",
            status.code()
        );
    }

    let _ = on_request_quit;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn semver_comparison_handles_v_prefix_and_two_digit_patch() {
        assert!(is_newer_version("v2.3.10", "2.3.9"));
        assert!(is_newer_version("2.4.0", "2.3.9"));
        assert!(is_newer_version("3.0.0", "2.9.9"));
        assert!(!is_newer_version("v2.3.9", "2.3.9"));
        assert!(!is_newer_version("2.3.8", "2.3.9"));
    }

    #[test]
    fn sha256sums_parser_extracts_exact_filename_hashes() {
        let sample = "\
b2df5802b0ad38e11b450af59f0e6ed0066c83f1cc7f337192cbdeaac4c61237  NodeDeck-windows-x86_64-v2.3.9.msi
e89e30421eb7479c5a5ba1a40260f6e3883f951ca9ee7ae2297f31c760e5dbc1 *nodedeck_2.3.9_amd64.deb
";
        let map = parse_sha256_sums(sample);
        assert_eq!(
            map.get("NodeDeck-windows-x86_64-v2.3.9.msi").map(String::as_str),
            Some("b2df5802b0ad38e11b450af59f0e6ed0066c83f1cc7f337192cbdeaac4c61237")
        );
        assert_eq!(
            map.get("nodedeck_2.3.9_amd64.deb").map(String::as_str),
            Some("e89e30421eb7479c5a5ba1a40260f6e3883f951ca9ee7ae2297f31c760e5dbc1")
        );
    }

    #[test]
    fn platform_asset_selector_matches_all_five_platforms() {
        let assets = vec![
            GhAsset { name: "NodeDeck-macos-arm64-v4.0.1.zip".into(), size: 1, browser_download_url: "u1".into() },
            GhAsset { name: "NodeDeck-windows-x86_64-v4.0.1.msi".into(), size: 2, browser_download_url: "u2".into() },
            GhAsset { name: "nodedeck_4.0.1_amd64.deb".into(), size: 3, browser_download_url: "u3".into() },
            GhAsset { name: "NodeDeck-android-arm64-v4.0.1.apk".into(), size: 4, browser_download_url: "u4".into() },
            GhAsset { name: "NodeDeck-ios-arm64-v4.0.1-unsigned.ipa".into(), size: 5, browser_download_url: "u5".into() },
        ];
        assert_eq!(select_platform_asset(&assets, "windows").map(|a| a.name.as_str()), Some("NodeDeck-windows-x86_64-v4.0.1.msi"));
        assert_eq!(select_platform_asset(&assets, "linux").map(|a| a.name.as_str()), Some("nodedeck_4.0.1_amd64.deb"));
        assert_eq!(select_platform_asset(&assets, "macos").map(|a| a.name.as_str()), Some("NodeDeck-macos-arm64-v4.0.1.zip"));
        assert_eq!(select_platform_asset(&assets, "android").map(|a| a.name.as_str()), Some("NodeDeck-android-arm64-v4.0.1.apk"));
        assert_eq!(select_platform_asset(&assets, "ios").map(|a| a.name.as_str()), Some("NodeDeck-ios-arm64-v4.0.1-unsigned.ipa"));

        let ios_standard = vec![
            GhAsset { name: "NodeDeck-ios-arm64-v4.0.14.ipa".into(), size: 10, browser_download_url: "u6".into() },
            GhAsset { name: "NodeDeck-macos-arm64-v4.0.14.zip".into(), size: 11, browser_download_url: "u7".into() },
        ];
        assert_eq!(select_platform_asset(&ios_standard, "ios").map(|a| a.name.as_str()), Some("NodeDeck-ios-arm64-v4.0.14.ipa"));
    }

    #[test]
    fn cleanup_stale_update_dirs_keeps_current_and_unrelated() {
        let root = std::env::temp_dir().join(format!(
            "nodedeck-updater-cleanup-test-{}",
            std::process::id()
        ));
        let _ = fs::remove_dir_all(&root);
        let old_dir = root.join("nodedeck-update-4.0.12");
        let keep_dir = root.join("nodedeck-update-4.0.14");
        let other_dir = root.join("unrelated-folder");
        let other_file = root.join("notes.txt");
        fs::create_dir_all(&old_dir).unwrap();
        fs::create_dir_all(&keep_dir).unwrap();
        fs::create_dir_all(&other_dir).unwrap();
        fs::write(&other_file, "keep").unwrap();

        cleanup_stale_update_dirs(&root, "nodedeck-update-4.0.14");

        assert!(!old_dir.exists());
        assert!(keep_dir.exists());
        assert!(other_dir.exists());
        assert!(other_file.exists());
        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn remote_update_trigger_and_status_roundtrip_and_reject_stale() {
        let root = std::env::temp_dir().join(format!(
            "nodedeck-remote-upd-test-{}",
            std::process::id()
        ));
        let _ = fs::remove_dir_all(&root);
        fs::create_dir_all(&root).unwrap();

        let trig = write_remote_update_trigger(&root).unwrap();
        assert_eq!(trig.action, "install_latest");
        let taken = take_remote_update_trigger(&root).expect("fresh trigger should be taken");
        assert_eq!(taken.nonce, trig.nonce);
        // Trigger must be deleted on take
        assert!(take_remote_update_trigger(&root).is_none());

        // Stale trigger must be rejected
        let stale = RemoteUpdateTrigger {
            action: "install_latest".to_string(),
            requested_at: unix_now_secs() - 300,
            nonce: "stale".to_string(),
        };
        fs::write(
            root.join(REMOTE_UPDATE_TRIGGER_FILE),
            serde_json::to_vec(&stale).unwrap(),
        )
        .unwrap();
        assert!(take_remote_update_trigger(&root).is_none());

        // Wrong action must be rejected
        let wrong = RemoteUpdateTrigger {
            action: "arbitrary".to_string(),
            requested_at: unix_now_secs(),
            nonce: "bad".to_string(),
        };
        fs::write(
            root.join(REMOTE_UPDATE_TRIGGER_FILE),
            serde_json::to_vec(&wrong).unwrap(),
        )
        .unwrap();
        assert!(take_remote_update_trigger(&root).is_none());

        // Default snapshot populates platform
        let mut snap = UpdateSnapshot::default();
        assert_eq!(snap.platform, current_platform_slug());
        snap.state = "downloading".to_string();
        snap.bytes_received = 1234;
        write_remote_update_status(&root, &snap).unwrap();
        let read_back = read_remote_update_status(&root).expect("fresh status should be read");
        assert_eq!(read_back.state, "downloading");
        assert_eq!(read_back.bytes_received, 1234);

        let _ = fs::remove_dir_all(&root);
    }
}
