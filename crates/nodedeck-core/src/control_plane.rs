use reqwest::Client;
use serde_json::{json, Value};
use std::time::Duration;
use thiserror::Error;

use crate::models::{
    CollabCreateResponse, CollabInspectResponse, ControlPlaneActivateResponse,
    ControlPlaneCommandStatus, ControlPlaneStateResponse, GuestJoinResponse, RoomPortRule,
    RoomSingleResponse, RoomsListResponse,
};

#[derive(Debug, Error)]
pub enum ControlPlaneError {
    #[error("network error: {0}")]
    Network(#[from] reqwest::Error),
    #[error("server error (HTTP {status}): {message}")]
    Server { status: u16, message: String },
}

impl ControlPlaneError {
    pub fn status_code(&self) -> Option<u16> {
        match self {
            ControlPlaneError::Server { status, .. } if *status > 0 => Some(*status),
            _ => None,
        }
    }

    pub fn is_unauthorized(&self) -> bool {
        self.status_code() == Some(401)
    }

    pub fn is_not_found(&self) -> bool {
        self.status_code() == Some(404)
    }
}

/// Pure-Rust (`rustls`) Control Plane API client shared across macOS, Linux, Windows, and Android.
/// Zero dependency on host OpenSSL / LibreSSL libraries.
/// Uses direct-first networking (`no_proxy`) with short keep-alive idle timeout (20s) to avoid
/// stale-socket resets behind reverse proxies and broken local Clash/WinHTTP rules, with automatic
/// retry + system-proxy fallback for corporate networks.
#[derive(Debug, Clone)]
pub struct ControlPlaneClient {
    http_direct: Client,
    http_proxy: Client,
}

impl Default for ControlPlaneClient {
    fn default() -> Self {
        Self::new()
    }
}

impl ControlPlaneClient {
    pub fn new() -> Self {
        let http_direct = Client::builder()
            .connect_timeout(Duration::from_secs(6))
            .timeout(Duration::from_secs(15))
            .pool_idle_timeout(Duration::from_secs(20))
            .tcp_keepalive(Duration::from_secs(15))
            .no_proxy()
            .user_agent("NodeDeckCore/3.2")
            .build()
            .expect("failed to build direct rustls reqwest client");
        let http_proxy = Client::builder()
            .connect_timeout(Duration::from_secs(6))
            .timeout(Duration::from_secs(15))
            .pool_idle_timeout(Duration::from_secs(20))
            .tcp_keepalive(Duration::from_secs(15))
            .user_agent("NodeDeckCore/3.2")
            .build()
            .expect("failed to build proxy-aware rustls reqwest client");
        Self {
            http_direct,
            http_proxy,
        }
    }

    pub async fn register(
        &self,
        server_url: &str,
        username: &str,
        password: &str,
        invite_code: &str,
        device_id: &str,
        device_name: &str,
        platform: &str,
        role: &str,
        ssh_user: &str,
        lan_ips: &[String],
    ) -> Result<ControlPlaneStateResponse, ControlPlaneError> {
        let mac_addresses = crate::wol::discover_local_mac_addresses();
        let payload = json!({
            "username": username,
            "password": password,
            "invite_code": invite_code,
            "device_id": device_id,
            "device_name": device_name,
            "platform": platform,
            "role": role,
            "ssh_user": ssh_user,
            "ssh_port": 22,
            "lan_ips": lan_ips,
            "mac_addresses": mac_addresses,
        });
        self.post_json(server_url, "/api/v1/auth/register", &payload, None)
            .await
    }

    pub async fn login(
        &self,
        server_url: &str,
        username: &str,
        password: &str,
        device_id: &str,
        device_name: &str,
        platform: &str,
        role: &str,
        ssh_user: &str,
        lan_ips: &[String],
    ) -> Result<ControlPlaneStateResponse, ControlPlaneError> {
        let mac_addresses = crate::wol::discover_local_mac_addresses();
        let payload = json!({
            "username": username,
            "password": password,
            "device_id": device_id,
            "device_name": device_name,
            "platform": platform,
            "role": role,
            "ssh_user": ssh_user,
            "ssh_port": 22,
            "lan_ips": lan_ips,
            "mac_addresses": mac_addresses,
        });
        self.post_json(server_url, "/api/v1/auth/login", &payload, None)
            .await
    }

