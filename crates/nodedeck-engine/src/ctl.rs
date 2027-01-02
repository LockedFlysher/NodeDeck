//! NodeDeck CLI Control Tool (`nodedeck-ctl`)
//!
//! Talks to the running local `nodedeck-engine` loopback HTTP API (auto-discovered via
//! `--state-dir` / `NODEDECK_STATE_DIR` / OS default state dir reading `ui-port.txt` +
//! `ui-token.txt`, or `NODEDECK_ENGINE_URL` + `NODEDECK_ENGINE_TOKEN`).

use anyhow::{anyhow, bail, Context, Result};
use base64::Engine as _;
use clap::{Parser, Subcommand, ValueEnum};
use serde_json::{json, Value};
use std::fs;
use std::path::PathBuf;
use std::time::{Duration, Instant};

#[derive(Debug, Parser)]
#[command(
    name = "nodedeck-ctl",
    version = crate::diagnostics::ENGINE_VERSION,
    about = "NodeDeck CLI control tool (status, devices, stream, privacy, lock, zero-SSH exec, diagnostics)"
)]
struct Cli {
    /// Override NodeDeck state directory (reads ui-port.txt + ui-token.txt; or env NODEDECK_STATE_DIR)
    #[arg(long, global = true)]
    state_dir: Option<PathBuf>,

    /// Explicit engine base URL (e.g. http://127.0.0.1:49152; or env NODEDECK_ENGINE_URL)
    #[arg(long, global = true)]
    url: Option<String>,

    /// Explicit X-NodeDeck-UI-Token value (or env NODEDECK_ENGINE_TOKEN)
    #[arg(long, global = true)]
    token: Option<String>,

    #[command(subcommand)]
    command: Commands,
}

#[derive(Debug, Clone, Copy, ValueEnum)]
enum OnOff {
    On,
    Off,
}

#[derive(Debug, Subcommand)]
enum Commands {
    /// Show NodeDeck engine, mesh, local host, and device summary
    Status {
        /// Output raw JSON
        #[arg(long)]
        json: bool,
    },
    /// List known devices with live route, latency, IP, and pairing status
    Devices {
        /// Output JSON array
        #[arg(long)]
        json: bool,
    },
    /// Start a remote desktop stream to a host
    Connect {
        /// Host alias, ID, device ID, or IP
        target: String,
        /// Launch in wireless secondary display (extend) mode
        #[arg(long)]
        secondary: bool,
        /// Force takeover if another client is currently streaming
        #[arg(long)]
        takeover: bool,
    },
    /// Stop the currently active remote desktop stream
    Disconnect,
    /// Toggle privacy screen on the local host or a remote host
    Privacy {
        /// Turn privacy screen on or off
        state: OnOff,
        /// Optional remote host alias or ID (defaults to local host)
        target: Option<String>,
    },
    /// Lock the screen on the local host or a remote host
    Lock {
        /// Optional remote host alias or ID (defaults to local host)
        target: Option<String>,
    },
    /// Check, trigger, cancel, or inspect one-click remote update on a remote host
    HostUpdate {
        /// Host alias, ID, device ID, or IP
        target: String,
        /// Check latest official release on target host
        #[arg(long)]
        check: bool,
        /// Trigger unattended download and silent install on target host
        #[arg(long)]
        install: bool,
        /// Cancel an in-progress download on target host
        #[arg(long)]
        cancel: bool,
    },
    /// Execute a command on a host via Zero-SSH Persistent PTY (no SSH daemon required)
    Exec {
        /// Host alias, ID, or "self" for the local machine
        target: String,
        /// Command and arguments to execute
        #[arg(required = true, num_args = 1.., trailing_var_arg = true, allow_hyphen_values = true)]
        command: Vec<String>,
    },
    /// Export a strictly sanitized diagnostic report JSON
    Diag {
        /// Optional output file path (defaults to ~/Downloads/nodedeck-diagnostics-<ts>.json)
        #[arg(long)]
        out: Option<String>,
    },
}

