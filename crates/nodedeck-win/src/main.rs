#![cfg_attr(target_os = "windows", windows_subsystem = "windows")]

use nodedeck_engine::{
    display_privacy, run_headless, server, start_background_loops, AppState, EngineOptions,
};
use std::io::Write;
use std::path::PathBuf;
use std::sync::Arc;
use std::time::Duration;

const LEGACY_INDEX_HTML: &str = include_str!(concat!(env!("OUT_DIR"), "/bundled_index.html"));

fn extract_cli_deeplink(args: &[String]) -> Option<String> {
    for arg in args.iter().skip(1) {
        let trimmed = arg.trim();
        if trimmed.starts_with("nodedeck://")
            || trimmed.starts_with("NODEDECK://")
            || trimmed.contains("[nodedeck][")
        {
            return Some(trimmed.to_string());
        }
    }
    None
}

fn parse_flag_value(args: &[String], flag: &str) -> Option<String> {
    for i in 1..args.len() {
        if args[i] == flag {
            return args.get(i + 1).cloned();
        }
        if let Some(rest) = args[i].strip_prefix(&format!("{flag}=")) {
            return Some(rest.to_string());
        }
    }
    None
}

#[cfg(target_os = "windows")]
fn register_windows_url_scheme() {
    use std::os::windows::process::CommandExt;
    let Ok(exe) = std::env::current_exe() else {
        return;
    };
    let exe_str = exe.to_string_lossy().to_string();
    let cmd_val = format!("\"{exe_str}\" \"%1\"");
    let run_reg = |args: &[&str]| {
        let _ = std::process::Command::new("reg.exe")
            .args(args)
            .creation_flags(0x0800_0000)
            .output();
    };
    run_reg(&[
        "add",
        r"HKCU\Software\Classes\nodedeck",
        "/ve",
        "/d",
        "URL:NodeDeck Protocol",
        "/f",
    ]);
    run_reg(&[
        "add",
        r"HKCU\Software\Classes\nodedeck",
        "/v",
        "URL Protocol",
        "/d",
        "",
        "/f",
    ]);
    run_reg(&[
        "add",
        r"HKCU\Software\Classes\nodedeck\DefaultIcon",
        "/ve",
        "/d",
        &format!("\"{exe_str}\",0"),
        "/f",
    ]);
    run_reg(&[
        "add",
        r"HKCU\Software\Classes\nodedeck\shell\open\command",
        "/ve",
        "/d",
        &cmd_val,
        "/f",
    ]);
}

fn try_handoff_existing_instance(cli_silent: bool, deeplink: Option<&str>) -> bool {
    use std::io::Read;
    use std::net::{SocketAddr, TcpStream};

    let state_dir = nodedeck_core::platform::default_platform_paths().state_dir;
    let port_file = state_dir.join("ui-port.txt");
    let Ok(raw) = std::fs::read_to_string(&port_file) else {
        return false;
    };
    let Ok(port) = raw.trim().parse::<u16>() else {
        return false;
    };
    if port == 0 {
        return false;
    }
    let ui_token = std::fs::read_to_string(state_dir.join("ui-token.txt"))
        .unwrap_or_default()
        .trim()
        .to_string();
    let addr = SocketAddr::from(([127, 0, 0, 1], port));
    let Ok(mut stream) = TcpStream::connect_timeout(&addr, Duration::from_millis(350)) else {
        return false;
    };
    let _ = stream.set_read_timeout(Some(Duration::from_millis(600)));
    let _ = stream.set_write_timeout(Some(Duration::from_millis(400)));
    let req = if let Some(dl) = deeplink {
        let payload = serde_json::json!({ "url": dl }).to_string();
        format!(
            "POST /api/deeplink HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nX-NodeDeck-UI-Token: {ui_token}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
            payload.len(),
            payload
        )
    } else if cli_silent {
        format!(
            "GET /api/window/poll HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nX-NodeDeck-UI-Token: {ui_token}\r\nConnection: close\r\n\r\n"
        )
    } else {
        format!(
            "POST /api/window/show HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nX-NodeDeck-UI-Token: {ui_token}\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
        )
    };
    if stream.write_all(req.as_bytes()).is_err() {
        return false;
    }
    let mut resp = String::new();
    let _ = stream.read_to_string(&mut resp);
    resp.contains("200 OK") && (resp.contains("\"ok\":true") || resp.contains("\"ok\": true"))
}

