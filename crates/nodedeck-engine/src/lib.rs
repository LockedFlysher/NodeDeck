//! Unified Cross-Platform NodeDeck Engine (`nodedeck-engine`)
//!
//! Runs identically on macOS, Windows, and Linux as the headless local API & orchestration
//! daemon backing Flutter Desktop (`nodedeck-engine --headless`) or the legacy Windows/Linux
//! desktop shell (`nodedeck-win`).

pub mod app_state;
pub mod crypto;
pub mod ctl;
pub mod diagnostics;
pub mod display_privacy;
pub mod lan_discovery;
pub mod mounts;
pub mod peer_fs;
pub mod pty_terminal;
pub mod remote_mic;
pub mod server;
pub mod ssh_ops;
pub mod sunshine;
pub mod vscode_discovery;

pub use nodedeck_core::{host_access, room_voice, updater};

pub use app_state::AppState;

use anyhow::{Context, Result};
use std::io::Write;
use std::path::PathBuf;
use std::sync::Arc;
use std::time::Duration;

#[cfg(target_os = "macos")]
pub mod macos_native {
    extern "C" {
        pub fn nd_macos_runloop_run();
        pub fn nd_macos_runloop_stop();
        pub fn nd_macos_runloop_is_running() -> bool;
        pub fn nd_macos_check_screen_recording() -> bool;
        pub fn nd_macos_request_screen_recording() -> bool;
        pub fn nd_macos_check_accessibility() -> bool;
        pub fn nd_macos_request_accessibility();
        pub fn nd_macos_display_name(
            display_id: u32,
            out_buf: *mut std::ffi::c_char,
            buf_len: usize,
        ) -> i32;
    }
}

#[derive(Debug, Clone)]
pub struct EngineOptions {
    pub headless: bool,
    pub port: u16,
    pub state_dir: Option<PathBuf>,
    pub legacy_index_html: Option<&'static str>,
    pub cli_deeplink: Option<String>,
}

impl Default for EngineOptions {
    fn default() -> Self {
        Self {
            headless: true,
            port: 0,
            state_dir: None,
            legacy_index_html: None,
            cli_deeplink: None,
        }
    }
}