struct EngineClient {
    base_url: String,
    token: String,
    http: reqwest::Client,
}

impl EngineClient {
    fn discover(cli: &Cli) -> Result<Self> {
        let state_dir = cli
            .state_dir
            .clone()
            .or_else(|| {
                std::env::var("NODEDECK_STATE_DIR")
                    .ok()
                    .map(|s| s.trim().to_string())
                    .filter(|s| !s.is_empty())
                    .map(PathBuf::from)
            })
            .unwrap_or_else(|| nodedeck_core::platform::default_platform_paths().state_dir);

        let url_opt = cli.url.clone().or_else(|| {
            std::env::var("NODEDECK_ENGINE_URL")
                .ok()
                .map(|s| s.trim().to_string())
                .filter(|s| !s.is_empty())
        });
        let base_url = if let Some(u) = url_opt {
            u.trim().trim_end_matches('/').to_string()
        } else {
            let port_path = state_dir.join("ui-port.txt");
            let raw_port = fs::read_to_string(&port_path).with_context(|| {
                format!(
                    "NodeDeck engine is not running or ui-port.txt not found at {} (set --state-dir or NODEDECK_ENGINE_URL)",
                    port_path.display()
                )
            })?;
            let port: u16 = raw_port
                .trim()
                .parse()
                .with_context(|| format!("Invalid port in {}", port_path.display()))?;
            format!("http://127.0.0.1:{port}")
        };

        let token_opt = cli.token.clone().or_else(|| {
            std::env::var("NODEDECK_ENGINE_TOKEN")
                .ok()
                .map(|s| s.trim().to_string())
                .filter(|s| !s.is_empty())
        });
        let token = if let Some(t) = token_opt {
            t.trim().to_string()
        } else {
            let tok_path = state_dir.join("ui-token.txt");
            fs::read_to_string(&tok_path)
                .with_context(|| {
                    format!(
                        "Failed to read UI auth token from {} (set --token or NODEDECK_ENGINE_TOKEN)",
                        tok_path.display()
                    )
                })?
                .trim()
                .to_string()
        };

        if token.is_empty() {
            bail!("Empty engine auth token");
        }

        let http = reqwest::Client::builder()
            .no_proxy()
            .timeout(Duration::from_secs(30))
            .build()
            .context("Failed to initialize HTTP client")?;

        Ok(Self {
            base_url,
            token,
            http,
        })
    }

    async fn get_json(&self, path: &str) -> Result<Value> {
        let url = format!("{}{}", self.base_url, path);
        let resp = self
            .http
            .get(&url)
            .header("X-NodeDeck-UI-Token", &self.token)
            .send()
            .await
            .with_context(|| format!("Failed to reach NodeDeck engine at {url}"))?;
        parse_api_response(resp).await
    }

    async fn post_json(&self, path: &str, body: Value) -> Result<Value> {
        let url = format!("{}{}", self.base_url, path);
        let resp = self
            .http
            .post(&url)
            .header("X-NodeDeck-UI-Token", &self.token)
            .json(&body)
            .send()
            .await
            .with_context(|| format!("Failed to reach NodeDeck engine at {url}"))?;
        parse_api_response(resp).await
    }
}

async fn parse_api_response(resp: reqwest::Response) -> Result<Value> {
    let status = resp.status();
    let text = resp.text().await.context("Failed to read response body")?;
    let val: Value = serde_json::from_str(&text)
        .unwrap_or_else(|_| json!({ "ok": status.is_success(), "raw": text }));
    if !status.is_success() {
        let err = val["error"]
            .as_str()
            .filter(|s| !s.is_empty())
            .unwrap_or(text.trim());
        bail!("HTTP {}: {}", status.as_u16(), err);
    }
    Ok(val)
}

#[derive(Debug, Clone)]
struct ResolvedTarget {
    host_id: String,
    alias: String,
    os: String,
    is_self: bool,
}

