use anyhow::{anyhow, bail, Context, Result};
use rand::RngCore;
use reqwest::{Client, Identity};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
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

fn build_http_client(timeout_secs: u64) -> Result<Client> {
    Ok(Client::builder()
        .no_proxy()
        .timeout(Duration::from_secs(timeout_secs))
        .build()?)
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

pub async fn fetch_server_info(
    identity: &ClientIdentity,
    address: &str,
    http_port: u16,
    timeout_secs: u64,
    check_pair_status: bool,
) -> Result<SunshineServerStatus> {
    let http_client = build_http_client(timeout_secs)?;
    let https_guess = http_port.saturating_sub(5).max(1);
    let uuid = random_uuid_hex();

    let http_url = format!(
        "http://{address}:{http_port}/serverinfo?uniqueid={}&uuid={uuid}",
        identity.unique_id
    );
    let http_xml = match http_client.get(&http_url).send().await {
        Ok(resp) => resp.text().await.ok().filter(|t| t.contains("<root")),
        Err(_) => None,
    };

    let resolved_https_port = http_xml
        .as_deref()
        .and_then(|x| xml_tag(x, "HttpsPort"))
        .and_then(|s| s.parse::<u16>().ok())
        .filter(|&p| p > 0)
        .unwrap_or(https_guess);

    let https_xml = if check_pair_status || http_xml.is_none() {
        let mtls = build_mtls_client(identity, timeout_secs.min(4).max(2))?;
        let https_url = format!(
            "https://{address}:{resolved_https_port}/serverinfo?uniqueid={}&uuid={}",
            identity.unique_id,
            random_uuid_hex()
        );
        match mtls.get(&https_url).send().await {
            Ok(resp) => resp.text().await.ok().filter(|t| t.contains("<root")),
            Err(_) => None,
        }
    } else {
        None
    };

    let primary = https_xml
        .as_deref()
        .or(http_xml.as_deref())
        .ok_or_else(|| anyhow!("No valid Sunshine /serverinfo response from {address}:{http_port}"))?;
    let meta = http_xml.as_deref().unwrap_or(primary);

    let hostname = xml_tag(meta, "hostname")
        .or_else(|| xml_tag(primary, "hostname"))
        .unwrap_or_else(|| address.to_string());
    let app_version = xml_tag(meta, "appversion")
        .or_else(|| xml_tag(primary, "appversion"))
        .unwrap_or_else(|| "7.1.431.0".to_string());
    let gfe_version = xml_tag(meta, "GfeVersion")
        .or_else(|| xml_tag(primary, "GfeVersion"))
        .unwrap_or_else(|| "3.23.0.74".to_string());
    let https_port = xml_tag(meta, "HttpsPort")
        .or_else(|| xml_tag(primary, "HttpsPort"))
        .and_then(|s| s.parse::<u16>().ok())
        .filter(|&p| p > 0)
        .unwrap_or(https_guess);
    let current_game = xml_tag(primary, "currentgame")
        .or_else(|| xml_tag(meta, "currentgame"))
        .and_then(|s| s.parse::<i32>().ok())
        .unwrap_or(0);
    let codec_support = xml_tag(meta, "ServerCodecModeSupport")
        .or_else(|| xml_tag(primary, "ServerCodecModeSupport"))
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
    Ok(parse_apps_xml(&xml))
}

pub async fn cancel_session(identity: &ClientIdentity, address: &str, https_port: u16) {
    if let Ok(mtls) = build_mtls_client(identity, 5) {
        let url = format!(
            "https://{address}:{https_port}/cancel?uniqueid={}&uuid={}",
            identity.unique_id,
            random_uuid_hex()
        );
        let _ = mtls.get(&url).send().await;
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

    // Always cancel stale busy session before /launch so requested resolution/FPS takes effect cleanly.
    // macOS Sunshine (ScreenCaptureKit + VideoToolbox) needs ~800ms to tear down cleanly before a fresh /launch.
    if info.current_game != 0 {
        cancel_session(identity, address, info.https_port).await;
        // Wait until Sunshine actually finishes tearing down the prior session (up to 3.2s)
        // plus a short settle pause so macOS ScreenCaptureKit + ENet sockets close cleanly.
        for _ in 0..10 {
            tokio::time::sleep(Duration::from_millis(300)).await;
            if let Ok(cur) = fetch_server_info(identity, address, http_port, 3, false).await {
                if cur.current_game == 0 {
                    break;
                }
            }
        }
        tokio::time::sleep(Duration::from_millis(450)).await;
    }

    let mut rikey = [0u8; 16];
    rand::thread_rng().fill_bytes(&mut rikey);
    let rikey_hex = hex::encode(rikey);
    let rikey_id: u32 = (rand::random::<u32>() & 0x7FFF_FFFF).max(1);

    let qs = format!(
        "uniqueid={}&uuid={}&appid={}&mode={}x{}x{}&additionalStates=1&sops=0&rikey={}&rikeyid={}&localAudioPlayMode=0&surroundAudioInfo=196610&remoteControllersBitmap=0&gcmap=0&gcpersist=0&corever=1",
        identity.unique_id,
        random_uuid_hex(),
        target.id,
        width,
        height,
        fps,
        rikey_hex,
        rikey_id
    );

    let launch_url = format!("https://{address}:{}/launch?{qs}", info.https_port);
    let mut xml = mtls.get(&launch_url).send().await?.text().await?;
    let mut rtsp_opt = xml_tag(&xml, "sessionUrl0").filter(|s| !s.trim().is_empty());

    if rtsp_opt.is_none() {
        // Retry once after explicit /cancel in case host was still tearing down a previous session
        cancel_session(identity, address, info.https_port).await;
        tokio::time::sleep(Duration::from_millis(900)).await;
        xml = mtls.get(&launch_url).send().await?.text().await?;
        rtsp_opt = xml_tag(&xml, "sessionUrl0").filter(|s| !s.trim().is_empty());
    }

    if rtsp_opt.is_none() {
        let resume_url = format!("https://{address}:{}/resume?{qs}", info.https_port);
        xml = mtls.get(&resume_url).send().await?.text().await?;
        rtsp_opt = xml_tag(&xml, "sessionUrl0").filter(|s| !s.trim().is_empty());
    }

    let Some(rtsp_url) = rtsp_opt else {
        let msg = xml_root_attr(&xml, "status_message")
            .filter(|s| !s.is_empty())
            .unwrap_or_else(|| "Sunshine declined stream launch (no RTSP session URL returned).".to_string());
        bail!("{msg}");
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
    let http = build_http_client(120)?;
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
    let xml1 = http.get(&url1).send().await?.text().await?;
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
    let xml2 = http.get(&url2).send().await?.text().await?;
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
    let xml3 = http.get(&url3).send().await?.text().await?;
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
    let xml4 = http.get(&url4).send().await?.text().await?;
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
