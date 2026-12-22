use crate::platform::constant_time_eq;
use serde::{Deserialize, Serialize};
use std::collections::HashMap;
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::time::{SystemTime, UNIX_EPOCH};

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct AuthorizedPeerClient {
    #[serde(default, alias = "clientId")]
    pub client_id: String,
    #[serde(default, alias = "deviceName")]
    pub device_name: String,
    #[serde(default, alias = "clientToken")]
    pub client_token: String,
    #[serde(default, alias = "certPem")]
    pub cert_pem: String,
    #[serde(default, alias = "authorizedAt")]
    pub authorized_at: f64,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum HostAccessVerifyResult {
    Ok,
    WrongPassword,
    RateLimited,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct DiskPayload {
    password: String,
    #[serde(default, alias = "authorizedClients")]
    authorized_clients: Vec<AuthorizedPeerClient>,
    #[serde(default, alias = "requireSameAccountPassword")]
    require_same_account_password: bool,
}

struct StoreInner {
    password: String,
    authorized_clients: Vec<AuthorizedPeerClient>,
    require_same_account_password: bool,
    ephemeral_clients: HashMap<String, AuthorizedPeerClient>,
    failed_attempts_by_ip: HashMap<String, Vec<f64>>,
}

/// Strictly local per-host Remote Access Password & Authorized Client Token store.
/// NEVER uploaded to the Control Plane.
pub struct HostAccessStore {
    file_path: PathBuf,
    inner: Mutex<StoreInner>,
}

impl HostAccessStore {
    fn backup_path(file_path: &Path) -> PathBuf {
        let mut os = file_path.as_os_str().to_os_string();
        os.push(".bak");
        PathBuf::from(os)
    }

    fn parse_payload_tolerant(raw: &str) -> Option<DiskPayload> {
        if let Ok(decoded) = serde_json::from_str::<DiskPayload>(raw) {
            let pwd = decoded.password.trim().to_string();
            if !pwd.is_empty() {
                return Some(DiskPayload {
                    password: pwd,
                    authorized_clients: decoded.authorized_clients,
                    require_same_account_password: decoded.require_same_account_password,
                });
            }
        }
        // Loose JSON fallback: preserve user's existing password even if an older/newer version
        // has partially incompatible client entries.
        let v: serde_json::Value = serde_json::from_str(raw).ok()?;
        let pwd = v.get("password").and_then(|p| p.as_str()).map(str::trim).unwrap_or("");
        if pwd.is_empty() {
            return None;
        }
        let require_same_account_password = v
            .get("require_same_account_password")
            .or_else(|| v.get("requireSameAccountPassword"))
            .and_then(|x| x.as_bool())
            .unwrap_or(false);
        let mut clients = Vec::new();
        let arr = v
            .get("authorized_clients")
            .or_else(|| v.get("authorizedClients"))
            .and_then(|x| x.as_array());
        if let Some(items) = arr {
            for item in items {
                if let Ok(c) = serde_json::from_value::<AuthorizedPeerClient>(item.clone()) {
                    if !c.client_token.is_empty() {
                        clients.push(c);
                    }
                }
            }
        }
        Some(DiskPayload {
            password: pwd.to_string(),
            authorized_clients: clients,
            require_same_account_password,
        })
    }

    fn read_with_retry(path: &Path) -> Option<String> {
        for attempt in 0..4 {
            match fs::read_to_string(path) {
                Ok(raw) if !raw.trim().is_empty() => return Some(raw),
                Ok(_) | Err(_) => {
                    if !path.exists() {
                        return None;
                    }
                    if attempt < 3 {
                        std::thread::sleep(std::time::Duration::from_millis(45));
                    }
                }
            }
        }
        None
    }

    pub fn load_or_create(file_path: PathBuf) -> Self {
        let bak_path = Self::backup_path(&file_path);

        // 1. Try primary file (with brief retry for Windows update/restart file-lock races).
        if let Some(raw) = Self::read_with_retry(&file_path) {
            if let Some(decoded) = Self::parse_payload_tolerant(&raw) {
                // Ensure backup mirror exists on upgrade so future restarts can always recover.
                if !bak_path.exists() {
                    Self::persist_single(&bak_path, &decoded);
                }
                return Self {
                    file_path,
                    inner: Mutex::new(StoreInner {
                        password: decoded.password,
                        authorized_clients: decoded.authorized_clients,
                        require_same_account_password: decoded.require_same_account_password,
                        ephemeral_clients: HashMap::new(),
                        failed_attempts_by_ip: HashMap::new(),
                    }),
                };
            }
        }

        // 2. Fallback to mirror backup `.bak` if primary was truncated/interrupted mid-upgrade.
        if let Some(raw) = Self::read_with_retry(&bak_path) {
            if let Some(decoded) = Self::parse_payload_tolerant(&raw) {
                Self::persist_single(&file_path, &decoded);
                return Self {
                    file_path,
                    inner: Mutex::new(StoreInner {
                        password: decoded.password,
                        authorized_clients: decoded.authorized_clients,
                        require_same_account_password: decoded.require_same_account_password,
                        ephemeral_clients: HashMap::new(),
                        failed_attempts_by_ip: HashMap::new(),
                    }),
                };
            }
        }

        // 3. First-time initialization only (neither primary nor backup has a valid password).
        let generated = Self::generate_access_code();
        let payload = DiskPayload {
            password: generated.clone(),
            authorized_clients: Vec::new(),
            require_same_account_password: false,
        };
        Self::persist(&file_path, &payload);
        Self {
            file_path,
            inner: Mutex::new(StoreInner {
                password: generated,
                authorized_clients: Vec::new(),
                require_same_account_password: false,
                ephemeral_clients: HashMap::new(),
                failed_attempts_by_ip: HashMap::new(),
            }),
        }
    }

    pub fn generate_access_code() -> String {
        const ALPHABET: &[u8] = b"ABCDEFGHJKLMNPQRSTUVWXYZ23456789";
        let mut bytes = [0u8; 8];
        let _ = getrandom::getrandom(&mut bytes);
        let mut out = String::with_capacity(9);
        for (i, &b) in bytes.iter().enumerate() {
            if i == 4 {
                out.push('-');
            }
            out.push(ALPHABET[(b & 31) as usize] as char);
        }
        out
    }

    fn generate_client_token() -> String {
        crate::platform::generate_secure_hex_token(32)
    }

    fn now_secs() -> f64 {
        SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map(|d| d.as_secs_f64())
            .unwrap_or(0.0)
    }

    fn persist_single(path: &Path, payload: &DiskPayload) {
        if let Ok(json) = serde_json::to_string_pretty(payload) {
            let _ = crate::platform::secure_write_file(path, json.as_bytes());
        }
    }

    fn persist(path: &Path, payload: &DiskPayload) {
        Self::persist_single(path, payload);
        Self::persist_single(&Self::backup_path(path), payload);
    }

    pub fn current_password(&self) -> String {
        self.inner.lock().unwrap().password.clone()
    }

    /// Whether same-account mesh peers (`10.99.x.x`) must also enter this host's secondary
    /// access password before streaming/file-transfer. Defaults to `false` (1-click direct
    /// connect for devices signed into the same account).
    pub fn require_same_account_password(&self) -> bool {
        self.inner.lock().unwrap().require_same_account_password
    }

    pub fn set_require_same_account_password(&self, required: bool) {
        let payload = {
            let mut st = self.inner.lock().unwrap();
            st.require_same_account_password = required;
            DiskPayload {
                password: st.password.clone(),
                authorized_clients: st.authorized_clients.clone(),
                require_same_account_password: st.require_same_account_password,
            }
        };
        Self::persist(&self.file_path, &payload);
    }

    /// Reloads `password`, `authorized_clients`, and `require_same_account_password` from disk if
    /// another process (e.g. CLI or desktop GUI) updated `host_access.json`, while preserving
    /// in-memory ephemeral tokens and IP rate-limit counters.
    pub fn sync_from_disk(&self) {
        if let Ok(raw) = fs::read_to_string(&self.file_path) {
            if let Some(decoded) = Self::parse_payload_tolerant(&raw) {
                let mut st = self.inner.lock().unwrap();
                if st.password != decoded.password {
                    st.password = decoded.password;
                    st.ephemeral_clients.clear();
                }
                st.authorized_clients = decoded.authorized_clients;
                st.require_same_account_password = decoded.require_same_account_password;
            }
        }
    }

    pub fn authorized_clients(&self) -> Vec<AuthorizedPeerClient> {
        self.inner.lock().unwrap().authorized_clients.clone()
    }

    pub fn set_password(&self, new_password: &str, revoke_existing: bool) -> bool {
        let trimmed = new_password.trim();
        if trimmed.len() < 4 || trimmed.len() > 64 {
            return false;
        }
        let payload = {
            let mut st = self.inner.lock().unwrap();
            st.password = trimmed.to_string();
            if revoke_existing {
                st.authorized_clients.clear();
                st.ephemeral_clients.clear();
            }
            DiskPayload {
                password: st.password.clone(),
                authorized_clients: st.authorized_clients.clone(),
                require_same_account_password: st.require_same_account_password,
            }
        };
        Self::persist(&self.file_path, &payload);
        true
    }

    pub fn regenerate_password(&self, revoke_existing: bool) -> String {
        let next = Self::generate_access_code();
        let _ = self.set_password(&next, revoke_existing);
        next
    }

    pub fn revoke_all_clients(&self) {
        let payload = {
            let mut st = self.inner.lock().unwrap();
            st.authorized_clients.clear();
            st.ephemeral_clients.clear();
            DiskPayload {
                password: st.password.clone(),
                authorized_clients: Vec::new(),
                require_same_account_password: st.require_same_account_password,
            }
        };
        Self::persist(&self.file_path, &payload);
    }

    pub fn verify_password(&self, candidate: &str, peer_ip: &str) -> HostAccessVerifyResult {
        let trimmed = candidate.trim();
        let now = Self::now_secs();
        let mut st = self.inner.lock().unwrap();
        let mut recent: Vec<f64> = st
            .failed_attempts_by_ip
            .get(peer_ip)
            .cloned()
            .unwrap_or_default()
            .into_iter()
            .filter(|t| now - *t < 60.0)
            .collect();
        if recent.len() >= 5 {
            st.failed_attempts_by_ip.insert(peer_ip.to_string(), recent);
            return HostAccessVerifyResult::RateLimited;
        }
        if !trimmed.is_empty() && constant_time_eq(trimmed.as_bytes(), st.password.as_bytes()) {
            st.failed_attempts_by_ip.insert(peer_ip.to_string(), Vec::new());
            return HostAccessVerifyResult::Ok;
        }
        recent.push(now);
        st.failed_attempts_by_ip.insert(peer_ip.to_string(), recent);
        HostAccessVerifyResult::WrongPassword
    }

    pub fn issue_client_token(
        &self,
        client_id: &str,
        device_name: &str,
        cert_pem: &str,
        remember: bool,
    ) -> String {
        let token = Self::generate_client_token();
        let cid = client_id.trim().to_string();
        let dname = {
            let t = device_name.trim();
            if t.is_empty() {
                "NodeDeck Client".to_string()
            } else {
                t.to_string()
            }
        };
        let entry = AuthorizedPeerClient {
            client_id: cid.clone(),
            device_name: dname,
            client_token: token.clone(),
            cert_pem: cert_pem.trim().to_string(),
            authorized_at: Self::now_secs(),
        };
        let disk_payload = {
            let mut st = self.inner.lock().unwrap();
            if remember {
                if !cid.is_empty() {
                    st.authorized_clients.retain(|c| c.client_id != cid);
                }
                st.authorized_clients.push(entry);
                Some(DiskPayload {
                    password: st.password.clone(),
                    authorized_clients: st.authorized_clients.clone(),
                    require_same_account_password: st.require_same_account_password,
                })
            } else {
                st.ephemeral_clients.insert(token.clone(), entry);
                None
            }
        };
        if let Some(p) = disk_payload {
            Self::persist(&self.file_path, &p);
        }
        token
    }

    pub fn is_authorized(&self, client_token: &str) -> bool {
        let trimmed = client_token.trim();
        if trimmed.is_empty() {
            return false;
        }
        let st = self.inner.lock().unwrap();
        if st.ephemeral_clients.keys().any(|k| constant_time_eq(k.as_bytes(), trimmed.as_bytes())) {
            return true;
        }
        st.authorized_clients
            .iter()
            .any(|c| constant_time_eq(c.client_token.as_bytes(), trimmed.as_bytes()))
    }

    pub fn promote_to_remembered(&self, client_token: &str) -> bool {
        let trimmed = client_token.trim();
        if trimmed.is_empty() {
            return false;
        }
        let payload = {
            let mut st = self.inner.lock().unwrap();
            if st
                .authorized_clients
                .iter()
                .any(|c| constant_time_eq(c.client_token.as_bytes(), trimmed.as_bytes()))
            {
                Some(DiskPayload {
                    password: st.password.clone(),
                    authorized_clients: st.authorized_clients.clone(),
                    require_same_account_password: st.require_same_account_password,
                })
            } else {
                let matched_key = st
                    .ephemeral_clients
                    .keys()
                    .find(|k| constant_time_eq(k.as_bytes(), trimmed.as_bytes()))
                    .cloned();
                if let Some(k) = matched_key {
                    if let Some(entry) = st.ephemeral_clients.remove(&k) {
                        if !entry.client_id.is_empty() {
                            st.authorized_clients.retain(|c| c.client_id != entry.client_id);
                        }
                        st.authorized_clients.push(entry);
                        Some(DiskPayload {
                            password: st.password.clone(),
                            authorized_clients: st.authorized_clients.clone(),
                            require_same_account_password: st.require_same_account_password,
                        })
                    } else {
                        None
                    }
                } else {
                    None
                }
            }
        };
        if let Some(p) = payload {
            Self::persist(&self.file_path, &p);
            true
        } else {
            false
        }
    }

    pub fn revoke_client_token(&self, client_token: &str) -> Option<String> {
        let trimmed = client_token.trim();
        if trimmed.is_empty() {
            return None;
        }
        let (cert_pem, disk_payload) = {
            let mut st = self.inner.lock().unwrap();
            let ephem_key = st
                .ephemeral_clients
                .keys()
                .find(|k| constant_time_eq(k.as_bytes(), trimmed.as_bytes()))
                .cloned();
            if let Some(k) = ephem_key {
                if let Some(removed) = st.ephemeral_clients.remove(&k) {
                    let pem = if removed.cert_pem.is_empty() {
                        None
                    } else {
                        Some(removed.cert_pem)
                    };
                    (pem, None)
                } else {
                    (None, None)
                }
            } else if let Some(idx) = st
                .authorized_clients
                .iter()
                .position(|c| constant_time_eq(c.client_token.as_bytes(), trimmed.as_bytes()))
            {
                let removed = st.authorized_clients.remove(idx);
                let pem = if removed.cert_pem.is_empty() {
                    None
                } else {
                    Some(removed.cert_pem)
                };
                (
                    pem,
                    Some(DiskPayload {
                        password: st.password.clone(),
                        authorized_clients: st.authorized_clients.clone(),
                        require_same_account_password: st.require_same_account_password,
                    }),
                )
            } else {
                (None, None)
            }
        };
        if let Some(p) = disk_payload {
            Self::persist(&self.file_path, &p);
        }
        cert_pem
    }
}

/// Client-side store of remembered remote host tokens (saved strictly on this client).
pub struct RememberedHostAuthStore {
    file_path: PathBuf,
    tokens: Mutex<HashMap<String, String>>,
    /// In-memory ephemeral session tokens keyed by lowercase host_id / ip (not persisted until Remembered).
    ephemeral: Mutex<HashMap<String, String>>,
}

impl RememberedHostAuthStore {
    pub fn load(file_path: PathBuf) -> Self {
        let map: HashMap<String, String> = fs::read_to_string(&file_path)
            .ok()
            .and_then(|s| serde_json::from_str(&s).ok())
            .unwrap_or_default();
        Self {
            file_path,
            tokens: Mutex::new(map),
            ephemeral: Mutex::new(HashMap::new()),
        }
    }

    fn norm(keys: &[&str]) -> Vec<String> {
        keys.iter()
            .map(|k| k.trim().to_ascii_lowercase())
            .filter(|k| !k.is_empty())
            .collect()
    }

    pub fn token_for_keys(&self, keys: &[&str]) -> Option<String> {
        let norm = Self::norm(keys);
        if let Ok(ephem) = self.ephemeral.lock() {
            for k in &norm {
                if let Some(t) = ephem.get(k) {
                    if !t.is_empty() {
                        return Some(t.clone());
                    }
                }
            }
        }
        if let Ok(saved) = self.tokens.lock() {
            for k in &norm {
                if let Some(t) = saved.get(k) {
                    if !t.is_empty() {
                        return Some(t.clone());
                    }
                }
            }
        }
        None
    }

    pub fn is_ephemeral_only(&self, keys: &[&str]) -> bool {
        let norm = Self::norm(keys);
        let in_ephem = self
            .ephemeral
            .lock()
            .map(|m| norm.iter().any(|k| m.get(k).map(|v| !v.is_empty()).unwrap_or(false)))
            .unwrap_or(false);
        let in_saved = self
            .tokens
            .lock()
            .map(|m| norm.iter().any(|k| m.get(k).map(|v| !v.is_empty()).unwrap_or(false)))
            .unwrap_or(false);
        in_ephem && !in_saved
    }

    pub fn save_ephemeral(&self, token: &str, keys: &[&str]) {
        let t = token.trim();
        let norm = Self::norm(keys);
        if t.is_empty() || norm.is_empty() {
            return;
        }
        if let Ok(mut ephem) = self.ephemeral.lock() {
            for k in norm {
                ephem.insert(k, t.to_string());
            }
        }
    }

    pub fn save_remembered(&self, token: &str, keys: &[&str]) {
        let t = token.trim();
        let norm = Self::norm(keys);
        if t.is_empty() || norm.is_empty() {
            return;
        }
        if let Ok(mut ephem) = self.ephemeral.lock() {
            for k in &norm {
                ephem.remove(k);
            }
        }
        let snapshot = {
            let mut saved = self.tokens.lock().unwrap();
            for k in norm {
                saved.insert(k, t.to_string());
            }
            saved.clone()
        };
        self.persist(&snapshot);
    }

    pub fn remove_all(&self, keys: &[&str]) {
        let norm = Self::norm(keys);
        if norm.is_empty() {
            return;
        }
        if let Ok(mut ephem) = self.ephemeral.lock() {
            for k in &norm {
                ephem.remove(k);
            }
        }
        let snapshot = {
            let mut saved = self.tokens.lock().unwrap();
            for k in norm {
                saved.remove(&k);
            }
            saved.clone()
        };
        self.persist(&snapshot);
    }

    pub fn clear_all(&self) {
        if let Ok(mut ephem) = self.ephemeral.lock() {
            ephem.clear();
        }
        let empty: HashMap<String, String> = {
            let mut saved = self.tokens.lock().unwrap();
            saved.clear();
            HashMap::new()
        };
        self.persist(&empty);
    }

    fn persist(&self, map: &HashMap<String, String>) {
        if let Ok(json) = serde_json::to_string_pretty(map) {
            let _ = crate::platform::secure_write_file(&self.file_path, json.as_bytes());
            let mut bak = self.file_path.as_os_str().to_os_string();
            bak.push(".bak");
            let _ = crate::platform::secure_write_file(Path::new(&bak), json.as_bytes());
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn host_access_survives_truncated_primary_via_backup_and_tolerant_schema() {
        let dir = std::env::temp_dir().join(format!("nd-ha-test-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        let file = dir.join("host_access.json");

        let s1 = HostAccessStore::load_or_create(file.clone());
        let orig_pwd = s1.current_password();
        let tok = s1.issue_client_token("dev-1", "iPad", "", true);
        assert!(s1.is_authorized(&tok));

        // Simulate interrupted upgrade truncating primary file: must recover from `.bak`!
        fs::write(&file, "").unwrap();
        let s2 = HostAccessStore::load_or_create(file.clone());
        assert_eq!(s2.current_password(), orig_pwd);
        assert!(s2.is_authorized(&tok));

        // Simulate legacy camelCase / partial fields without backup
        let _ = fs::remove_file(HostAccessStore::backup_path(&file));
        fs::write(
            &file,
            r#"{"password":"KEEP-9999","authorizedClients":[{"clientId":"c1","clientToken":"tok-abc"}]}"#,
        )
        .unwrap();
        let s3 = HostAccessStore::load_or_create(file.clone());
        assert_eq!(s3.current_password(), "KEEP-9999");
        assert!(s3.is_authorized("tok-abc"));
        assert!(!s3.require_same_account_password());

        // Toggle require_same_account_password and ensure it persists across reload
        s3.set_require_same_account_password(true);
        assert!(s3.require_same_account_password());
        let s4 = HostAccessStore::load_or_create(file.clone());
        assert!(s4.require_same_account_password());
        s4.set_require_same_account_password(false);
        let s5 = HostAccessStore::load_or_create(file.clone());
        assert!(!s5.require_same_account_password());

        let _ = fs::remove_dir_all(&dir);
    }
}