fn resolve_target(state: &Value, query: &str) -> Result<ResolvedTarget> {
    let q = query.trim();
    if q.is_empty() || q.eq_ignore_ascii_case("self") || q.eq_ignore_ascii_case("local") {
        return Ok(ResolvedTarget {
            host_id: "self".to_string(),
            alias: "local".to_string(),
            os: state["host_platform"]
                .as_str()
                .unwrap_or(nodedeck_core::platform::current_platform_name())
                .to_string(),
            is_self: true,
        });
    }

    let hosts = state["hosts"]
        .as_array()
        .ok_or_else(|| anyhow!("No hosts available in engine state"))?;

    let found = hosts
        .iter()
        .find(|h| h["id"].as_str() == Some(q))
        .or_else(|| {
            hosts.iter().find(|h| {
                h["alias"]
                    .as_str()
                    .map(|a| a.eq_ignore_ascii_case(q))
                    .unwrap_or(false)
            })
        })
        .or_else(|| {
            hosts.iter().find(|h| {
                h["device_id"].as_str() == Some(q)
                    || h["virtual_ip"].as_str() == Some(q)
                    || h["hostname"]
                        .as_str()
                        .map(|s| s.eq_ignore_ascii_case(q))
                        .unwrap_or(false)
            })
        })
        .ok_or_else(|| {
            anyhow!("Host '{q}' not found. Run `nodedeck-ctl devices` to see available hosts.")
        })?;

    let host_id = found["id"].as_str().unwrap_or(q).to_string();
    let alias = found["alias"].as_str().unwrap_or(&host_id).to_string();
    let is_self = state["probes"][&host_id]["is_current_device"]
        .as_bool()
        .unwrap_or(false);
    let os = found["platform"]
        .as_str()
        .filter(|s| !s.trim().is_empty())
        .or_else(|| state["probes"][&host_id]["metrics"]["os_name"].as_str())
        .unwrap_or("unknown")
        .to_string();

    Ok(ResolvedTarget {
        host_id,
        alias,
        os,
        is_self,
    })
}

async fn cmd_status(client: &EngineClient, as_json: bool) -> Result<()> {
    let state = client.get_json("/api/state").await?;
    let dp = client
        .get_json("/api/local-host/display-privacy")
        .await
        .unwrap_or_else(|_| json!({}));

    if as_json {
        let out = json!({
            "engine_url": client.base_url,
            "engine_version": crate::diagnostics::ENGINE_VERSION,
            "state": state,
            "display_privacy": dp,
        });
        println!("{}", serde_json::to_string_pretty(&out)?);
        return Ok(());
    }

    let hosts = state["hosts"].as_array().map(|a| a.len()).unwrap_or(0);
    let online = state["probes"]
        .as_object()
        .map(|m| {
            m.values()
                .filter(|p| p["online"].as_bool().unwrap_or(false))
                .count()
        })
        .unwrap_or(0);
    let mesh = &state["mesh"];
    let lh = &state["local_host"];
    let settings = &state["settings"];

    println!(
        "NodeDeck Engine v{} ({})",
        crate::diagnostics::ENGINE_VERSION,
        client.base_url
    );
    println!(
        "Platform:     {}",
        state["host_platform"].as_str().unwrap_or("unknown")
    );
    println!(
        "Account:      {}",
        if mesh["logged_in"].as_bool().unwrap_or(false) {
            format!(
                "{} (mesh IP: {}, routing: {}, peers: {})",
                mesh["username"].as_str().unwrap_or("-"),
                mesh["virtual_ip"].as_str().unwrap_or("-"),
                mesh["routing_mode"].as_str().unwrap_or("latency"),
                mesh["peers"].as_array().map(|p| p.len()).unwrap_or(0)
            )
        } else {
            "Not signed in (LAN-only mode)".to_string()
        }
    );
    println!(
        "Local Host:   {} (port {}, encoder: {}, auto-lock: {})",
        if lh["running"].as_bool().unwrap_or(false) {
            "running"
        } else {
            "stopped"
        },
        lh["port"].as_u64().unwrap_or(47989),
        lh["encoder"].as_str().unwrap_or("auto"),
        if settings["auto_lock_on_disconnect"].as_bool().unwrap_or(false) {
            "on"
        } else {
            "off"
        }
    );
    println!(
        "Privacy:      {} (method: {}, virtual display: {})",
        if dp["privacy_active"].as_bool().unwrap_or(false) {
            "active"
        } else {
            "off"
        },
        dp["privacy_method"].as_str().unwrap_or("-"),
        if dp["virtual_display_active"].as_bool().unwrap_or(false) {
            "active"
        } else {
            "off"
        }
    );
    println!("Devices:      {online}/{hosts} online");
    Ok(())
}

