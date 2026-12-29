use anyhow::{anyhow, bail, Context, Result};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::collections::HashMap;
use std::fs::{self, File};
use std::io::Write;
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

pub const REPO_OWNER: &str = "LockedFlysher";
pub const REPO_NAME: &str = "NodeDeck";
pub const CURRENT_VERSION: &str = env!("CARGO_PKG_VERSION");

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

        let platform = if cfg!(target_os = "windows") {
            "windows"
        } else if cfg!(target_os = "macos") {
            "macos"
        } else if cfg!(target_os = "android") {
            "android"
        } else if cfg!(target_os = "ios") {
            "ios"
        } else {
            "linux"
        };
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
        Ok(s.clone())
    }

    pub async fn start_download_and_install(
        self: &Arc<Self>,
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
            s.clone()
        };

        self.cancel_flag.store(false, Ordering::SeqCst);
        let mgr = Arc::clone(self);
        tokio::spawn(async move {
            if let Err(err) = mgr.run_download_and_install_inner(info, on_request_quit).await {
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

        launch_platform_installer(&pkg_path, &on_request_quit)?;
        Ok(())
    }
}

#[cfg(target_os = "windows")]
fn launch_platform_installer(
    pkg_path: &PathBuf,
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

    let script = format!(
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
    );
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
    on_request_quit();
    Ok(())
}

#[cfg(target_os = "macos")]
fn launch_platform_installer(
    pkg_path: &PathBuf,
    on_request_quit: &(impl Fn() + Send + Sync + 'static),
) -> Result<()> {
    use std::os::unix::fs::PermissionsExt;

    let staging_dir = pkg_path
        .parent()
        .unwrap_or_else(|| std::path::Path::new("/tmp"));
    let extract_dir = staging_dir.join("extracted");
    let _ = fs::remove_dir_all(&extract_dir);
    fs::create_dir_all(&extract_dir).context("create macOS update extract directory")?;

    // Resolve target .app bundle: current enclosing .app if running inside one, else /Applications/NodeDeck.app
    let target_app = std::env::current_exe()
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
        .unwrap_or_else(|| PathBuf::from("/Applications/NodeDeck.app"));

    let script_path = staging_dir.join("nodedeck-apply-update.sh");
    let esc = |p: &std::path::Path| p.to_string_lossy().replace('\'', "'\\''");
    let zip_esc = esc(pkg_path);
    let ext_esc = esc(&extract_dir);
    let target_esc = esc(&target_app);
    let self_esc = esc(&script_path);
    let pid = std::process::id();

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
         TARGET_DIR=\"$(/usr/bin/dirname \"$TARGET\")\"\n\
         if [ -w \"$TARGET_DIR\" ]; then\n\
           /bin/rm -rf \"$TARGET\"\n\
           /bin/mv \"$NEW_APP\" \"$TARGET\"\n\
         else\n\
           /usr/bin/osascript -e \"do shell script \\\"rm -rf '$TARGET' && mv '$NEW_APP' '$TARGET'\\\" with administrator privileges\"\n\
         fi\n\
         /usr/bin/open \"$TARGET\"\n\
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
    on_request_quit: &(impl Fn() + Send + Sync + 'static),
) -> Result<()> {
    use std::os::unix::fs::PermissionsExt;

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
}