/// Spawns NodeDeck's unified background tasks (initial probe, GitHub update check,
/// 5s mesh + local-host status + display-privacy safety watchdog + stale session reaper,
/// 15s automatic host probe, and 10s control plane sync).
pub fn start_background_loops(state: &Arc<AppState>, rt_handle: &tokio::runtime::Handle) {
    // Non-fatal UDP LAN discovery beacon (48026) — runs even with zero cloud account!
    let lan_state = Arc::clone(state);
    rt_handle.spawn(async move {
        lan_discovery::spawn_lan_beacon_loop(lan_state);
    });

    let bg = Arc::clone(state);
    rt_handle.spawn(async move {
        let bg_init = Arc::clone(&bg);
        let _ = tokio::task::spawn_blocking(move || {
            bg_init.refresh_mesh_peers();
            bg_init.refresh_local_status_cache();
        })
        .await;
        let _ = bg.sync_account_now().await;

        // Silent initial host discovery on boot (non-blocking for UI startup)
        let init_probe = Arc::clone(&bg);
        tokio::spawn(async move {
            init_probe.probe_all_hosts().await;
        });

        // Silent GitHub Release update check (8s after startup, then every 4 hours)
        let upd_bg = Arc::clone(&bg);
        tokio::spawn(async move {
            tokio::time::sleep(Duration::from_secs(8)).await;
            loop {
                if upd_bg.is_shutting_down() {
                    break;
                }
                if let Ok(snap) = upd_bg.updater.check_latest(false).await {
                    upd_bg.emit_event(
                        "update_progress",
                        serde_json::to_value(&snap).unwrap_or_default(),
                    );
                }
                tokio::time::sleep(Duration::from_secs(4 * 3600)).await;
            }
        });

        // Best-effort auto-mount on boot for folders with `auto_mount = true` (non-blocking)
        #[cfg(not(any(target_os = "android", target_os = "ios")))]
        {
            let mnt_bg = Arc::clone(&bg);
            tokio::spawn(async move {
                tokio::time::sleep(Duration::from_secs(6)).await;
                if mnt_bg.is_shutting_down() {
                    return;
                }
                let state_dir = mnt_bg.state_dir.clone();
                let to_mount: Vec<mounts::FolderMountConfig> = tokio::task::spawn_blocking(move || {
                    let cfgs = mounts::load_mount_configs(&state_dir);
                    let statuses = mounts::build_mount_statuses(&cfgs);
                    cfgs.into_iter()
                        .zip(statuses.into_iter())
                        .filter(|(c, st)| c.auto_mount && !st.mounted)
                        .map(|(c, _)| c)
                        .collect()
                })
                .await
                .unwrap_or_default();
                for cfg in to_mount {
                    if mnt_bg.is_shutting_down() {
                        break;
                    }
                    let target_key = if !cfg.host_id.trim().is_empty() {
                        cfg.host_id.as_str()
                    } else {
                        cfg.host_alias.as_str()
                    };
                    if let Ok(target) = mnt_bg.resolved_ssh_target(target_key) {
                        let _ = tokio::task::spawn_blocking(move || {
                            mounts::mount_folder(
                                &cfg,
                                &target.host,
                                &target.user,
                                target.port,
                                &target.identity_file,
                            )
                        })
                        .await;
                    }
                }
                mnt_bg.emit_state_changed();
            });
        }

        let mut tick: u64 = 0;
        let mut stale_reaper = nodedeck_core::StaleSessionReaper::new();
        let mut prev_local_busy = false;
        loop {
            tokio::time::sleep(Duration::from_secs(5)).await;
            if bg.is_shutting_down() {
                break;
            }
            tick += 1;
            let bg_mesh = Arc::clone(&bg);
            let (local_busy, local_port) = tokio::task::spawn_blocking(move || {
                bg_mesh.refresh_mesh_peers();
                let lh_port = bg_mesh
                    .refresh_local_status_cache()
                    .map(|lh| lh.port)
                    .unwrap_or(47989);
                let port = if lh_port >= 1024 { lh_port } else { 47989 };
                #[cfg(target_os = "windows")]
                let busy = nodedeck_core::platform::windows::has_active_stream_session(port);
                #[cfg(target_os = "linux")]
                let busy = nodedeck_core::platform::linux::has_active_stream_session(port);
                #[cfg(target_os = "macos")]
                let busy = nodedeck_core::platform::macos::has_active_stream_session(port);
                #[cfg(not(any(target_os = "windows", target_os = "linux", target_os = "macos")))]
                let busy = false;
                display_privacy::watchdog_tick(&bg_mesh.state_dir, busy);
                (busy, port)
            })
            .await
            .unwrap_or((false, 47989));

            // Lock local screen when a remote stream cleanly transitions busy -> idle
            // and the user enabled `auto_lock_on_disconnect`.
            let clean_disconnect = prev_local_busy && !local_busy;
            prev_local_busy = local_busy;
            if clean_disconnect {
                let auto_lock = bg.settings.lock().unwrap().auto_lock_on_disconnect;
                if auto_lock {
                    let bg_lock = Arc::clone(&bg);
                    let _ = tokio::task::spawn_blocking(move || {
                        display_privacy::restore_all_on_exit(&bg_lock.state_dir);
                        let _ = diagnostics::lock_local_screen();
                    })
                    .await;
                    bg.emit_state_changed();
                }
            }

            if stale_reaper
                .tick(&bg.state_dir, local_port, None, local_busy)
                .await
            {
                let auto_lock = bg.settings.lock().unwrap().auto_lock_on_disconnect;
                let bg_reap = Arc::clone(&bg);
                let _ = tokio::task::spawn_blocking(move || {
                    display_privacy::restore_all_on_exit(&bg_reap.state_dir);
                    if auto_lock {
                        let _ = diagnostics::lock_local_screen();
                    }
                    bg_reap.refresh_local_status_cache();
                })
                .await;
                bg.emit_state_changed();
            }
            if bg.is_shutting_down() {
                break;
            }
            if tick % 3 == 0 {
                let probe_bg = Arc::clone(&bg);
                tokio::spawn(async move {
                    probe_bg.probe_all_hosts().await;
                });
            }
            if tick % 2 == 0 {
                let _ = bg.sync_account_now().await;
                bg.emit_state_changed();
            }
        }
    });
}