async fn cmd_devices(client: &EngineClient, as_json: bool) -> Result<()> {
    let state = client.get_json("/api/state").await?;
    let hosts = state["hosts"].as_array().cloned().unwrap_or_default();
    let probes = &state["probes"];

    let mut rows = Vec::with_capacity(hosts.len());
    for h in &hosts {
        let id = h["id"].as_str().unwrap_or("");
        let alias = h["alias"].as_str().unwrap_or(id);
        let p = &probes[id];
        let os = h["platform"]
            .as_str()
            .filter(|s| !s.trim().is_empty())
            .or_else(|| p["metrics"]["os_name"].as_str())
            .unwrap_or("-");
        let online = p["online"].as_bool().unwrap_or(false);
        let is_self = p["is_current_device"].as_bool().unwrap_or(false);
        let status = if is_self {
            "self"
        } else if online {
            "online"
        } else {
            "offline"
        };
        let route = p["route_badge"]
            .as_str()
            .filter(|s| !s.is_empty())
            .unwrap_or("-");
        let latency = p["latency_ms"]
            .as_f64()
            .map(|ms| format!("{ms:.1}ms"))
            .unwrap_or_else(|| "-".to_string());
        let ip = p["active_address"]
            .as_str()
            .filter(|s| !s.is_empty())
            .or_else(|| h["virtual_ip"].as_str().filter(|s| !s.is_empty()))
            .or_else(|| h["hostname"].as_str().filter(|s| !s.is_empty()))
            .or_else(|| h["lan_ip"].as_str().filter(|s| !s.is_empty()))
            .unwrap_or("-");
        let paired = if p["sunshine_paired"].as_bool().unwrap_or(false) {
            "yes"
        } else {
            "no"
        };

        rows.push(json!({
            "id": id,
            "alias": alias,
            "os": os,
            "status": status,
            "route": route,
            "latency": latency,
            "ip": ip,
            "paired": paired == "yes",
        }));
    }

    if as_json {
        println!("{}", serde_json::to_string_pretty(&rows)?);
        return Ok(());
    }

    if rows.is_empty() {
        println!("No devices registered.");
        return Ok(());
    }

    let headers = ["Alias", "OS", "Status", "Route", "Latency", "IP", "Paired"];
    let table_rows: Vec<[String; 7]> = rows
        .iter()
        .map(|r| {
            [
                r["alias"].as_str().unwrap_or("-").to_string(),
                r["os"].as_str().unwrap_or("-").to_string(),
                r["status"].as_str().unwrap_or("-").to_string(),
                r["route"].as_str().unwrap_or("-").to_string(),
                r["latency"].as_str().unwrap_or("-").to_string(),
                r["ip"].as_str().unwrap_or("-").to_string(),
                if r["paired"].as_bool().unwrap_or(false) {
                    "yes".to_string()
                } else {
                    "no".to_string()
                },
            ]
        })
        .collect();

    let mut widths = [0usize; 7];
    for i in 0..7 {
        widths[i] = headers[i].len();
        for row in &table_rows {
            widths[i] = widths[i].max(row[i].len());
        }
    }

    println!(
        "{:<w0$}  {:<w1$}  {:<w2$}  {:<w3$}  {:<w4$}  {:<w5$}  {:<w6$}",
        headers[0],
        headers[1],
        headers[2],
        headers[3],
        headers[4],
        headers[5],
        headers[6],
        w0 = widths[0],
        w1 = widths[1],
        w2 = widths[2],
        w3 = widths[3],
        w4 = widths[4],
        w5 = widths[5],
        w6 = widths[6],
    );
    println!(
        "{}  {}  {}  {}  {}  {}  {}",
        "-".repeat(widths[0]),
        "-".repeat(widths[1]),
        "-".repeat(widths[2]),
        "-".repeat(widths[3]),
        "-".repeat(widths[4]),
        "-".repeat(widths[5]),
        "-".repeat(widths[6]),
    );
    for row in &table_rows {
        println!(
            "{:<w0$}  {:<w1$}  {:<w2$}  {:<w3$}  {:<w4$}  {:<w5$}  {:<w6$}",
            row[0],
            row[1],
            row[2],
            row[3],
            row[4],
            row[5],
            row[6],
            w0 = widths[0],
            w1 = widths[1],
            w2 = widths[2],
            w3 = widths[3],
            w4 = widths[4],
            w5 = widths[5],
            w6 = widths[6],
        );
    }
    Ok(())
}

