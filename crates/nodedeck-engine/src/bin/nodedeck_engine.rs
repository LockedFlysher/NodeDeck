//! Unified multi-mode NodeDeck Rust binary (`nodedeck-engine`).
//!
//! Consolidates the local headless engine, CLI controller (`ctl`), and elevated mesh
//! daemon (`daemon` / `mesh`) into a single executable:
//! - `nodedeck-engine [--headless] [--port 0] [--state-dir DIR] [nodedeck://...]`
//! - `nodedeck-engine ctl <status|devices|connect|disconnect|privacy|lock|exec|diag>`
//! - `nodedeck-engine [--state-dir DIR] daemon` (or `nodedeck-engine mesh <subcmd>`)

use clap::Parser;
use nodedeck_engine::{run_headless, EngineOptions};
use std::ffi::OsString;
use std::io::Write;
use std::path::PathBuf;

#[derive(Debug, Parser)]
#[command(name = "nodedeck-engine", about = "NodeDeck unified cross-platform local engine, CLI & mesh daemon")]
struct Cli {
    /// Run in headless API/daemon mode (default behavior for nodedeck-engine)
    #[arg(long, default_value_t = true)]
    headless: bool,

    /// Loopback HTTP API port (0 = ephemeral OS-assigned port)
    #[arg(long, default_value_t = 0)]
    port: u16,

    /// Override state/config directory
    #[arg(long)]
    state_dir: Option<PathBuf>,

    /// Optional deep-link URI (e.g. nodedeck://collab?...)
    #[arg(value_name = "DEEPLINK")]
    deeplink: Option<String>,
}

/// Detects whether args invoke the embedded `nodedeck-mesh-daemon` mode:
/// - `nodedeck-engine mesh <args...>`
/// - `nodedeck-engine [--state-dir DIR] <daemon|register|login|logout|access-password>`
#[cfg(any(target_os = "macos", target_os = "windows", target_os = "linux"))]
fn extract_mesh_daemon_args(raw: &[OsString]) -> Option<Vec<OsString>> {
    if raw.len() < 2 {
        return None;
    }
    let first = raw[1].to_string_lossy();
    if first == "mesh" {
        let mut forwarded = Vec::with_capacity(raw.len() - 1);
        forwarded.push(OsString::from("nodedeck-mesh-daemon"));
        forwarded.extend_from_slice(&raw[2..]);
        return Some(forwarded);
    }
    let is_mesh_cmd = |s: &str| {
        matches!(
            s,
            "daemon" | "register" | "login" | "logout" | "access-password"
        )
    };
    if is_mesh_cmd(&first) {
        let mut forwarded = Vec::with_capacity(raw.len());
        forwarded.push(OsString::from("nodedeck-mesh-daemon"));
        forwarded.extend_from_slice(&raw[1..]);
        return Some(forwarded);
    }
    // Pattern: `nodedeck-engine --state-dir <dir> daemon` (exact invocation used by UAC elevation)
    if first == "--state-dir" && raw.len() >= 4 {
        let third = raw[3].to_string_lossy();
        if is_mesh_cmd(&third) {
            let mut forwarded = Vec::with_capacity(raw.len());
            forwarded.push(OsString::from("nodedeck-mesh-daemon"));
            forwarded.extend_from_slice(&raw[1..]);
            return Some(forwarded);
        }
    }
    if first.starts_with("--state-dir=") && raw.len() >= 3 {
        let second = raw[2].to_string_lossy();
        if is_mesh_cmd(&second) {
            let mut forwarded = Vec::with_capacity(raw.len());
            forwarded.push(OsString::from("nodedeck-mesh-daemon"));
            forwarded.extend_from_slice(&raw[1..]);
            return Some(forwarded);
        }
    }
    None
}

fn main() {
    // Self-invoked OpenSSH SSH_ASKPASS responder: prints secret to stdout and exits immediately.
    if let Ok(secret) = std::env::var("NODEDECK_ASKPASS_SECRET") {
        let mut out = std::io::stdout().lock();
        let _ = writeln!(out, "{secret}");
        let _ = out.flush();
        return;
    }

    let raw_args: Vec<OsString> = std::env::args_os().collect();

    // Multi-mode Mode 1: `nodedeck-engine ctl ...` (replaces standalone nodedeck-ctl)
    if raw_args.get(1).map(|a| a.to_string_lossy() == "ctl").unwrap_or(false) {
        let mut ctl_args = Vec::with_capacity(raw_args.len() - 1);
        ctl_args.push(OsString::from("nodedeck-ctl"));
        ctl_args.extend_from_slice(&raw_args[2..]);
        let code = nodedeck_engine::ctl::run_from_args(ctl_args);
        if code != 0 {
            std::process::exit(code);
        }
        return;
    }

    // Multi-mode Mode 2: `nodedeck-engine [--state-dir DIR] daemon` / `nodedeck-engine mesh ...`
    #[cfg(any(target_os = "macos", target_os = "windows", target_os = "linux"))]
    if let Some(mesh_args) = extract_mesh_daemon_args(&raw_args) {
        if let Err(e) = nodedeck_mesh_daemon::run_from_args(mesh_args) {
            eprintln!("nodedeck-engine (mesh-daemon) fatal error: {e:#}");
            std::process::exit(1);
        }
        return;
    }

    // Multi-mode Mode 3 (default): Local unified HTTP/SSE API & PeerFS/PTY engine
    let cli = Cli::parse();
    let opts = EngineOptions {
        headless: cli.headless,
        port: cli.port,
        state_dir: cli.state_dir,
        legacy_index_html: None,
        cli_deeplink: cli.deeplink.filter(|s| {
            let t = s.trim();
            t.starts_with("nodedeck://")
                || t.starts_with("NODEDECK://")
                || t.contains("[nodedeck][")
        }),
    };

    if let Err(e) = run_headless(opts) {
        eprintln!("nodedeck-engine fatal error: {e:#}");
        std::process::exit(1);
    }
}