    pub async fn logout(
        &self,
        server_url: &str,
        token: &str,
    ) -> Result<(), ControlPlaneError> {
        if token.trim().is_empty() {
            return Ok(());
        }
        let _: Value = self
            .post_json(server_url, "/api/v1/auth/logout", &json!({}), Some(token))
            .await?;
        Ok(())
    }

    #[allow(clippy::too_many_arguments)]
    pub async fn heartbeat(
        &self,
        server_url: &str,
        token: &str,
        device_name: &str,
        platform: &str,
        role: &str,
        ssh_user: &str,
        ssh_port: u16,
        sunshine_http_port: u16,
        sunshine_https_port: u16,
        sunshine_enabled: bool,
        lan_ips: &[String],
    ) -> Result<ControlPlaneStateResponse, ControlPlaneError> {
        let mac_addresses = crate::wol::discover_local_mac_addresses();
        let payload = json!({
            "device_name": device_name,
            "platform": platform,
            "role": role,
            "ssh_user": ssh_user,
            "ssh_port": ssh_port,
            "sunshine_http_port": sunshine_http_port,
            "sunshine_https_port": sunshine_https_port,
            "sunshine_enabled": sunshine_enabled,
            "lan_ips": lan_ips,
            "mac_addresses": mac_addresses,
        });
        self.post_json(server_url, "/api/v1/devices/heartbeat", &payload, Some(token))
            .await
    }

    pub async fn register_client_cert(
        &self,
        server_url: &str,
        token: &str,
        device_name: &str,
        unique_id: &str,
        cert_pem: &str,
    ) -> Result<(), ControlPlaneError> {
        let payload = json!({
            "device_name": device_name,
            "unique_id": unique_id,
            "cert_pem": cert_pem,
        });
        let _: Value = self
            .post_json(server_url, "/api/v1/certs/register", &payload, Some(token))
            .await?;
        Ok(())
    }

    pub async fn register_ssh_public_key(
        &self,
        server_url: &str,
        token: &str,
        device_name: &str,
        public_key: &str,
    ) -> Result<(), ControlPlaneError> {
        let payload = json!({
            "device_name": device_name,
            "public_key": public_key,
        });
        let _: Value = self
            .post_json(server_url, "/api/v1/ssh-keys/register", &payload, Some(token))
            .await?;
        Ok(())
    }

    pub async fn activate_device(
        &self,
        server_url: &str,
        token: &str,
        target_device_id: &str,
        target_name: &str,
        target_ip: &str,
        action: &str,
    ) -> Result<ControlPlaneActivateResponse, ControlPlaneError> {
        let payload = json!({
            "target_device_id": target_device_id,
            "target_name": target_name,
            "target_ip": target_ip,
            "action": action,
        });
        self.post_json(server_url, "/api/v1/devices/activate", &payload, Some(token))
            .await
    }

    pub async fn get_command_status(
        &self,
        server_url: &str,
        token: &str,
        command_id: i64,
    ) -> Result<ControlPlaneCommandStatus, ControlPlaneError> {
        self.send_json(
            reqwest::Method::GET,
            server_url,
            &format!("/api/v1/commands/{command_id}"),
            None,
            Some(token),
            None,
        )
        .await
    }

    pub async fn ack_command(
        &self,
        server_url: &str,
        token: &str,
        command_id: i64,
        status: &str,
        result: Value,
    ) -> Result<(), ControlPlaneError> {
        let payload = json!({
            "status": status,
            "result": result,
        });
        let _: Value = self
            .post_json(
                server_url,
                &format!("/api/v1/commands/{command_id}/ack"),
                &payload,
                Some(token),
            )
            .await?;
        Ok(())
    }

    pub async fn list_rooms(
        &self,
        server_url: &str,
        token: &str,
    ) -> Result<RoomsListResponse, ControlPlaneError> {
        self.send_json(
            reqwest::Method::GET,
            server_url,
            "/api/v1/rooms",
            None,
            Some(token),
            None,
        )
        .await
    }