async fn cmd_connect(
    client: &EngineClient,
    target: &str,
    secondary: bool,
    takeover: bool,
) -> Result<()> {
    let state = client.get_json("/api/state").await?;
    let resolved = resolve_target(&state, target)?;
    if resolved.is_self {
        bail!("Cannot start a remote stream to the local machine itself");
    }
    let resp = client
        .post_json(
            "/api/stream/start",
            json!({
                "host_id": resolved.host_id,
                "secondary_display": secondary,
                "force_takeover": takeover,
            }),
        )
        .await?;
    if resp["ok"].as_bool() == Some(true) {
        println!(
            "{}",
            resp["message"]
                .as_str()
                .unwrap_or("Stream started successfully")
        );
        Ok(())
    } else {
        let code = resp["code"].as_str().unwrap_or("");
        let err = resp["error"].as_str().unwrap_or("Failed to start stream");
        if code == "HOST_STREAM_BUSY" {
            bail!("{err} (re-run with --takeover to preempt)");
        }
        bail!("{err}");
    }
}

async fn cmd_disconnect(client: &EngineClient) -> Result<()> {
    let _ = client.post_json("/api/stream/stop", json!({})).await?;
    println!("Stream disconnected.");
    Ok(())
}

async fn cmd_privacy(client: &EngineClient, mode: OnOff, target: Option<&str>) -> Result<()> {
    let enabled = matches!(mode, OnOff::On);
    let resp = match target.map(str::trim).filter(|s| !s.is_empty()) {
        None => {
            client
                .post_json("/api/local-host/privacy", json!({ "enabled": enabled }))
                .await?
        }
        Some(t) => {
            let state = client.get_json("/api/state").await?;
            let resolved = resolve_target(&state, t)?;
            if resolved.is_self {
                client
                    .post_json("/api/local-host/privacy", json!({ "enabled": enabled }))
                    .await?
            } else {
                client
                    .post_json(
                        "/api/hosts/privacy",
                        json!({ "host_id": resolved.host_id, "enabled": enabled }),
                    )
                    .await?
            }
        }
    };
    let active = resp["privacy_active"].as_bool().unwrap_or(enabled);
    let method = resp["privacy_method"].as_str().unwrap_or("-");
    let msg = resp["message"].as_str().unwrap_or("");
    println!(
        "Privacy screen: {} (method: {}){}",
        if active { "ON" } else { "OFF" },
        method,
        if msg.is_empty() {
            String::new()
        } else {
            format!(" — {msg}")
        }
    );
    Ok(())
}

