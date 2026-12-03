use anyhow::{bail, Context, Result};
use rand::RngCore;
use std::ffi::CString;
use std::fs;
use std::path::{Path, PathBuf};

extern "C" {
    fn nd_win_generate_client_cert(cert_path: *const std::ffi::c_char, key_path: *const std::ffi::c_char) -> i32;
    fn nd_x509_get_signature(cert_pem: *const std::ffi::c_char, out_sig: *mut u8, max_len: usize) -> i32;
    fn nd_rsa_sha256_sign_file(
        key_path: *const std::ffi::c_char,
        data: *const u8,
        data_len: usize,
        out_sig: *mut u8,
        max_len: usize,
    ) -> i32;
    fn nd_aes128_ecb_crypt(
        key16: *const u8,
        in_data: *const u8,
        in_len: usize,
        out_data: *mut u8,
        encrypt: i32,
    ) -> i32;
}

#[derive(Debug, Clone)]
pub struct ClientIdentity {
    pub cert_pem: String,
    pub key_pem: String,
    #[allow(dead_code)]
    pub cert_path: PathBuf,
    pub key_path: PathBuf,
    pub unique_id: String,
}

pub fn ensure_client_identity(state_dir: &Path) -> Result<ClientIdentity> {
    fs::create_dir_all(state_dir)?;
    let cert_path = state_dir.join("client.pem");
    let key_path = state_dir.join("client.key");
    let uid_path = state_dir.join("uniqueid.txt");

    // Seamlessly migrate legacy Linux Moonlight identity (~/.config/nodedeck/moonlight/client.crt + client.key + uniqueid.txt)
    // so existing Linux .deb users retain all paired Sunshine hosts on upgrade (even if an earlier build
    // created an unpaired client.pem before this migration marker existed).
    let legacy_dir = state_dir.join("moonlight");
    let migrated_marker = state_dir.join(".moonlight_identity_migrated");
    if !migrated_marker.is_file() {
        let legacy_cert = [legacy_dir.join("client.crt"), legacy_dir.join("client.pem")]
            .into_iter()
            .find(|p| p.is_file());
        let legacy_key = [legacy_dir.join("client.key"), legacy_dir.join("key.pem")]
            .into_iter()
            .find(|p| p.is_file());
        let legacy_uid = legacy_dir.join("uniqueid.txt");
        if let (Some(lc), Some(lk)) = (legacy_cert, legacy_key) {
            if fs::copy(&lc, &cert_path).is_ok() && fs::copy(&lk, &key_path).is_ok() {
                if legacy_uid.is_file() {
                    let _ = fs::copy(&legacy_uid, &uid_path);
                }
                #[cfg(unix)]
                {
                    use std::os::unix::fs::PermissionsExt;
                    let _ = fs::set_permissions(&key_path, fs::Permissions::from_mode(0o600));
                }
                let _ = fs::write(&migrated_marker, "1");
            }
        }
    }

    if !cert_path.is_file() || !key_path.is_file() {
        let c_cert = CString::new(cert_path.to_string_lossy().as_bytes())?;
        let c_key = CString::new(key_path.to_string_lossy().as_bytes())?;
        let rc = unsafe { nd_win_generate_client_cert(c_cert.as_ptr(), c_key.as_ptr()) };
        if rc != 0 {
            bail!("Failed to generate Moonlight RSA-2048 client certificate (code {rc})");
        }
    }

    let unique_id = if let Ok(existing) = fs::read_to_string(&uid_path) {
        let trimmed = existing.trim().to_string();
        if trimmed.len() == 16 {
            trimmed
        } else {
            generate_and_save_uid(&uid_path)?
        }
    } else {
        generate_and_save_uid(&uid_path)?
    };

    let cert_pem = fs::read_to_string(&cert_path).context("read client.pem")?;
    let key_pem = fs::read_to_string(&key_path).context("read client.key")?;
    Ok(ClientIdentity {
        cert_pem,
        key_pem,
        cert_path,
        key_path,
        unique_id,
    })
}

fn generate_and_save_uid(path: &Path) -> Result<String> {
    let mut bytes = [0u8; 8];
    rand::thread_rng().fill_bytes(&mut bytes);
    let uid = hex::encode(bytes);
    fs::write(path, &uid)?;
    Ok(uid)
}

pub fn x509_get_signature(cert_pem: &str) -> Result<Vec<u8>> {
    let c_pem = CString::new(cert_pem)?;
    let mut buf = vec![0u8; 1024];
    let n = unsafe { nd_x509_get_signature(c_pem.as_ptr(), buf.as_mut_ptr(), buf.len()) };
    if n <= 0 {
        bail!("Failed to extract X.509 signature (code {n})");
    }
    buf.truncate(n as usize);
    Ok(buf)
}

pub fn rsa_sha256_sign_file(key_path: &Path, data: &[u8]) -> Result<Vec<u8>> {
    let c_key = CString::new(key_path.to_string_lossy().as_bytes())?;
    let mut buf = vec![0u8; 1024];
    let n = unsafe {
        nd_rsa_sha256_sign_file(c_key.as_ptr(), data.as_ptr(), data.len(), buf.as_mut_ptr(), buf.len())
    };
    if n <= 0 {
        bail!("Failed to sign challenge with RSA-SHA256 (code {n})");
    }
    buf.truncate(n as usize);
    Ok(buf)
}

pub fn aes128_ecb_crypt(key16: &[u8], input: &[u8], encrypt: bool) -> Result<Vec<u8>> {
    if key16.len() < 16 || input.is_empty() || input.len() % 16 != 0 {
        bail!("Invalid AES-128-ECB input dimensions");
    }
    let mut out = vec![0u8; input.len()];
    let n = unsafe {
        nd_aes128_ecb_crypt(
            key16.as_ptr(),
            input.as_ptr(),
            input.len(),
            out.as_mut_ptr(),
            if encrypt { 1 } else { 0 },
        )
    };
    if n <= 0 {
        bail!("AES-128-ECB failed (code {n})");
    }
    out.truncate(n as usize);
    Ok(out)
}