fn main() {
    // Suppress Windows 0xc0000142 / DLL-init modal error popups on shutdown/logoff (inherited by child processes).
    #[cfg(target_os = "windows")]
    unsafe {
        extern "system" {
            fn SetErrorMode(uMode: u32) -> u32;
        }
        SetErrorMode(0x0001 | 0x0002); // SEM_FAILCRITICALERRORS | SEM_NOGPFAULTERRORBOX
    }

    // Self-invoked OpenSSH SSH_ASKPASS responder: prints secret to stdout and exits immediately.
    if let Ok(secret) = std::env::var("NODEDECK_ASKPASS_SECRET") {
        let mut out = std::io::stdout().lock();
        let _ = writeln!(out, "{secret}");
        let _ = out.flush();
        return;
    }

    let args: Vec<String> = std::env::args().collect();
    let cli_deeplink = extract_cli_deeplink(&args);
    let cli_silent = args.iter().any(|a| a == "--silent" || a == "--background");
    let cli_show = args.iter().any(|a| a == "--show") || cli_deeplink.is_some();
    let cli_headless = args.iter().any(|a| a == "--headless");

    if cli_headless {
        let port = parse_flag_value(&args, "--port")
            .and_then(|s| s.parse::<u16>().ok())
            .unwrap_or(0);
        let state_dir = parse_flag_value(&args, "--state-dir").map(PathBuf::from);
        let opts = EngineOptions {
            headless: true,
            port,
            state_dir,
            legacy_index_html: Some(LEGACY_INDEX_HTML),
            cli_deeplink,
        };
        if let Err(e) = run_headless(opts) {
            eprintln!("NodeDeck headless error: {e:#}");
            std::process::exit(1);
        }
        return;
    }

    #[cfg(target_os = "windows")]
    register_windows_url_scheme();

    #[cfg(target_os = "windows")]
    if try_handoff_existing_instance(cli_silent && !cli_show, cli_deeplink.as_deref()) {
        return;
    }
    #[cfg(not(target_os = "windows"))]
    if cli_deeplink.is_some() && try_handoff_existing_instance(false, cli_deeplink.as_deref()) {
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
    if let Some(ref dl) = cli_deeplink {
        state.enqueue_deeplink(dl);
    }

    state.ensure_mesh_daemon_running();
    display_privacy::cleanup_orphaned_virtual_output_on_boot(&state.state_dir);

    if state.settings.lock().unwrap().auto_start_host {
        let bg_host = Arc::clone(&state);
        std::thread::spawn(move || {
            if !bg_host.inspect_local_host().running {
                let _ = bg_host.start_local_host(false);
            }
        });
    }

    let (port, _token) = rt.block_on(async {
        state.start_peer_file_server();
        server::start_http_api_with_options(Arc::clone(&state), 0, Some(LEGACY_INDEX_HTML))
            .await
            .expect("Failed to bind NodeDeck UI API server")
    });
    start_background_loops(&state, rt.handle());

    let url = format!("http://127.0.0.1:{port}/");
    let port_file = state.state_dir.join("ui-port.txt");
    let _ = std::fs::write(&port_file, port.to_string());

    #[cfg(target_os = "windows")]
    {
        let start_silent = !cli_show && (cli_silent || state.settings.lock().unwrap().silent_start);
        run_windows_webview(&url, &state, start_silent);
    }

    #[cfg(not(target_os = "windows"))]
    {
        let _ = (cli_silent, cli_show);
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
#[derive(Debug, Clone, Copy)]
enum UserEvent {
    ShowWindow,
    QuitApp,
}

#[cfg(target_os = "windows")]
mod win_tray {
    use super::UserEvent;
    use nodedeck_engine::AppState;
    use std::sync::atomic::{AtomicIsize, AtomicU32, Ordering};
    use std::sync::{Arc, OnceLock};
    use tao::event_loop::EventLoopProxy;
    use windows_sys::Win32::Foundation::{HWND, LPARAM, LRESULT, POINT, WPARAM};
    use windows_sys::Win32::System::LibraryLoader::GetModuleHandleW;
    use windows_sys::Win32::UI::Shell::{
        Shell_NotifyIconW, NIF_ICON, NIF_MESSAGE, NIF_TIP, NIM_ADD, NIM_DELETE, NOTIFYICONDATAW,
    };
    use windows_sys::Win32::UI::WindowsAndMessaging::{
        AppendMenuW, CreatePopupMenu, CreateWindowExW, DefWindowProcW, DestroyMenu,
        DispatchMessageW, GetCursorPos, GetMessageW, LoadImageW, PostMessageW, PostQuitMessage,
        RegisterClassW, RegisterWindowMessageW, SetForegroundWindow, TrackPopupMenu,
        TranslateMessage, IMAGE_ICON, LR_SHARED, MF_SEPARATOR, MF_STRING, MSG, TPM_NONOTIFY,
        TPM_RETURNCMD, TPM_RIGHTBUTTON, WM_APP, WM_CLOSE, WM_CONTEXTMENU, WM_DESTROY,
        WM_LBUTTONDBLCLK, WM_LBUTTONUP, WM_RBUTTONUP, WNDCLASSW, WS_OVERLAPPEDWINDOW,
    };

    const WM_TRAY_ICON: u32 = WM_APP + 1;
    const CMD_OPEN: u32 = 1001;
    const CMD_QUIT: u32 = 1002;

    struct TrayCtx {
        proxy: EventLoopProxy<UserEvent>,
        state: Arc<AppState>,
    }

    static TRAY_CTX: OnceLock<TrayCtx> = OnceLock::new();
    static TRAY_HWND: AtomicIsize = AtomicIsize::new(0);
    static TASKBAR_CREATED_MSG: AtomicU32 = AtomicU32::new(0);

    fn wide(s: &str) -> Vec<u16> {
        s.encode_utf16().chain(std::iter::once(0)).collect()
    }

    unsafe fn add_tray_icon(hwnd: HWND) {
        let hinst = GetModuleHandleW(std::ptr::null());
        let icon = LoadImageW(hinst, 1usize as *const u16, IMAGE_ICON, 32, 32, LR_SHARED);
        let mut nid: NOTIFYICONDATAW = std::mem::zeroed();
        nid.cbSize = std::mem::size_of::<NOTIFYICONDATAW>() as u32;
        nid.hWnd = hwnd;
        nid.uID = 1;
        nid.uFlags = NIF_ICON | NIF_MESSAGE | NIF_TIP;
        nid.uCallbackMessage = WM_TRAY_ICON;
        nid.hIcon = icon;
        let tip = wide("NodeDeck");
        let n = tip.len().min(nid.szTip.len());
        nid.szTip[..n].copy_from_slice(&tip[..n]);
        Shell_NotifyIconW(NIM_ADD, &nid);
    }

    unsafe fn remove_tray_icon(hwnd: HWND) {
        let mut nid: NOTIFYICONDATAW = std::mem::zeroed();
        nid.cbSize = std::mem::size_of::<NOTIFYICONDATAW>() as u32;
        nid.hWnd = hwnd;
        nid.uID = 1;
        Shell_NotifyIconW(NIM_DELETE, &nid);
    }

    unsafe extern "system" fn tray_wndproc(
        hwnd: HWND,
        msg: u32,
        wparam: WPARAM,
        lparam: LPARAM,
    ) -> LRESULT {
        let tb_msg = TASKBAR_CREATED_MSG.load(Ordering::Relaxed);
        if tb_msg != 0 && msg == tb_msg {
            add_tray_icon(hwnd);
            return 0;
        }
        match msg {
            WM_TRAY_ICON => {
                let evt = (lparam as u32) & 0xFFFF;
                match evt {
                    WM_LBUTTONUP | WM_LBUTTONDBLCLK => {
                        if let Some(ctx) = TRAY_CTX.get() {
                            let _ = ctx.proxy.send_event(UserEvent::ShowWindow);
                        }
                    }
                    WM_RBUTTONUP | WM_CONTEXTMENU => {
                        let is_zh = TRAY_CTX
                            .get()
                            .map(|c| c.state.settings.lock().unwrap().language != "en")
                            .unwrap_or(true);
                        let lbl_open = wide(if is_zh { "打开 NodeDeck" } else { "Open NodeDeck" });
                        let lbl_quit = wide(if is_zh { "退出 NodeDeck" } else { "Quit NodeDeck" });
                        let hmenu = CreatePopupMenu();
                        if !hmenu.is_null() {
                            AppendMenuW(hmenu, MF_STRING, CMD_OPEN as usize, lbl_open.as_ptr());
                            AppendMenuW(hmenu, MF_SEPARATOR, 0, std::ptr::null());
                            AppendMenuW(hmenu, MF_STRING, CMD_QUIT as usize, lbl_quit.as_ptr());
                            let mut pt = POINT { x: 0, y: 0 };
                            GetCursorPos(&mut pt);
                            SetForegroundWindow(hwnd);
                            let cmd = TrackPopupMenu(
                                hmenu,
                                TPM_RIGHTBUTTON | TPM_NONOTIFY | TPM_RETURNCMD,
                                pt.x,
                                pt.y,
                                0,
                                hwnd,
                                std::ptr::null(),
                            ) as u32;
                            DestroyMenu(hmenu);
                            if let Some(ctx) = TRAY_CTX.get() {
                                if cmd == CMD_OPEN {
                                    let _ = ctx.proxy.send_event(UserEvent::ShowWindow);
                                } else if cmd == CMD_QUIT {
                                    let _ = ctx.proxy.send_event(UserEvent::QuitApp);
                                }
                            }
                        }
                    }
                    _ => {}
                }
                0
            }
            WM_CLOSE => {
                remove_tray_icon(hwnd);
                PostQuitMessage(0);
                0
            }
            // WM_QUERYENDSESSION (0x0011): Windows is shutting down or logging off — stop spawning child processes immediately.
            0x0011 => {
                if let Some(ctx) = TRAY_CTX.get() {
                    ctx.state.mark_shutting_down();
                }
                1
            }
            // WM_ENDSESSION (0x0016): Windows confirmed shutdown — clean up mesh daemon & forwards synchronously.
            0x0016 => {
                if wparam != 0 {
                    if let Some(ctx) = TRAY_CTX.get() {
                        ctx.state.shutdown_all();
                        let _ = ctx.proxy.send_event(UserEvent::QuitApp);
                    }
                    remove_tray_icon(hwnd);
                    PostQuitMessage(0);
                }
                0
            }
            WM_DESTROY => {
                remove_tray_icon(hwnd);
                PostQuitMessage(0);
                0
            }
            _ => DefWindowProcW(hwnd, msg, wparam, lparam),
        }
    }

    pub fn spawn(proxy: EventLoopProxy<UserEvent>, state: Arc<AppState>) {
        let _ = TRAY_CTX.set(TrayCtx { proxy, state });
        std::thread::spawn(|| unsafe {
            let hinst = GetModuleHandleW(std::ptr::null());
            let class_name = wide("NodeDeckTrayWindowClass");
            let tb_name = wide("TaskbarCreated");
            TASKBAR_CREATED_MSG.store(RegisterWindowMessageW(tb_name.as_ptr()), Ordering::Relaxed);

            let mut wc: WNDCLASSW = std::mem::zeroed();
            wc.lpfnWndProc = Some(tray_wndproc);
            wc.hInstance = hinst;
            wc.lpszClassName = class_name.as_ptr();
            RegisterClassW(&wc);

            let title = wide("NodeDeckTray");
            let hwnd = CreateWindowExW(
                0,
                class_name.as_ptr(),
                title.as_ptr(),
                WS_OVERLAPPEDWINDOW,
                0,
                0,
                0,
                0,
                std::ptr::null_mut(),
                std::ptr::null_mut(),
                hinst,
                std::ptr::null(),
            );
            if hwnd.is_null() {
                return;
            }
            TRAY_HWND.store(hwnd as isize, Ordering::SeqCst);
            add_tray_icon(hwnd);

            let mut msg: MSG = std::mem::zeroed();
            while GetMessageW(&mut msg, std::ptr::null_mut(), 0, 0) > 0 {
                TranslateMessage(&msg);
                DispatchMessageW(&msg);
            }
            remove_tray_icon(hwnd);
            TRAY_HWND.store(0, Ordering::SeqCst);
        });
    }

    pub fn shutdown() {
        let raw = TRAY_HWND.swap(0, Ordering::SeqCst);
        if raw != 0 {
            unsafe {
                PostMessageW(raw as HWND, WM_CLOSE, 0, 0);
            }
        }
    }
}

#[cfg(target_os = "windows")]
fn run_windows_webview(url: &str, state: &Arc<AppState>, start_silent: bool) {
    use tao::dpi::LogicalSize;
    use tao::event::{Event, WindowEvent};
    use tao::event_loop::{ControlFlow, EventLoopBuilder};
    use tao::platform::windows::WindowExtWindows;
    use tao::window::{Theme, WindowBuilder};
    use wry::{WebViewBuilder, WebViewBuilderExtWindows};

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

    let event_loop = EventLoopBuilder::<UserEvent>::with_user_event().build();
    let proxy = event_loop.create_proxy();

    let show_proxy = proxy.clone();
    let quit_proxy = proxy.clone();
    state.set_window_callbacks(
        Box::new(move || {
            let _ = show_proxy.send_event(UserEvent::ShowWindow);
        }),
        Box::new(move || {
            let _ = quit_proxy.send_event(UserEvent::QuitApp);
        }),
    );

    win_tray::spawn(proxy, Arc::clone(state));

    let window = WindowBuilder::new()
        .with_title("NodeDeck")
        .with_theme(win_theme)
        .with_visible(!start_silent)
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
    let url_for_closure = url.to_string();
    let create_webview = move |ctx: &mut wry::WebContext, win: &tao::window::Window| -> Result<wry::WebView, wry::Error> {
        WebViewBuilder::with_web_context(ctx)
            .with_additional_browser_args("--disable-gpu --disable-gpu-compositing --autoplay-policy=no-user-gesture-required")
            .with_background_color(bg_rgba)
            .with_url(&url_for_closure)
            .build(win)
    };

    let mut webview: Option<wry::WebView> = if start_silent {
        None
    } else {
        match create_webview(&mut web_ctx, &window) {
            Ok(wv) => Some(wv),
            Err(err) => {
                win_tray::shutdown();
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
        }
    };

    let state_ref = Arc::clone(state);
    event_loop.run(move |event, _, control_flow| {
        *control_flow = ControlFlow::Wait;
        match event {
            Event::UserEvent(UserEvent::ShowWindow) => {
                if webview.is_none() {
                    if let Ok(wv) = create_webview(&mut web_ctx, &window) {
                        webview = Some(wv);
                    }
                }
                window.set_visible(true);
                window.set_minimized(false);
                window.set_focus();
                unsafe {
                    use windows_sys::Win32::UI::WindowsAndMessaging::{
                        SetForegroundWindow, ShowWindow, SW_RESTORE,
                    };
                    let hwnd = window.hwnd() as windows_sys::Win32::Foundation::HWND;
                    ShowWindow(hwnd, SW_RESTORE);
                    SetForegroundWindow(hwnd);
                }
            }
            Event::UserEvent(UserEvent::QuitApp) => {
                webview = None;
                win_tray::shutdown();
                state_ref.shutdown_all();
                *control_flow = ControlFlow::Exit;
            }
            Event::WindowEvent {
                event: WindowEvent::CloseRequested,
                ..
            } => {
                if state_ref.settings.lock().unwrap().silent_start {
                    state_ref.room_voice.stop();
                    webview = None;
                    window.set_visible(false);
                } else {
                    webview = None;
                    win_tray::shutdown();
                    state_ref.shutdown_all();
                    *control_flow = ControlFlow::Exit;
                }
            }
            _ => {}
        }
    });
}

#[cfg(test)]
mod legacy_webui_tests {
    use super::LEGACY_INDEX_HTML;

    #[test]
    fn embedded_ui_includes_first_launch_terms_and_oss_credits() {
        let html = LEGACY_INDEX_HTML;
        assert!(html.contains("openUserAgreementModal"), "must include user agreement modal");
        assert!(html.contains("2026-12-v1"), "must include current terms version");
        assert!(html.contains("Sunshine"), "must credit Sunshine");
        assert!(html.contains("Moonlight"), "must credit Moonlight");
        assert!(html.contains("EasyTier"), "must credit EasyTier");
        assert!(html.contains("GPL-3.0"), "must include GPL-3.0 license attribution");
        assert!(html.contains("LGPL-3.0"), "must include LGPL-3.0 license attribution for EasyTier");
        assert!(html.contains("renderCoopRoomsBody"), "must include cross-user co-op rooms UI");
        assert!(html.contains("/api/rooms/create"), "must wire room creation API");
        assert!(html.contains("/api/rooms/guest-join"), "must wire accountless guest room join API");
        assert!(html.contains("/api/collab/create"), "must wire collab invite creation API");
        assert!(html.contains("/api/collab/accept"), "must wire collab invite accept API");
        assert!(html.contains("/api/collab/end"), "must wire collab disconnect & revocation API");
        assert!(html.contains("/api/deeplink/pending"), "must poll incoming nodedeck:// deep links");
        assert!(html.contains("renderRemoteAssistBody"), "must separate remote assistance into its own view");
        assert!(html.contains("openStreamBusyModal") && html.contains("接管并连接"), "must include single-controller takeover confirmation modal");
        assert!(!html.contains("onclick=\"closeModal();launchStreamNow(${JSON.stringify("), "must never inject raw JSON.stringify double quotes inside HTML onclick attributes");
        assert!(!html.contains("onclick=\"coopCopy(${JSON.stringify("), "must never inject raw JSON.stringify double quotes inside coopCopy onclick attributes");
        assert!(html.contains("_pendingStreamTakeover"), "stream takeover modal must dispatch via quote-safe callback");
        assert!(html.contains("协作口令："), "must include friendly Chinese share invite copy");
        assert!(html.contains("requestCoopDelete"), "must require explicit confirmation before disbanding a room");
        assert!(!html.contains("backdrop-filter: blur"), "software WebView2 must not use backdrop-filter blur");
        assert!(!html.contains("openPairModal"), "obsolete SSH PIN pair modal must stay removed");
        assert!(!html.contains("SSH 免 PIN"), "confusing legacy SSH PIN entry must stay removed");
        assert!(html.contains("function runBtnAction("), "must provide universal button busy wrapper");
        assert!(html.contains("id=\"toastContainer\""), "must render toasts in top-layer container above modals");
        assert!(html.contains("function navigateView("), "must promote Rooms/Assist/Settings to sidebar inline views");
        assert!(!html.contains("showBanner('ok',"), "must not have reversed showBanner('ok', ...) calls");
        assert!(!html.contains("showBanner('err',"), "must not have reversed showBanner('err', ...) calls");
        assert!(!html.contains("零信任临时隔离保障"), "redundant security disclaimer banner must stay removed");
        assert!(!html.contains("安全隔离已启用"), "redundant security disclaimer banner must stay removed");
        assert!(!html.contains("48025 / 47989"), "raw port dumps must not appear in primary UI copy");
        assert!(!html.contains("selectedId"), "must not contain stale selectedId typo");
        assert!(!html.contains("activeFilter"), "must not contain stale activeFilter typo");
    }
}