async fn cmd_lock(client: &EngineClient, target: Option<&str>) -> Result<()> {
    let resp = match target.map(str::trim).filter(|s| !s.is_empty()) {
        None => client.post_json("/api/local-host/lock-screen", json!({})).await?,
        Some(t) => {
            let state = client.get_json("/api/state").await?;
            let resolved = resolve_target(&state, t)?;
            if resolved.is_self {
                client
                    .post_json("/api/local-host/lock-screen", json!({}))
                    .await?
            } else {
                client
                    .post_json("/api/hosts/lock-screen", json!({ "host_id": resolved.host_id }))
                    .await?
            }
        }
    };
    let method = resp["method"].as_str().unwrap_or("locked");
    println!("Screen locked (method: {method}).");
    Ok(())
}

async fn cmd_host_update(
    client: &EngineClient,
    target: &str,
    check: bool,
    install: bool,
    cancel: bool,
) -> Result<()> {
    let state = client.get_json("/api/state").await?;
    let resolved = resolve_target(&state, target)?;
    let resp = if cancel {
        client
            .post_json("/api/hosts/update/cancel", json!({ "host_id": resolved.host_id }))
            .await?
    } else if install {
        client
            .post_json("/api/hosts/update/install", json!({ "host_id": resolved.host_id }))
            .await?
    } else if check {
        client
            .post_json("/api/hosts/update/check", json!({ "host_id": resolved.host_id }))
            .await?
    } else {
        client
            .get_json(&format!("/api/hosts/update/status?host_id={}", resolved.host_id))
            .await?
    };
    println!("{}", serde_json::to_string_pretty(&resp)?);
    Ok(())
}

fn strip_ansi_escapes(input: &str) -> String {
    let mut out = String::with_capacity(input.len());
    let mut chars = input.chars().peekable();
    while let Some(c) = chars.next() {
        if c == '\x1b' {
            match chars.peek() {
                Some('[') => {
                    chars.next();
                    for nc in chars.by_ref() {
                        if ('@'..='~').contains(&nc) {
                            break;
                        }
                    }
                }
                Some(']') => {
                    chars.next();
                    while let Some(nc) = chars.next() {
                        if nc == '\x07' {
                            break;
                        }
                        if nc == '\x1b' && chars.peek() == Some(&'\\') {
                            chars.next();
                            break;
                        }
                    }
                }
                _ => {
                    let _ = chars.next();
                }
            }
        } else {
            out.push(c);
        }
    }
    out
}

/// Extracts clean command output and exit code between standalone start/end sentinel lines.
fn extract_sentinel_output(
    raw: &str,
    start_marker: &str,
    end_prefix: &str,
) -> Option<(String, i32)> {
    let clean = strip_ansi_escapes(raw);
    let lines: Vec<&str> = clean.lines().map(|l| l.trim_end_matches('\r')).collect();

    let mut end_idx = None;
    let mut exit_code = 0i32;
    for (idx, line) in lines.iter().enumerate() {
        let trimmed = line.trim();
        if let Some(rest) = trimmed.strip_prefix(end_prefix) {
            if let Ok(code) = rest.trim().parse::<i32>() {
                end_idx = Some(idx);
                exit_code = code;
                break;
            }
        }
    }
    let end_i = end_idx?;

    let mut start_i = None;
    for (idx, line) in lines[..end_i].iter().enumerate() {
        if line.trim() == start_marker {
            start_i = Some(idx + 1);
        }
    }
    let body_start = start_i?;
    let output = lines[body_start..end_i].join("\n");
    Some((output, exit_code))
}