/// Runs the NodeDeck engine in headless mode:
/// - Starts Tokio multi-threaded runtime on worker threads.
/// - Binds `127.0.0.1:<opts.port>`, writes `ui-port.txt` + `ui-token.txt` (0600), and prints
///   `NODEDECK_PORT=<port>`, `NODEDECK_TOKEN=<token>`, and `NODEDECK_URL=http://127.0.0.1:<port>/`
///   to stdout (flushed immediately).
/// - On macOS, runs an accessory AppKit runloop (`NSApplicationActivationPolicyAccessory`) on the
///   main thread while Tokio handles HTTP/SSE/PeerFS/signals on background threads.
/// - Handles `SIGINT`/`SIGTERM` cleanly to invoke `AppState::shutdown_all()` and
///   `display_privacy::restore_all_on_exit()` before exiting.
pub fn run_headless(opts: EngineOptions) -> Result<()> {
    let rt = tokio::runtime::Builder::new_multi_thread()
        .enable_all()
        .build()
        .context("Failed to create Tokio runtime")?;

    let state = AppState::new_with_state_dir(opts.state_dir.clone())?;
    if let Some(ref dl) = opts.cli_deeplink {
        state.enqueue_deeplink(dl);
    }

    let (port, token) = rt.block_on(async {
        state.start_peer_file_server();
        let bound = server::start_http_api_with_options(
            Arc::clone(&state),
            opts.port,
            opts.legacy_index_html,
        )
        .await
        .context("Failed to bind NodeDeck UI API server")?;
        Ok::<(u16, String), anyhow::Error>(bound)
    })?;

    let url = format!("http://127.0.0.1:{port}/");
    let port_file = state.state_dir.join("ui-port.txt");
    let _ = std::fs::write(&port_file, port.to_string());

    {
        let mut stdout = std::io::stdout().lock();
        let _ = writeln!(stdout, "NODEDECK_PORT={port}");
        let _ = writeln!(stdout, "NODEDECK_TOKEN={token}");
        let _ = writeln!(stdout, "NODEDECK_URL={url}");
        let _ = stdout.flush();
    }

    // Run potentially blocking startup tasks on SEPARATE background threads AFTER the
    // UI HTTP/SSE server is already bound and announced to Flutter, so local Sunshine host
    // NEVER waits behind mesh daemon or Windows UAC elevation.
    {
        let bg_mesh = Arc::clone(&state);
        std::thread::spawn(move || {
            bg_mesh.ensure_mesh_daemon_running();
            bg_mesh.emit_state_changed();
        });
    }
    {
        let bg_host = Arc::clone(&state);
        std::thread::spawn(move || {
            display_privacy::cleanup_orphaned_virtual_output_on_boot(&bg_host.state_dir);
            if bg_host.settings.lock().unwrap().auto_start_host {
                if !bg_host.inspect_local_host().running {
                    let _ = bg_host.start_local_host(false);
                }
            }
            bg_host.emit_state_changed();
        });
    }

    start_background_loops(&state, rt.handle());

    let quit_notify = Arc::new(tokio::sync::Notify::new());
    {
        let qn = Arc::clone(&quit_notify);
        state.set_window_callbacks(
            Box::new(|| {}),
            Box::new(move || {
                qn.notify_one();
            }),
        );
    }

    #[cfg(target_os = "macos")]
    {
        let state_sig = Arc::clone(&state);
        let port_file_sig = port_file.clone();
        let qn = Arc::clone(&quit_notify);
        rt.spawn(async move {
            wait_for_shutdown_signal(qn).await;
            let st_clean = Arc::clone(&state_sig);
            let _ = tokio::task::spawn_blocking(move || {
                st_clean.shutdown_all();
                display_privacy::restore_all_on_exit(&st_clean.state_dir);
            })
            .await;
            let _ = std::fs::remove_file(&port_file_sig);
            unsafe {
                macos_native::nd_macos_runloop_stop();
            }
        });

        // Main thread runs accessory AppKit runloop so Cocoa APIs work reliably.
        unsafe {
            macos_native::nd_macos_runloop_run();
        }
        // Ensure cleanup ran even if runloop exited externally.
        if !state.is_shutting_down() {
            state.shutdown_all();
            display_privacy::restore_all_on_exit(&state.state_dir);
        }
        let _ = std::fs::remove_file(&port_file);
        drop(rt);
        Ok(())
    }

    #[cfg(not(target_os = "macos"))]
    {
        rt.block_on(async {
            wait_for_shutdown_signal(quit_notify).await;
        });
        state.shutdown_all();
        display_privacy::restore_all_on_exit(&state.state_dir);
        let _ = std::fs::remove_file(&port_file);
        drop(rt);
        Ok(())
    }
}

async fn wait_for_shutdown_signal(quit_notify: Arc<tokio::sync::Notify>) {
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
            _ = quit_notify.notified() => {}
        }
    }
    #[cfg(not(unix))]
    {
        tokio::select! {
            _ = tokio::signal::ctrl_c() => {}
            _ = quit_notify.notified() => {}
        }
    }
}
