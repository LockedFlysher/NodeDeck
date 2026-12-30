use anyhow::{anyhow, bail, Context, Result};
use rand::RngCore;
use reqwest::{Client, Identity};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::sync::OnceLock;
use std::time::Duration;

use crate::crypto::{self, ClientIdentity};

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SunshineServerStatus {
    pub hostname: String,
    pub app_version: String,
    pub gfe_version: String,
    pub http_port: u16,
    pub https_port: u16,
    pub pair_status: bool,
    pub pair_verified: bool,
    pub current_game: i32,
    pub server_codec_mode_support: i32,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SunshineAppItem {
    pub id: i32,
    pub title: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct LaunchResult {
    pub address: String,
    pub http_port: u16,
    pub https_port: u16,
    pub app_version: String,
    pub gfe_version: String,
    pub server_codec_mode_support: i32,
    pub rtsp_session_url: String,
    pub rikey_hex: String,
    pub rikey_id: u32,
    pub app_title: String,
}

fn shared_http_client() -> Result<&'static Client> {
    static HTTP_CLIENT: OnceLock<Client> = OnceLock::new();
    if let Some(c) = HTTP_CLIENT.get() {
        return Ok(c);
    }
    let built = Client::builder()
        .no_proxy()
        .pool_idle_timeout(Duration::from_secs(30))
        .build()?;
    Ok(HTTP_CLIENT.get_or_init(|| built))
}

fn build_mtls_client(identity: &ClientIdentity, timeout_secs: u64) -> Result<Client> {
    let mut combined = String::with_capacity(identity.cert_pem.len() + identity.key_pem.len() + 2);
    combined.push_str(&identity.cert_pem);
    if !combined.ends_with('\n') {
        combined.push('\n');
    }
    combined.push_str(&identity.key_pem);

    let id = Identity::from_pem(combined.as_bytes()).context("build rustls client identity PEM")?;
    Ok(Client::builder()
        .no_proxy()
        .use_rustls_tls()
        .danger_accept_invalid_certs(true)
        .max_tls_version(reqwest::tls::Version::TLS_1_2)
        .identity(id)
        .timeout(Duration::from_secs(timeout_secs))
        .build()?)
}

fn random_uuid_hex() -> String {
    let mut b = [0u8; 16];
    rand::thread_rng().fill_bytes(&mut b);
    hex::encode(b)
}

fn xml_tag(xml: &str, tag: &str) -> Option<String> {
    let open = format!("<{tag}>");
    let close = format!("</{tag}>");
    let start = xml.find(&open)? + open.len();
    let end = xml[start..].find(&close)? + start;
    Some(xml[start..end].trim().to_string())
}

fn xml_root_attr(xml: &str, attr: &str) -> Option<String> {
    let root_start = xml.find("<root")?;
    let root_end = xml[root_start..].find('>')? + root_start;
    let header = &xml[root_start..root_end];
    let pat = format!("{attr}=\"");
    let s = header.find(&pat)? + pat.len();
    let e = header[s..].find('"')? + s;
    Some(header[s..e].to_string())
}

fn parse_apps_xml(xml: &str) -> Vec<SunshineAppItem> {
    let mut out = Vec::new();
    let mut rest = xml;
    while let Some(s) = rest.find("<App>") {
        let after = &rest[s + 5..];
        let Some(e) = after.find("</App>") else { break };
        let block = &after[..e];
        if let (Some(id_s), Some(title)) = (xml_tag(block, "ID"), xml_tag(block, "AppTitle")) {
            if let Ok(id) = id_s.parse::<i32>() {
                out.push(SunshineAppItem { id, title });
            }
        }
        rest = &after[e + 6..];
    }
    out
}

/// Validates Sunshine / GameStream XML `<root status_code="...">` matching official
/// `moonlight-qt` `NvHTTP::verifyResponseStatus`. Returns `(status_code, detailed_message)`
/// preserving Sunshine's exact error message plus optional `<sunshine_error_code>` / `<sunshine_error_hint>`.
pub fn parse_response_status(xml: &str) -> (i32, String) {
    let code = xml_root_attr(xml, "status_code")
        .and_then(|s| s.parse::<i32>().ok())
        .unwrap_or(-1);
    let raw_msg = xml_root_attr(xml, "status_message").unwrap_or_default();
    let err_code = xml_tag(xml, "sunshine_error_code").unwrap_or_default();
    let hint = xml_tag(xml, "sunshine_error_hint").unwrap_or_default();
    let mut msg = raw_msg.trim().to_string();
    if !err_code.is_empty() && !msg.contains(&err_code) {
        msg = if msg.is_empty() {
            err_code
        } else {
            format!("[{err_code}] {msg}")
        };
    }
    if !hint.is_empty() && !msg.contains(&hint) {
        msg = if msg.is_empty() {
            hint
        } else {
            format!("{msg} ({hint})")
        };
    }
    (code, msg)
}

/// Official `moonlight-qt` `NvHTTP::getCurrentGame` semantics:
/// only treat `currentgame` as active when `<state>` ends with `_SERVER_BUSY` (or `<state>` is absent).
fn effective_current_game(xml: &str) -> i32 {
    if let Some(state) = xml_tag(xml, "state") {
        if !state.is_empty() && !state.ends_with("_SERVER_BUSY") {
            return 0;
        }
    }
    xml_tag(xml, "currentgame")
        .and_then(|s| s.parse::<i32>().ok())
        .unwrap_or(0)
}

pub async fn fetch_server_info(
    identity: &ClientIdentity,
    address: &str,
    http_port: u16,
    timeout_secs: u64,
    check_pair_status: bool,
) -> Result<SunshineServerStatus> {
    let http_client = shared_http_client()?;
    let http_timeout = Duration::from_secs(timeout_secs);
    let https_guess = http_port.saturating_sub(5).max(1);

    // Official moonlight-qt paved path: query HTTPS mTLS /serverinfo first when pair status is needed
    // (single round-trip gets PairStatus, state, currentgame, HttpsPort, ServerCodecModeSupport).
    let mut https_xml: Option<String> = None;
    let mut http_xml: Option<String> = None;

    if check_pair_status {
        let mtls = build_mtls_client(identity, timeout_secs.min(5).max(2))?;
        let https_url = format!(
            "https://{address}:{https_guess}/serverinfo?uniqueid={}&uuid={}",
            identity.unique_id,
            random_uuid_hex()
        );
        if let Ok(resp) = mtls.get(&https_url).send().await {
            if let Ok(text) = resp.text().await {
                if text.contains("<root") {
                    https_xml = Some(text);
                }
            }
        }
    }

    let https_ok_200 = https_xml
        .as_deref()
        .map(|x| xml_root_attr(x, "status_code").as_deref() != Some("401"))
        .unwrap_or(false);

    if !https_ok_200 {
        let http_url = format!(
            "http://{address}:{http_port}/serverinfo?uniqueid={}&uuid={}",
            identity.unique_id,
            random_uuid_hex()
        );
        if let Ok(resp) = http_client.get(&http_url).timeout(http_timeout).send().await {
            if let Ok(text) = resp.text().await {
                if text.contains("<root") {
                    http_xml = Some(text);
                }
            }
        }

        // Only retry HTTPS if HTTP revealed a different HttpsPort than our initial guess.
        if check_pair_status {
            let discovered_https = http_xml
                .as_deref()
                .and_then(|x| xml_tag(x, "HttpsPort"))
                .and_then(|s| s.parse::<u16>().ok())
                .filter(|&p| p > 0)
                .unwrap_or(https_guess);
            if discovered_https != https_guess {
                let mtls = build_mtls_client(identity, timeout_secs.min(4).max(2))?;
                let https_url = format!(
                    "https://{address}:{discovered_https}/serverinfo?uniqueid={}&uuid={}",
                    identity.unique_id,
                    random_uuid_hex()
                );
                if let Ok(resp) = mtls.get(&https_url).send().await {
                    if let Ok(text) = resp.text().await {
                        if text.contains("<root") {
                            https_xml = Some(text);
                        }
                    }
                }
            }
        }
    }

    let primary = https_xml
        .as_deref()
        .filter(|x| xml_root_attr(x, "status_code").as_deref() != Some("401"))
        .or(http_xml.as_deref())
        .or(https_xml.as_deref())
        .ok_or_else(|| anyhow!("No valid Sunshine /serverinfo response from {address}:{http_port}"))?;
    let meta = http_xml.as_deref().unwrap_or(primary);

    let hostname = xml_tag(primary, "hostname")
        .or_else(|| xml_tag(meta, "hostname"))
        .unwrap_or_else(|| address.to_string());
    let app_version = xml_tag(primary, "appversion")
        .or_else(|| xml_tag(meta, "appversion"))
        .unwrap_or_else(|| "7.1.431.0".to_string());
    let gfe_version = xml_tag(primary, "GfeVersion")
        .or_else(|| xml_tag(meta, "GfeVersion"))
        .unwrap_or_else(|| "3.23.0.74".to_string());
    let https_port = xml_tag(primary, "HttpsPort")
        .or_else(|| xml_tag(meta, "HttpsPort"))
        .and_then(|s| s.parse::<u16>().ok())
        .filter(|&p| p > 0)
        .unwrap_or(https_guess);
    let current_game = effective_current_game(primary);
    let codec_support = xml_tag(primary, "ServerCodecModeSupport")
        .or_else(|| xml_tag(meta, "ServerCodecModeSupport"))
        .and_then(|s| s.parse::<i32>().ok())
        .unwrap_or(0);

    // Sunshine HTTP always returns PairStatus=0; only HTTPS mutual TLS reflects true pairing state.
    let (pair_status, pair_verified) = if let Some(hxml) = https_xml.as_deref() {
        let code = xml_root_attr(hxml, "status_code");
        if xml_tag(hxml, "PairStatus").as_deref() == Some("1") {
            (true, true)
        } else if code.as_deref() == Some("401") || xml_tag(hxml, "PairStatus").as_deref() == Some("0") {
            (false, true)
        } else {
            (false, false)
        }
    } else {
        (false, false)
    };

    Ok(SunshineServerStatus {
        hostname,
        app_version,
        gfe_version,
        http_port,
        https_port,
        pair_status,
        pair_verified,
        current_game,
        server_codec_mode_support: codec_support,
    })
}

pub async fn fetch_app_list(
    identity: &ClientIdentity,
    address: &str,
    https_port: u16,
) -> Result<Vec<SunshineAppItem>> {
    let mtls = build_mtls_client(identity, 8)?;
    let url = format!(
        "https://{address}:{https_port}/applist?uniqueid={}&uuid={}",
        identity.unique_id,
        random_uuid_hex()
    );
    let xml = mtls.get(&url).send().await?.text().await?;
    let (code, msg) = parse_response_status(&xml);
    if code != 200 {
        bail!(
            "{}",
            if msg.is_empty() {
                format!("Sunshine /applist failed (status_code={code}).")
            } else {
                format!("Sunshine /applist error ({code}): {msg}")
            }
        );
    }
    Ok(parse_apps_xml(&xml))
}

pub async fn cancel_session(identity: &ClientIdentity, address: &str, https_port: u16) -> bool {
    let Ok(mtls) = build_mtls_client(identity, 5) else {
        return false;
    };
    for attempt in 0..2 {
        if attempt > 0 {
            tokio::time::sleep(Duration::from_millis(350)).await;
        }
        let url = format!(
            "https://{address}:{https_port}/cancel?uniqueid={}&uuid={}",
            identity.unique_id,
            random_uuid_hex()
        );
        if let Ok(resp) = mtls.get(&url).send().await {
            if resp.status().is_success() {
                if let Ok(xml) = resp.text().await {
                    let (code, _) = parse_response_status(&xml);
                    if code == 200 || xml.contains("<cancel>1</cancel>") {
                        return true;
                    }
                } else {
                    return true;
                }
            }
        }
    }
    false
}

async fn cancel_and_wait_until_free(
    identity: &ClientIdentity,
    address: &str,
    http_port: u16,
    https_port: u16,
) {
    cancel_session(identity, address, https_port).await;
    for _ in 0..8 {
        tokio::time::sleep(Duration::from_millis(300)).await;
        if let Ok(cur) = fetch_server_info(identity, address, http_port, 3, false).await {
            if cur.current_game == 0 {
                // Sunshine marks currentgame=0 on HTTP before its ENet control_server (UDP 47999)
                // and macOS/Windows capture pipeline finish draining a preempted WAN/relay peer.
                // Without this settle grace, a delayed CLIENT DISCONNECTED (~1.5s after /cancel)
                // can tear down the brand-new takeover session right after FIRST_FRAME_DECODED.
                tokio::time::sleep(Duration::from_millis(1800)).await;
                return;
            }
        }
    }
}

pub async fn launch_stream(
    identity: &ClientIdentity,
    address: &str,
    http_port: u16,
    preferred_app_title: &str,
    width: u32,
    height: u32,
    fps: u32,
) -> Result<LaunchResult> {
    let info = fetch_server_info(identity, address, http_port, 8, true).await?;
    if info.pair_verified && !info.pair_status {
        bail!("Host is not paired with this client. Please complete SSH or PIN pairing first.");
    }

    let apps = fetch_app_list(identity, address, info.https_port).await?;
    let target = apps
        .iter()
        .find(|a| a.title.eq_ignore_ascii_case(preferred_app_title))
        .or_else(|| apps.iter().find(|a| a.title.to_lowercase().contains("desktop")))
        .or_else(|| apps.first())
        .ok_or_else(|| anyhow!("No applications found on Sunshine host."))?;

    let mtls = build_mtls_client(identity, 20)?;

    // If host is genuinely BUSY, perform one clean /cancel so requested resolution/FPS applies on /launch.
    if info.current_game != 0 {
        cancel_and_wait_until_free(identity, address, http_port, info.https_port).await;
    }

    let mut rikey = [0u8; 16];
    rand::thread_rng().fill_bytes(&mut rikey);
    let rikey_hex = hex::encode(rikey);
    let rikey_id: u32 = (rand::random::<u32>() & 0x7FFF_FFFF).max(1);

    let make_qs = || {
        format!(
            "uniqueid={}&uuid={}&appid={}&mode={}x{}x{}&additionalStates=1&sops=0&rikey={}&rikeyid={}&localAudioPlayMode=0&surroundAudioInfo=196610&remoteControllersBitmap=15&gcmap=15&gcpersist=0&corever=1",
            identity.unique_id,
            random_uuid_hex(),
            target.id,
            width,
            height,
            fps,
            rikey_hex,
            rikey_id
        )
    };

    let launch_url = format!("https://{address}:{}/launch?{}", info.https_port, make_qs());
    let mut xml = mtls.get(&launch_url).send().await?.text().await?;
    let (mut status_code, mut status_msg) = parse_response_status(&xml);

    // Official paved path: ONLY retry after /cancel if Sunshine explicitly reports status_code=400
    // ("An app is already running"). Never mask 503 (encoder/display unavailable), 403, or 401!
    if status_code == 400 && status_msg.to_ascii_lowercase().contains("already running") {
        cancel_and_wait_until_free(identity, address, http_port, info.https_port).await;
        let retry_url = format!("https://{address}:{}/launch?{}", info.https_port, make_qs());
        xml = mtls.get(&retry_url).send().await?.text().await?;
        let parsed = parse_response_status(&xml);
        status_code = parsed.0;
        status_msg = parsed.1;

        if status_code == 400 && status_msg.to_ascii_lowercase().contains("already running") {
            let resume_url = format!("https://{address}:{}/resume?{}", info.https_port, make_qs());
            xml = mtls.get(&resume_url).send().await?.text().await?;
            let parsed = parse_response_status(&xml);
            status_code = parsed.0;
            status_msg = parsed.1;
        }
    }

    if status_code != 200 {
        let detail = if status_msg.is_empty() {
            format!("Sunshine declined stream launch (status_code={status_code}).")
        } else {
            format!("Sunshine error ({status_code}): {status_msg}")
        };
        bail!("{detail}");
    }

    let Some(rtsp_url) = xml_tag(&xml, "sessionUrl0").filter(|s| !s.trim().is_empty()) else {
        bail!("Sunshine returned HTTP 200 without RTSP sessionUrl0.");
    };

    Ok(LaunchResult {
        address: address.to_string(),
        http_port,
        https_port: info.https_port,
        app_version: info.app_version,
        gfe_version: info.gfe_version,
        server_codec_mode_support: info.server_codec_mode_support,
        rtsp_session_url: rtsp_url,
        rikey_hex,
        rikey_id,
        app_title: target.title.clone(),
    })
}

/// Full 5-step Sunshine/GameStream 4-digit PIN pairing fallback.
pub async fn pair_with_pin(
    identity: &ClientIdentity,
    address: &str,
    http_port: u16,
    pin: &str,
) -> Result<String> {
    let info = fetch_server_info(identity, address, http_port, 8, false).await?;
    let http = shared_http_client()?;
    let pair_timeout = Duration::from_secs(120);
    let mtls = build_mtls_client(identity, 20)?;

    let mut salt = [0u8; 16];
    rand::thread_rng().fill_bytes(&mut salt);
    let salt_hex = hex::encode(salt);
    let client_cert_hex = hex::encode(identity.cert_pem.as_bytes());

    // Step 1: getservercert (host waits for user to enter PIN on web UI)
    let url1 = format!(
        "http://{address}:{http_port}/pair?uniqueid={}&uuid={}&devicename=roth&updateState=1&phrase=getservercert&salt={salt_hex}&clientcert={client_cert_hex}",
        identity.unique_id,
        random_uuid_hex()
    );
    let xml1 = http.get(&url1).timeout(pair_timeout).send().await?.text().await?;
    if xml_tag(&xml1, "paired").as_deref() != Some("1") {
        let msg = xml_root_attr(&xml1, "status_message").unwrap_or_else(|| "PIN pairing rejected in step 1.".into());
        bail!("{msg}");
    }
    let plaincert_hex = xml_tag(&xml1, "plaincert")
        .ok_or_else(|| anyhow!("Missing plaincert from Sunshine host"))?;
    let server_cert_bytes = hex::decode(plaincert_hex)?;
    let server_cert_pem = String::from_utf8(server_cert_bytes)?;

    // Derive AES-128 key = SHA256(salt + pin)[0..16]
    let mut hasher = Sha256::new();
    hasher.update(salt);
    hasher.update(pin.as_bytes());
    let aes_key = &hasher.finalize()[..16];

    // Step 2: clientchallenge
    let mut challenge = [0u8; 16];
    rand::thread_rng().fill_bytes(&mut challenge);
    let enc_challenge = crypto::aes128_ecb_crypt(aes_key, &challenge, true)?;
    let url2 = format!(
        "http://{address}:{http_port}/pair?uniqueid={}&uuid={}&devicename=roth&updateState=1&clientchallenge={}",
        identity.unique_id,
        random_uuid_hex(),
        hex::encode(&enc_challenge)
    );
    let xml2 = http.get(&url2).timeout(pair_timeout).send().await?.text().await?;
    let chall_resp_hex = xml_tag(&xml2, "challengeresponse")
        .ok_or_else(|| anyhow!("Missing challengeresponse in step 2"))?;
    let chall_resp_dec = crypto::aes128_ecb_crypt(aes_key, &hex::decode(chall_resp_hex)?, false)?;
    if chall_resp_dec.len() < 48 {
        bail!("Short decrypted challengeresponse ({} bytes)", chall_resp_dec.len());
    }
    let server_challenge = &chall_resp_dec[32..48];

    // Step 3: serverchallengeresp
    let client_sig = crypto::x509_get_signature(&identity.cert_pem)?;
    let mut client_secret = [0u8; 16];
    rand::thread_rng().fill_bytes(&mut client_secret);
    let mut h3 = Sha256::new();
    h3.update(server_challenge);
    h3.update(&client_sig);
    h3.update(client_secret);
    let resp_hash = h3.finalize();
    let enc_resp_hash = crypto::aes128_ecb_crypt(aes_key, &resp_hash, true)?;
    let url3 = format!(
        "http://{address}:{http_port}/pair?uniqueid={}&uuid={}&devicename=roth&updateState=1&serverchallengeresp={}",
        identity.unique_id,
        random_uuid_hex(),
        hex::encode(&enc_resp_hash)
    );
    let xml3 = http.get(&url3).timeout(pair_timeout).send().await?.text().await?;
    if xml_tag(&xml3, "paired").as_deref() != Some("1") {
        bail!("Pairing failed at step 3 (wrong PIN?)");
    }
    let _ = server_cert_pem;

    // Step 4: clientpairingsecret
    let signed_secret = crypto::rsa_sha256_sign_file(&identity.key_path, &client_secret)?;
    let mut secret_payload = Vec::with_capacity(16 + signed_secret.len());
    secret_payload.extend_from_slice(&client_secret);
    secret_payload.extend_from_slice(&signed_secret);
    let url4 = format!(
        "http://{address}:{http_port}/pair?uniqueid={}&uuid={}&devicename=roth&updateState=1&clientpairingsecret={}",
        identity.unique_id,
        random_uuid_hex(),
        hex::encode(&secret_payload)
    );
    let xml4 = http.get(&url4).timeout(pair_timeout).send().await?.text().await?;
    if xml_tag(&xml4, "paired").as_deref() != Some("1") {
        bail!("Pairing failed at step 4");
    }

    // Step 5: HTTPS pairchallenge
    let url5 = format!(
        "https://{address}:{}/pair?uniqueid={}&uuid={}&devicename=roth&updateState=1&phrase=pairchallenge",
        info.https_port,
        identity.unique_id,
        random_uuid_hex()
    );
    let xml5 = mtls.get(&url5).send().await?.text().await?;
    if xml_tag(&xml5, "paired").as_deref() != Some("1") {
        bail!("HTTPS pairchallenge verification failed");
    }

    Ok(info.hostname)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_sunshine_503_encoder_error_without_masking() {
        let xml = r#"<?xml version="1.0" encoding="utf-8"?><root status_code="503" status_message="The configured video encoder is not available on this system."><sunshine_error_code>CONFIGURED_ENCODER_UNAVAILABLE</sunshine_error_code><sunshine_error_hint>Set the video encoder to Auto.</sunshine_error_hint><gamesession>0</gamesession></root>"#;
        let (code, msg) = parse_response_status(xml);
        assert_eq!(code, 503);
        assert!(msg.contains("CONFIGURED_ENCODER_UNAVAILABLE"));
        assert!(msg.contains("The configured video encoder is not available"));
        assert!(msg.contains("Set the video encoder to Auto."));
    }

    #[test]
    fn respects_server_free_state_for_effective_current_game() {
        let free_xml = r#"<root status_code="200"><state>SUNSHINE_SERVER_FREE</state><currentgame>958645192</currentgame></root>"#;
        assert_eq!(effective_current_game(free_xml), 0);
        let busy_xml = r#"<root status_code="200"><state>SUNSHINE_SERVER_BUSY</state><currentgame>958645192</currentgame></root>"#;
        assert_eq!(effective_current_game(busy_xml), 958645192);
    }
}