async fn cmd_exec(client: &EngineClient, target: &str, command: &[String]) -> Result<i32> {
    let state = client.get_json("/api/state").await?;
    let resolved = resolve_target(&state, target)?;
    let cmd_line = command.join(" ");

    let open_resp = client
        .post_json(
            "/api/pty/open",
            json!({
                "host_id": resolved.host_id,
                "cols": 160,
                "rows": 32,
            }),
        )
        .await?;
    let session_id = open_resp["session_id"]
        .as_str()
        .filter(|s| !s.is_empty())
        .ok_or_else(|| anyhow!("PTY open did not return a session_id"))?
        .to_string();
    let mut cursor = open_resp["cursor"].as_u64().unwrap_or(0);

    // Give the interactive shell a brief moment to emit its startup prompt, then advance cursor.
    tokio::time::sleep(Duration::from_millis(200)).await;
    if let Ok(drain) = client
        .post_json(
            "/api/pty/poll",
            json!({
                "host_id": resolved.host_id,
                "session_id": session_id,
                "cursor": cursor,
            }),
        )
        .await
    {
        if let Some(c) = drain["cursor"].as_u64() {
            cursor = c;
        }
    }

    let nonce = format!("{:016x}", rand::random::<u64>());
    let start_marker = format!("__ND_BEGIN_{nonce}__");
    let end_prefix = format!("__ND_END_{nonce}__:");
    let is_windows = resolved.os.to_ascii_lowercase().contains("win");
    let wrapped = if is_windows {
        format!(
            "Write-Output \"{start_marker}\"; {cmd_line}; $ndEc = if ($null -ne $LASTEXITCODE) {{ $LASTEXITCODE }} elseif ($?) {{ 0 }} else {{ 1 }}; Write-Output \"{end_prefix}$ndEc\"\r\n"
        )
    } else {
        format!(
            "printf '\\n{start_marker}\\n'; {cmd_line}; printf '\\n{end_prefix}%d\\n' \"$?\"\n"
        )
    };
    let data_b64 = base64::engine::general_purpose::STANDARD.encode(wrapped.as_bytes());

    let run_result: Result<(String, i32)> = async {
        client
            .post_json(
                "/api/pty/input",
                json!({
                    "host_id": resolved.host_id,
                    "session_id": session_id,
                    "data_b64": data_b64,
                }),
            )
            .await?;

        let mut collected = String::new();
        let deadline = Instant::now() + Duration::from_secs(60);
        while Instant::now() < deadline {
            let poll = client
                .post_json(
                    "/api/pty/poll",
                    json!({
                        "host_id": resolved.host_id,
                        "session_id": session_id,
                        "cursor": cursor,
                    }),
                )
                .await?;
            if let Some(next_c) = poll["cursor"].as_u64() {
                cursor = next_c;
            }
            if let Some(b64) = poll["data_b64"].as_str() {
                if !b64.is_empty() {
                    if let Ok(bytes) = base64::engine::general_purpose::STANDARD.decode(b64) {
                        collected.push_str(&String::from_utf8_lossy(&bytes));
                    }
                }
            }
            if let Some(extracted) = extract_sentinel_output(&collected, &start_marker, &end_prefix)
            {
                return Ok(extracted);
            }
            if poll["alive"].as_bool() == Some(false) {
                let code = poll["exit_code"].as_i64().unwrap_or(1) as i32;
                return Ok((strip_ansi_escapes(&collected), code));
            }
        }
        bail!("Timed out after 60s waiting for command completion on {}", resolved.alias)
    }
    .await;

    // Always close the temporary PTY session cleanly.
    let _ = client
        .post_json(
            "/api/pty/close",
            json!({
                "host_id": resolved.host_id,
                "session_id": session_id,
            }),
        )
        .await;

    let (output, exit_code) = run_result?;
    if !output.is_empty() {
        println!("{output}");
    }
    Ok(exit_code)
}

async fn cmd_diag(client: &EngineClient, out: Option<&str>) -> Result<()> {
    let body = match out {
        Some(p) => json!({ "output_path": p }),
        None => json!({}),
    };
    let resp = client.post_json("/api/diagnostics/export", body).await?;
    let path = resp["path"].as_str().unwrap_or("");
    let bytes = resp["bytes"].as_u64().unwrap_or(0);
    let summary = &resp["summary"];
    println!("Sanitized diagnostics exported:");
    println!("  Path:    {path}");
    println!("  Size:    {bytes} bytes");
    println!(
        "  Hosts:   {}/{} online (mesh peers: {})",
        summary["online_hosts"].as_u64().unwrap_or(0),
        summary["host_count"].as_u64().unwrap_or(0),
        summary["mesh_peer_count"].as_u64().unwrap_or(0)
    );
    Ok(())
}

