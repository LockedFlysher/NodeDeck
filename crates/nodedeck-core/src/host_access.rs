use crate::peer_protocol::constant_time_eq;
use serde::{Deserialize, Serialize};
use std::collections::HashMap;
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::time::{SystemTime, UNIX_EPOCH};

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct AuthorizedPeerClient {
    pub client_id: String,
    pub device_name: String,
    pub client_token: String,
    pub cert_pem: String,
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
    authorized_clients: Vec<AuthorizedPeerClient>,
}

struct StoreInner {
    password: String,
    authorized_clients: Vec<AuthorizedPeerClient>,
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
    pub fn load_or_create(file_path: PathBuf) -> Self {
        if let Ok(raw) = fs::read_to_string(&file_path) {
            if let Ok(decoded) = serde_json::from_str::<DiskPayload>(&raw) {
                let pwd = decoded.password.trim().to_string();
                if !pwd.is_empty() {
                    return Self {
                        file_path,
                        inner: Mutex::new(StoreInner {
                            password: pwd,
                            authorized_clients: decoded.authorized_clients,
                            ephemeral_clients: HashMap::new(),
                            failed_attempts_by_ip: HashMap::new(),
                        }),
                    };
                }
            }
        }
        let generated = Self::generate_access_code();
        let payload = DiskPayload {
            password: generated.clone(),
            authorized_clients: Vec::new(),
        };
        Self::persist(&file_path, &payload);
        Self {
            file_path,
            inner: Mutex::new(StoreInner {
                password: generated,
                authorized_clients: Vec::new(),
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

    fn persist(path: &Path, payload: &DiskPayload) {
        if let Ok(json) = serde_json::to_string_pretty(payload) {
            let _ = crate::platform::secure_write_file(path, json.as_bytes());
        }
    }

    pub fn current_password(&self) -> String {
        self.inner.lock().unwrap().password.clone()
    }

    /// Reloads `password` and `authorized_clients` from disk if another process
    /// (e.g. CLI or desktop GUI) updated `host_access.json`, while preserving
    /// in-memory ephemeral tokens and IP rate-limit counters.
    pub fn sync_from_disk(&self) {
        if let Ok(raw) = fs::read_to_string(&self.file_path) {
            if let Ok(decoded) = serde_json::from_str::<DiskPayload>(&raw) {
                let pwd = decoded.password.trim().to_string();
                if !pwd.is_empty() {
                    let mut st = self.inner.lock().unwrap();
                    if st.password != pwd {
                        st.password = pwd;
                        st.ephemeral_clients.clear();
                    }
                    st.authorized_clients = decoded.authorized_clients;
                }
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
        if constant_time_eq(trimmed, &st.password) {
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
        if st.ephemeral_clients.keys().any(|k| constant_time_eq(k, trimmed)) {
            return true;
        }
        st.authorized_clients
            .iter()
            .any(|c| constant_time_eq(&c.client_token, trimmed))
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
                .any(|c| constant_time_eq(&c.client_token, trimmed))
            {
                Some(DiskPayload {
                    password: st.password.clone(),
                    authorized_clients: st.authorized_clients.clone(),
                })
            } else {
                let matched_key = st
                    .ephemeral_clients
                    .keys()
                    .find(|k| constant_time_eq(k, trimmed))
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
                .find(|k| constant_time_eq(k, trimmed))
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
                .position(|c| constant_time_eq(&c.client_token, trimmed))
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
        }
    }
}