    pub async fn create_room(
        &self,
        server_url: &str,
        token: &str,
        name: &str,
        game_name: &str,
        password: &str,
        exposed_ports: &[RoomPortRule],
    ) -> Result<RoomSingleResponse, ControlPlaneError> {
        let ports_json: Vec<Value> = exposed_ports
            .iter()
            .map(|p| json!({"port": p.port, "protocol": p.protocol, "label": p.label}))
            .collect();
        let payload = json!({
            "name": name,
            "game_name": game_name,
            "password": password,
            "exposed_ports": ports_json,
            "activate": true,
        });
        self.post_json(server_url, "/api/v1/rooms", &payload, Some(token))
            .await
    }

    pub async fn join_room(
        &self,
        server_url: &str,
        token: &str,
        room_code: &str,
        password: &str,
    ) -> Result<RoomSingleResponse, ControlPlaneError> {
        let payload = json!({
            "room_code": room_code,
            "password": password,
            "activate": true,
        });
        self.post_json(server_url, "/api/v1/rooms/join", &payload, Some(token))
            .await
    }

    pub async fn activate_room(
        &self,
        server_url: &str,
        token: &str,
        room_id: &str,
    ) -> Result<RoomSingleResponse, ControlPlaneError> {
        self.post_json(
            server_url,
            &format!("/api/v1/rooms/{room_id}/activate"),
            &json!({}),
            Some(token),
        )
        .await
    }

    pub async fn deactivate_room(
        &self,
        server_url: &str,
        token: &str,
        room_id: &str,
    ) -> Result<RoomSingleResponse, ControlPlaneError> {
        self.post_json(
            server_url,
            &format!("/api/v1/rooms/{room_id}/deactivate"),
            &json!({}),
            Some(token),
        )
        .await
    }

    pub async fn update_room_ports(
        &self,
        server_url: &str,
        token: &str,
        room_id: &str,
        game_name: Option<&str>,
        exposed_ports: &[RoomPortRule],
    ) -> Result<RoomSingleResponse, ControlPlaneError> {
        let ports_json: Vec<Value> = exposed_ports
            .iter()
            .map(|p| json!({"port": p.port, "protocol": p.protocol, "label": p.label}))
            .collect();
        let mut payload = json!({ "exposed_ports": ports_json });
        if let Some(g) = game_name {
            if !g.trim().is_empty() {
                payload["game_name"] = json!(g.trim());
            }
        }
        self.post_json(
            server_url,
            &format!("/api/v1/rooms/{room_id}/ports"),
            &payload,
            Some(token),
        )
        .await
    }

    pub async fn transfer_room_host(
        &self,
        server_url: &str,
        token: &str,
        room_id: &str,
        user_id: i64,
        device_id: &str,
    ) -> Result<RoomSingleResponse, ControlPlaneError> {
        let payload = json!({
            "user_id": user_id,
            "device_id": device_id,
        });
        self.post_json(
            server_url,
            &format!("/api/v1/rooms/{room_id}/transfer-host"),
            &payload,
            Some(token),
        )
        .await
    }

    pub async fn kick_room_member(
        &self,
        server_url: &str,
        token: &str,
        room_id: &str,
        user_id: i64,
        guest_id: i64,
        device_id: &str,
    ) -> Result<RoomSingleResponse, ControlPlaneError> {
        let payload = json!({
            "user_id": user_id,
            "guest_id": guest_id,
            "device_id": device_id,
        });
        self.post_json(
            server_url,
            &format!("/api/v1/rooms/{room_id}/kick"),
            &payload,
            Some(token),
        )
        .await
    }

    pub async fn guest_join_room(
        &self,
        server_url: &str,
        room_code: &str,
        password: &str,
        guest_name: &str,
        device_id: &str,
        device_name: &str,
        platform: &str,
    ) -> Result<GuestJoinResponse, ControlPlaneError> {
        let payload = json!({
            "room_code": room_code,
            "password": password,
            "guest_name": guest_name,
            "device_id": device_id,
            "device_name": device_name,
            "platform": platform,
        });
        self.post_json(server_url, "/api/v1/rooms/guest-join", &payload, None)
            .await
    }