pub fn run_from_args<I, T>(args: I) -> i32
where
    I: IntoIterator<Item = T>,
    T: Into<std::ffi::OsString> + Clone,
{
    let cli = Cli::parse_from(args);
    let rt = match tokio::runtime::Builder::new_multi_thread()
        .enable_all()
        .build()
    {
        Ok(rt) => rt,
        Err(e) => {
            eprintln!("error: failed to initialize async runtime: {e:#}");
            return 1;
        }
    };
    match rt.block_on(run(cli)) {
        Ok(code) => code,
        Err(e) => {
            eprintln!("error: {e:#}");
            1
        }
    }
}

async fn run(cli: Cli) -> Result<i32> {
    let client = EngineClient::discover(&cli)?;
    match &cli.command {
        Commands::Status { json } => {
            cmd_status(&client, *json).await?;
            Ok(0)
        }
        Commands::Devices { json } => {
            cmd_devices(&client, *json).await?;
            Ok(0)
        }
        Commands::Connect {
            target,
            secondary,
            takeover,
        } => {
            cmd_connect(&client, target, *secondary, *takeover).await?;
            Ok(0)
        }
        Commands::Disconnect => {
            cmd_disconnect(&client).await?;
            Ok(0)
        }
        Commands::Privacy { state, target } => {
            cmd_privacy(&client, *state, target.as_deref()).await?;
            Ok(0)
        }
        Commands::Lock { target } => {
            cmd_lock(&client, target.as_deref()).await?;
            Ok(0)
        }
        Commands::HostUpdate {
            target,
            check,
            install,
            cancel,
        } => {
            cmd_host_update(&client, target, *check, *install, *cancel).await?;
            Ok(0)
        }
        Commands::Exec { target, command } => cmd_exec(&client, target, command).await,
        Commands::Diag { out } => {
            cmd_diag(&client, out.as_deref()).await?;
            Ok(0)
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn extract_sentinel_output_ignores_echoed_command_and_parses_exit_code() {
        let raw = "user@mac ~ % printf '\\n__ND_BEGIN_abc__\\n'; echo hello; printf '\\n__ND_END_abc__:%d\\n' \"$?\"\r\n\
                   \r\n\
                   __ND_BEGIN_abc__\r\n\
                   \x1b[32mhello\x1b[0m\r\n\
                   line2\r\n\
                   \r\n\
                   __ND_END_abc__:0\r\n\
                   user@mac ~ % ";
        let (out, code) =
            extract_sentinel_output(raw, "__ND_BEGIN_abc__", "__ND_END_abc__:").expect("parsed");
        assert_eq!(code, 0);
        assert_eq!(out, "hello\nline2\n");
    }

    #[test]
    fn resolve_target_matches_self_id_alias_and_ip() {
        let state = json!({
            "host_platform": "macos",
            "hosts": [
                {
                    "id": "h-gpu-1",
                    "alias": "Lab-GPU",
                    "device_id": "linux-lab-1",
                    "virtual_ip": "10.99.0.10",
                    "platform": "linux"
                }
            ],
            "probes": {
                "h-gpu-1": { "is_current_device": false }
            }
        });
        assert!(resolve_target(&state, "self").unwrap().is_self);
        assert_eq!(resolve_target(&state, "lab-gpu").unwrap().host_id, "h-gpu-1");
        assert_eq!(resolve_target(&state, "10.99.0.10").unwrap().host_id, "h-gpu-1");
        assert!(resolve_target(&state, "missing-host").is_err());
    }
}
