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
        println!("NODEDECK_URL={url}");
        let _ = std::io::stdout().flush();
        rt.block_on(async {
            #[cfg(unix)]
            {
                use tokio::signal::unix::{signal, SignalKind};
                let mut sigterm = signal(SignalKind::terminate()).ok();
                tokio::select! {
                    _ = tokio::signal::ctrl_c() => {}
                    _ = async {
                        if let Some(ref mut s) = sigterm {
                            let _ = s.recv().await;
                        } else {
                            std::future::pending::<()>().await;
                        }
                    } => {}
                }
            }
            #[cfg(not(unix))]
            {
                let _ = tokio::signal::ctrl_c().await;
            }
        });
        state.shutdown_all();
    }
    let _ = std::fs::remove_file(&port_file);
}

#[cfg(target_os = "windows")]
fn run_windows_webview(url: &str, state: &Arc<AppState>) {
    use tao::dpi::LogicalSize;
    use tao::event::{Event, WindowEvent};
    use tao::event_loop::{ControlFlow, EventLoop};
    use tao::platform::windows::WindowExtWindows;
    use tao::window::{Theme, WindowBuilder};
    use wry::WebViewBuilder;

    let theme_pref = state.settings.lock().unwrap().theme.clone();
    let win_theme = match theme_pref.as_str() {
        "light" => Some(Theme::Light),
        "dark" => Some(Theme::Dark),
        _ => None, // Follow Windows OS light/dark setting
    };
    let bg_rgba: (u8, u8, u8, u8) = match theme_pref.as_str() {
        "light" => (245, 245, 247, 255),
        _ => (30, 30, 30, 255),
    };

    let event_loop = EventLoop::new();
    let window = WindowBuilder::new()
        .with_title("NodeDeck")
        .with_theme(win_theme)
        .with_inner_size(LogicalSize::new(1240.0, 800.0))
        .with_min_inner_size(LogicalSize::new(960.0, 640.0))
        .build(&event_loop)
        .expect("Failed to create Win32 window");

    // Apply embedded PE resource icon (#1) to Win32 titlebar, taskbar, and Alt+Tab switcher
    unsafe {
        use windows_sys::Win32::System::LibraryLoader::GetModuleHandleW;
        use windows_sys::Win32::UI::WindowsAndMessaging::{
            LoadImageW, SendMessageW, ICON_BIG, ICON_SMALL, IMAGE_ICON, LR_DEFAULTSIZE, LR_SHARED,
            WM_SETICON,
        };
        let hwnd = window.hwnd() as windows_sys::Win32::Foundation::HWND;
        let hinst = GetModuleHandleW(std::ptr::null());
        let res_id = 1usize as *const u16;
        let big = LoadImageW(hinst, res_id, IMAGE_ICON, 256, 256, LR_SHARED | LR_DEFAULTSIZE);
        let small = LoadImageW(hinst, res_id, IMAGE_ICON, 32, 32, LR_SHARED);
        if !big.is_null() {
            SendMessageW(hwnd, WM_SETICON, ICON_BIG as usize, big as isize);
        }
        if !small.is_null() {
            SendMessageW(hwnd, WM_SETICON, ICON_SMALL as usize, small as isize);
        }
    }

    let user_data_dir = state.state_dir.join("webview2");
    let _ = std::fs::create_dir_all(&user_data_dir);
    let mut web_ctx = wry::WebContext::new(Some(user_data_dir));

    let webview_res = WebViewBuilder::with_web_context(&mut web_ctx)
        .with_background_color(bg_rgba)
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