    pub async fn guest_get_room(
        &self,
        server_url: &str,
        guest_token: &str,
    ) -> Result<RoomSingleResponse, ControlPlaneError> {
        self.send_json(
            reqwest::Method::GET,
            server_url,
            "/api/v1/guest/room",
            None,
            None,
            Some(guest_token),
        )
        .await
    }

    pub async fn guest_leave_room(
        &self,
        server_url: &str,
        guest_token: &str,
    ) -> Result<Value, ControlPlaneError> {
        self.send_json(
            reqwest::Method::POST,
            server_url,
            "/api/v1/guest/room/leave",
            Some(&json!({})),
            None,
            Some(guest_token),
        )
        .await
    }

    pub async fn create_collab(
        &self,
        server_url: &str,
        token: &str,
        note: &str,
        sunshine_http_port: u16,
    ) -> Result<CollabCreateResponse, ControlPlaneError> {
        let payload = json!({
            "note": note,
            "sunshine_http_port": sunshine_http_port,
        });
        self.post_json(server_url, "/api/v1/collab/create", &payload, Some(token))
            .await
    }

    pub async fn inspect_collab(
        &self,
        server_url: &str,
        invite_code: &str,
    ) -> Result<CollabInspectResponse, ControlPlaneError> {
        let code = invite_code.trim().to_ascii_uppercase();
        self.send_json(
            reqwest::Method::GET,
            server_url,
            &format!("/api/v1/collab/inspect/{code}"),
            None,
            None,
            None,
        )
        .await
    }

    #[allow(clippy::too_many_arguments)]
    pub async fn accept_collab(
        &self,
        server_url: &str,
        bearer_token: Option<&str>,
        invite_code: &str,
        guest_name: &str,
        device_id: &str,
        device_name: &str,
        platform: &str,
        unique_id: &str,
        cert_pem: &str,
    ) -> Result<GuestJoinResponse, ControlPlaneError> {
        let payload = json!({
            "invite_code": invite_code,
            "guest_name": guest_name,
            "device_id": device_id,
            "device_name": device_name,
            "platform": platform,
            "unique_id": unique_id,
            "cert_pem": cert_pem,
        });
        self.post_json(server_url, "/api/v1/collab/accept", &payload, bearer_token)
            .await
    }

    pub async fn end_collab(
        &self,
        server_url: &str,
        bearer_token: Option<&str>,
        guest_token: Option<&str>,
        room_id: &str,
    ) -> Result<Value, ControlPlaneError> {
        self.send_json(
            reqwest::Method::POST,
            server_url,
            &format!("/api/v1/collab/{room_id}/end"),
            Some(&json!({})),
            bearer_token,
            guest_token,
        )
        .await
    }

    pub async fn leave_room(
        &self,
        server_url: &str,
        token: &str,
        room_id: &str,
    ) -> Result<Value, ControlPlaneError> {
        self.post_json(
            server_url,
            &format!("/api/v1/rooms/{room_id}/leave"),
            &json!({}),
            Some(token),
        )
        .await
    }

    pub async fn delete_room(
        &self,
        server_url: &str,
        token: &str,
        room_id: &str,
    ) -> Result<Value, ControlPlaneError> {
        self.send_json(
            reqwest::Method::DELETE,
            server_url,
            &format!("/api/v1/rooms/{room_id}"),
            None,
            Some(token),
            None,
        )
        .await
    }

    pub async fn revoke_device(
        &self,
        server_url: &str,
        token: &str,
        device_id: &str,
        virtual_ip: &str,
        device_name: &str,
    ) -> Result<Value, ControlPlaneError> {
        let payload = json!({
            "device_id": device_id,
            "virtual_ip": virtual_ip,
            "device_name": device_name,
        });
        self.post_json(server_url, "/api/v1/devices/revoke", &payload, Some(token))
            .await
    }

