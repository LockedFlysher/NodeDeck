#![cfg_attr(target_os = "windows", windows_subsystem = "windows")]

mod app_state;
mod crypto;
mod server;
mod ssh_ops;
mod sunshine;

use app_state::AppState;
use std::io::Write;
use std::sync::Arc;
use std::time::Duration;

fn main() {
    // Self-invoked OpenSSH SSH_ASKPASS responder: prints secret to stdout and exits immediately.
    if let Ok(secret) = std::env::var("NODEDECK_ASKPASS_SECRET") {
        let mut out = std::io::stdout().lock();
        let _ = writeln!(out, "{secret}");
        let _ = out.flush();
        return;
    }

    let rt = tokio::runtime::Builder::new_multi_thread()
        .enable_all()
        .build()
        .expect("Failed to create Tokio runtime");

    let state = match AppState::new() {
        Ok(s) => s,
        Err(e) => {
            eprintln!("NodeDeck init error: {e:#}");
            return;
        }
    };

    state.ensure_mesh_daemon_running();

    // Start localhost API server and background Mesh + Control Plane sync loop
    let port: u16 = rt.block_on(async {
        let p = server::start_http_api(Arc::clone(&state))
            .await
            .expect("Failed to bind NodeDeck UI API server");

        let bg = Arc::clone(&state);
        tokio::spawn(async move {
            bg.refresh_mesh_peers();
            let _ = bg.sync_account_now().await;
            let mut tick: u64 = 0;
            loop {
                tokio::time::sleep(Duration::from_secs(3)).await;
                tick += 1;
                bg.refresh_mesh_peers();
                if tick % 10 == 0 {
                    let _ = bg.sync_account_now().await;
                }
            }
        });
        p
    });

    let url = format!("http://127.0.0.1:{port}/");
    let port_file = state.state_dir.join("ui-port.txt");
    let _ = std::fs::write(&port_file, port.to_string());

    #[cfg(target_os = "windows")]
    run_windows_webview(&url, &state);

    #[cfg(not(target_os = "windows"))]
    {
        println!("NodeDeck UI listening at {url}");
        let _ = rt.block_on(tokio::signal::ctrl_c());
        state.shutdown_all();
    }
    let _ = std::fs::remove_file(&port_file);
}

#[cfg(target_os = "windows")]
fn run_windows_webview(url: &str, state: &Arc<AppState>) {
    use tao::dpi::LogicalSize;
    use tao::event::{Event, WindowEvent};
    use tao::event_loop::{ControlFlow, EventLoop};
    use tao::window::{Theme, WindowBuilder};
    use wry::WebViewBuilder;

    let event_loop = EventLoop::new();
    let window = WindowBuilder::new()
        .with_title("NodeDeck")
        .with_theme(Some(Theme::Dark))
        .with_inner_size(LogicalSize::new(1240.0, 800.0))
        .with_min_inner_size(LogicalSize::new(960.0, 640.0))
        .build(&event_loop)
        .expect("Failed to create Win32 window");

    let user_data_dir = state.state_dir.join("webview2");
    let _ = std::fs::create_dir_all(&user_data_dir);
    let mut web_ctx = wry::WebContext::new(Some(user_data_dir));

    let webview_res = WebViewBuilder::with_web_context(&mut web_ctx)
        .with_background_color((12, 14, 20, 255))
        .with_url(url)
        .build(&window);

    let _webview = match webview_res {
        Ok(wv) => wv,
        Err(err) => {
            // Graceful fallback to Edge App Mode if WebView2 fails to initialize
            let edge_profile = state.state_dir.join("edge-app");
            let _ = std::fs::create_dir_all(&edge_profile);
            if let Ok(mut child) = std::process::Command::new("msedge.exe")
                .arg(format!("--app={url}"))
                .arg(format!("--user-data-dir={}", edge_profile.display()))
                .arg("--window-size=1240,800")
                .spawn()
            {
                let _ = child.wait();
            }
            eprintln!("WebView2 init fallback ({err}); opened Edge app window.");
            state.shutdown_all();
            return;
        }
    };

    let state_ref = Arc::clone(state);
    event_loop.run(move |event, _, control_flow| {
        *control_flow = ControlFlow::Wait;
        if let Event::WindowEvent {
            event: WindowEvent::CloseRequested,
            ..
        } = event
        {
            state_ref.shutdown_all();
            *control_flow = ControlFlow::Exit;
        }
    });
}
