use clap::Parser;
use nodedeck_engine::{run_headless, EngineOptions};
use std::io::Write;
use std::path::PathBuf;

#[derive(Debug, Parser)]
#[command(name = "nodedeck-engine", about = "NodeDeck unified cross-platform local engine daemon")]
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

fn main() {
    // Self-invoked OpenSSH SSH_ASKPASS responder: prints secret to stdout and exits immediately.
    if let Ok(secret) = std::env::var("NODEDECK_ASKPASS_SECRET") {
        let mut out = std::io::stdout().lock();
        let _ = writeln!(out, "{secret}");
        let _ = out.flush();
        return;
    }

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