    pub async fn update_account_profile(
        &self,
        server_url: &str,
        token: &str,
        display_name: &str,
        avatar: &str,
    ) -> Result<Value, ControlPlaneError> {
        let payload = json!({
            "display_name": display_name,
            "avatar": avatar,
        });
        self.post_json(server_url, "/api/v1/account/profile", &payload, Some(token))
            .await
    }

    pub async fn update_guest_profile(
        &self,
        server_url: &str,
        guest_token: &str,
        display_name: &str,
        avatar: &str,
    ) -> Result<Value, ControlPlaneError> {
        self.send_json(
            reqwest::Method::POST,
            server_url,
            "/api/v1/guest/profile",
            Some(&json!({
                "display_name": display_name,
                "avatar": avatar,
            })),
            None,
            Some(guest_token),
        )
        .await
    }

    async fn post_json<T: serde::de::DeserializeOwned>(
        &self,
        server_url: &str,
        path: &str,
        payload: &Value,
        token: Option<&str>,
    ) -> Result<T, ControlPlaneError> {
        self.send_json(reqwest::Method::POST, server_url, path, Some(payload), token, None)
            .await
    }

    /// Executes an HTTP JSON call against the Control Plane with:
    /// 1) Direct connection (`no_proxy`) to bypass broken local Clash/WinHTTP proxy rules;
    /// 2) Automatic retry after 200ms on stale-pool resets / transient 502-504 errors;
    /// 3) Final fallback through system proxy for corporate networks requiring an HTTP proxy.
    async fn send_json<T: serde::de::DeserializeOwned>(
        &self,
        method: reqwest::Method,
        server_url: &str,
        path: &str,
        payload: Option<&Value>,
        bearer_token: Option<&str>,
        guest_token: Option<&str>,
    ) -> Result<T, ControlPlaneError> {
        let base = server_url.trim_end_matches('/');
        let url = format!("{base}{path}");
        let attempts: [&Client; 3] = [&self.http_direct, &self.http_direct, &self.http_proxy];
        let mut last_err: Option<ControlPlaneError> = None;

        for (idx, client) in attempts.iter().enumerate() {
            if idx > 0 {
                tokio::time::sleep(Duration::from_millis(200)).await;
            }
            let mut req = client.request(method.clone(), &url);
            if let Some(bt) = bearer_token.filter(|s| !s.is_empty()) {
                req = req.bearer_auth(bt);
            } else if let Some(gt) = guest_token.filter(|s| !s.is_empty()) {
                req = req.header("X-NodeDeck-Guest-Token", gt);
            }
            if let Some(body) = payload {
                req = req.json(body);
            }
            match req.send().await {
                Ok(resp) => {
                    let st = resp.status().as_u16();
                    if matches!(st, 502 | 503 | 504) && idx < 1 {
                        last_err = Some(ControlPlaneError::Server {
                            status: st,
                            message: format!("Transient upstream status HTTP {st}"),
                        });
                        continue;
                    }
                    return decode_response(resp).await;
                }
                Err(e) => {
                    let retryable = e.is_connect() || e.is_timeout() || e.is_request() || e.is_body();
                    last_err = Some(ControlPlaneError::Network(e));
                    if !retryable {
                        break;
                    }
                }
            }
        }
        Err(last_err.unwrap_or_else(|| ControlPlaneError::Server {
            status: 0,
            message: "Unable to reach Control Plane server".to_string(),
        }))
    }
}

async fn decode_response<T: serde::de::DeserializeOwned>(
    resp: reqwest::Response,
) -> Result<T, ControlPlaneError> {
    let status = resp.status();
    let bytes = resp.bytes().await?;
    if !status.is_success() {
        let msg = serde_json::from_slice::<Value>(&bytes)
            .ok()
            .and_then(|v| v.get("error").and_then(Value::as_str).map(ToString::to_string))
            .unwrap_or_else(|| String::from_utf8_lossy(&bytes).into_owned());
        return Err(ControlPlaneError::Server {
            status: status.as_u16(),
            message: msg,
        });
    }
    serde_json::from_slice(&bytes).map_err(|e| ControlPlaneError::Server {
        status: status.as_u16(),
        message: format!("invalid JSON response: {e}"),
    })
}
