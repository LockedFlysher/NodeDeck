//! Cross-platform real Privacy Screen & Isolated Virtual Display management
//! for Windows and Linux NodeDeck hosts (served over authenticated PeerFS :48025).
//!
//! - **Windows Privacy Screen (Zero-Driver)**:
//!   Spawns a fullscreen borderless click-through black overlay window covering the entire
//!   virtual desktop (`SM_XVIRTUALSCREEN..SM_CYVIRTUALSCREEN`) and applies
//!   `SetWindowDisplayAffinity(hwnd, WDA_EXCLUDEFROMCAPTURE)` (`0x00000011`, Win10 2004+ / Win11).
//!   Physical monitors turn pitch black while Sunshine's DXGI Desktop Duplication omits the
//!   overlay layer and streams the real desktop at full speed. Registers `Ctrl+Alt+Shift+P`
//!   as a guaranteed local emergency escape hotkey.
//!
//! - **Windows Isolated Virtual Display**:
//!   Enumerates attached displays via `EnumDisplayDevicesW`, detects any installed Virtual
//!   Display Driver (SudoVDA, Virtual Display Driver / MTT, IddSampleDriver, Parsec VDD,
//!   GameViewer Virtual Display Adapter, Indirect Display), and switches Sunshine's `output_name`
//!   in `host.conf` to target that display exclusively.
//!
//! - **Linux Privacy Screen & Isolated Virtual Display**:
//!   1. Detects if NodeDeck's isolated `:99` Xorg/Xvfb virtual desktop is already active
//!      (`isolated_virtual_display`, physical monitors never show the remote session).
//!   2. Otherwise controls physical hardware backlight (`brightnessctl` / `/sys/class/backlight/*`)
//!      and external monitor DDC/CI (`ddcutil setvcp 10 0`), saving & restoring original values.
//!      Intentionally avoids `xrandr --brightness 0` because multiplying CRTC gamma by 0 also
//!      turns X11 `x11grab` streams pitch black.

use serde::{Deserialize, Serialize};
use std::path::Path;
#[cfg(any(target_os = "windows", target_os = "linux"))]
use std::sync::{Mutex, OnceLock};

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct HostDisplayInfo {
    pub id: String,
    pub name: String,
    pub width: i32,
    pub height: i32,
    pub is_virtual: bool,
    pub is_primary: bool,
    pub is_builtin: bool,
    pub supports_backlight: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DisplayPrivacyStatus {
    pub ok: bool,
    pub os: String,
    pub privacy_active: bool,
    pub privacy_method: String,
    pub virtual_display_active: bool,
    pub virtual_display_supported: bool,
    pub virtual_display_id: String,
    pub virtual_display_name: String,
    pub displays: Vec<HostDisplayInfo>,
    pub message: String,
}

#[cfg(any(target_os = "windows", target_os = "linux"))]
#[derive(Default)]
struct RuntimeState {
    privacy_active: bool,
    privacy_method: String,
    virtual_display_pinned: bool,
    watchdog_saw_stream: bool,
    watchdog_idle_ticks: u32,
    #[cfg(target_os = "linux")]
    saved_sysfs_backlight: Vec<(String, String)>,
    #[cfg(target_os = "linux")]
    saved_brightnessctl: bool,
    #[cfg(target_os = "linux")]
    saved_ddc_vcp10: Option<u32>,
}

#[cfg(any(target_os = "windows", target_os = "linux"))]
fn state() -> &'static Mutex<RuntimeState> {
    static STATE: OnceLock<Mutex<RuntimeState>> = OnceLock::new();
    STATE.get_or_init(|| Mutex::new(RuntimeState::default()))
}

#[cfg(any(target_os = "windows", target_os = "linux"))]
fn update_host_conf_output_name(state_dir: &Path, output_name: Option<&str>) -> std::io::Result<()> {
    let conf_path = state_dir.join("host.conf");
    let existing = std::fs::read_to_string(&conf_path).unwrap_or_default();
    let mut lines: Vec<String> = existing
        .lines()
        .filter(|l| !l.trim_start().starts_with("output_name"))
        .map(|s| s.to_string())
        .collect();
    while lines.last().map(|l| l.trim().is_empty()).unwrap_or(false) {
        lines.pop();
    }
    if let Some(name) = output_name.map(|s| s.trim()).filter(|s| !s.is_empty()) {
        lines.push(format!("output_name = {name}"));
    }
    if let Some(parent) = conf_path.parent() {
        let _ = std::fs::create_dir_all(parent);
    }
    let out = if lines.is_empty() {
        String::new()
    } else {
        format!("{}\n", lines.join("\n"))
    };
    std::fs::write(&conf_path, out)
}

#[cfg(target_os = "windows")]
fn read_configured_output_name(state_dir: &Path) -> Option<String> {
    let conf_path = state_dir.join("host.conf");
    let raw = std::fs::read_to_string(conf_path).ok()?;
    for line in raw.lines() {
        let trimmed = line.trim();
        if let Some(rest) = trimmed.strip_prefix("output_name") {
            if let Some((_, val)) = rest.split_once('=') {
                let v = val.trim();
                if !v.is_empty() {
                    return Some(v.to_string());
                }
            }
        }
    }
    None
}

#[cfg(any(target_os = "windows", target_os = "linux"))]
fn restart_sunshine_host(state_dir: &Path) {
    #[cfg(target_os = "windows")]
    {
        if nodedeck_core::platform::windows::start_local_sunshine(state_dir, true) {
            let _ = nodedeck_core::platform::windows::wait_until_listening(
                47989,
                std::time::Duration::from_secs(6),
            );
        }
    }
    #[cfg(target_os = "linux")]
    {
        let _ = state_dir;
        let _ = nodedeck_core::platform::linux::reload_user_sunshine(true);
    }
    #[cfg(not(any(target_os = "windows", target_os = "linux")))]
    {
        let _ = state_dir;
    }
}

// =============================================================================
// Windows Implementation: WDA_EXCLUDEFROMCAPTURE + EnumDisplayDevicesW
// =============================================================================

#[cfg(target_os = "windows")]
mod win_impl {
    use super::*;
    use std::ffi::c_void;
    use std::sync::atomic::{AtomicIsize, Ordering};
    use std::sync::mpsc;

    type HWND = isize;
    type HINSTANCE = isize;
    type HBRUSH = isize;
    type HCURSOR = isize;
    type HICON = isize;
    type HMENU = isize;
    type HDC = isize;
    type WPARAM = usize;
    type LPARAM = isize;
    type LRESULT = isize;
    type BOOL = i32;
    type UINT = u32;
    type DWORD = u32;
    type WORD = u16;
    type LONG = i32;
    type ATOM = u16;

    const WS_POPUP: DWORD = 0x8000_0000;
    const WS_VISIBLE: DWORD = 0x1000_0000;
    const WS_EX_TOPMOST: DWORD = 0x0000_0008;
    const WS_EX_TRANSPARENT: DWORD = 0x0000_0020;
    const WS_EX_TOOLWINDOW: DWORD = 0x0000_0080;
    const WS_EX_LAYERED: DWORD = 0x0008_0000;
    const WS_EX_NOACTIVATE: DWORD = 0x0800_0000;
    const LWA_ALPHA: DWORD = 0x0000_0002;
    const WDA_EXCLUDEFROMCAPTURE: DWORD = 0x0000_0011;

    const SM_XVIRTUALSCREEN: i32 = 76;
    const SM_YVIRTUALSCREEN: i32 = 77;
    const SM_CXVIRTUALSCREEN: i32 = 78;
    const SM_CYVIRTUALSCREEN: i32 = 79;

    const WM_DESTROY: UINT = 0x0002;
    const WM_PAINT: UINT = 0x000F;
    const WM_CLOSE: UINT = 0x0010;
    const WM_HOTKEY: UINT = 0x0312;
    const WM_DISPLAYCHANGE: UINT = 0x007E;

    const MOD_ALT: UINT = 0x0001;
    const MOD_CONTROL: UINT = 0x0002;
    const MOD_SHIFT: UINT = 0x0004;
    const VK_P: UINT = 0x50;
    const HOTKEY_ID_EXIT: i32 = 0x4E44;

    const BLACK_BRUSH: i32 = 4;
    const TRANSPARENT_BK: i32 = 1;
    const DT_CENTER: UINT = 0x0001;
    const DT_VCENTER: UINT = 0x0004;
    const DT_SINGLELINE: UINT = 0x0020;

    const HWND_TOPMOST: HWND = -1;
    const SWP_NOACTIVATE: UINT = 0x0010;
    const SWP_SHOWWINDOW: UINT = 0x0040;

    const DISPLAY_DEVICE_ATTACHED_TO_DESKTOP: DWORD = 0x0000_0001;
    const DISPLAY_DEVICE_PRIMARY_DEVICE: DWORD = 0x0000_0004;
    const ENUM_CURRENT_SETTINGS: DWORD = 0xFFFF_FFFF;

    #[repr(C)]
    struct WNDCLASSEXW {
        cb_size: UINT,
        style: UINT,
        lpfn_wnd_proc: Option<unsafe extern "system" fn(HWND, UINT, WPARAM, LPARAM) -> LRESULT>,
        cb_cls_extra: i32,
        cb_wnd_extra: i32,
        h_instance: HINSTANCE,
        h_icon: HICON,
        h_cursor: HCURSOR,
        hbr_background: HBRUSH,
        lpsz_menu_name: *const u16,
        lpsz_class_name: *const u16,
        h_icon_sm: HICON,
    }

    #[repr(C)]
    #[derive(Clone, Copy)]
    struct RECT {
        left: LONG,
        top: LONG,
        right: LONG,
        bottom: LONG,
    }

    #[repr(C)]
    struct PAINTSTRUCT {
        hdc: HDC,
        f_erase: BOOL,
        rc_paint: RECT,
        f_restore: BOOL,
        f_inc_update: BOOL,
        rgb_reserved: [u8; 32],
    }

    #[repr(C)]
    struct POINT {
        x: LONG,
        y: LONG,
    }

    #[repr(C)]
    struct MSG {
        hwnd: HWND,
        message: UINT,
        w_param: WPARAM,
        l_param: LPARAM,
        time: DWORD,
        pt: POINT,
    }

    #[repr(C)]
    struct DISPLAY_DEVICEW {
        cb: DWORD,
        device_name: [u16; 32],
        device_string: [u16; 128],
        state_flags: DWORD,
        device_id: [u16; 128],
        device_key: [u16; 128],
    }

    #[repr(C)]
    struct DEVMODEW {
        dm_device_name: [u16; 32],
        dm_spec_version: WORD,
        dm_driver_version: WORD,
        dm_size: WORD,
        dm_driver_extra: WORD,
        dm_fields: DWORD,
        dm_position_x: LONG,
        dm_position_y: LONG,
        dm_display_orientation: DWORD,
        dm_display_fixed_output: DWORD,
        dm_color: i16,
        dm_duplex: i16,
        dm_y_resolution: i16,
        dm_tt_option: i16,
        dm_collate: i16,
        dm_form_name: [u16; 32],
        dm_log_pixels: WORD,
        dm_bits_per_pel: DWORD,
        dm_pels_width: DWORD,
        dm_pels_height: DWORD,
        dm_display_flags: DWORD,
        dm_display_frequency: DWORD,
        dm_icm_method: DWORD,
        dm_icm_intent: DWORD,
        dm_media_type: DWORD,
        dm_dither_type: DWORD,
        dm_reserved1: DWORD,
        dm_reserved2: DWORD,
        dm_panning_width: DWORD,
        dm_panning_height: DWORD,
    }

    #[link(name = "user32")]
    extern "system" {
        fn RegisterClassExW(lpwcx: *const WNDCLASSEXW) -> ATOM;
        fn CreateWindowExW(
            dw_ex_style: DWORD,
            lp_class_name: *const u16,
            lp_window_name: *const u16,
            dw_style: DWORD,
            x: i32,
            y: i32,
            n_width: i32,
            n_height: i32,
            h_wnd_parent: HWND,
            h_menu: HMENU,
            h_instance: HINSTANCE,
            lp_param: *mut c_void,
        ) -> HWND;
        fn DefWindowProcW(hwnd: HWND, msg: UINT, w_param: WPARAM, l_param: LPARAM) -> LRESULT;
        fn GetMessageW(lp_msg: *mut MSG, hwnd: HWND, min: UINT, max: UINT) -> BOOL;
        fn TranslateMessage(lp_msg: *const MSG) -> BOOL;
        fn DispatchMessageW(lp_msg: *const MSG) -> LRESULT;
        fn PostMessageW(hwnd: HWND, msg: UINT, w_param: WPARAM, l_param: LPARAM) -> BOOL;
        fn PostQuitMessage(exit_code: i32);
        fn DestroyWindow(hwnd: HWND) -> BOOL;
        fn GetSystemMetrics(index: i32) -> i32;
        fn SetLayeredWindowAttributes(hwnd: HWND, cr_key: DWORD, b_alpha: u8, dw_flags: DWORD) -> BOOL;
        fn SetWindowDisplayAffinity(hwnd: HWND, dw_affinity: DWORD) -> BOOL;
        fn SetWindowPos(hwnd: HWND, after: HWND, x: i32, y: i32, cx: i32, cy: i32, flags: UINT) -> BOOL;
        fn RegisterHotKey(hwnd: HWND, id: i32, fs_modifiers: UINT, vk: UINT) -> BOOL;
        fn UnregisterHotKey(hwnd: HWND, id: i32) -> BOOL;
        fn BeginPaint(hwnd: HWND, lp_paint: *mut PAINTSTRUCT) -> HDC;
        fn EndPaint(hwnd: HWND, lp_paint: *const PAINTSTRUCT) -> BOOL;
        fn GetClientRect(hwnd: HWND, lp_rect: *mut RECT) -> BOOL;
        fn DrawTextW(hdc: HDC, lpch_text: *const u16, cch_text: i32, lprc: *mut RECT, format: UINT) -> i32;
        fn EnumDisplayDevicesW(lp_device: *const u16, i_dev_num: DWORD, lp_display_device: *mut DISPLAY_DEVICEW, dw_flags: DWORD) -> BOOL;
        fn EnumDisplaySettingsW(lpsz_device_name: *const u16, i_mode_num: DWORD, lp_dev_mode: *mut DEVMODEW) -> BOOL;
    }

    #[link(name = "gdi32")]
    extern "system" {
        fn GetStockObject(i: i32) -> HBRUSH;
        fn SetTextColor(hdc: HDC, color: DWORD) -> DWORD;
        fn SetBkMode(hdc: HDC, mode: i32) -> i32;
    }

    #[link(name = "kernel32")]
    extern "system" {
        fn GetModuleHandleW(lp_module_name: *const u16) -> HINSTANCE;
    }

    static ACTIVE_HWND: AtomicIsize = AtomicIsize::new(0);

    fn to_wide(s: &str) -> Vec<u16> {
        s.encode_utf16().chain(std::iter::once(0)).collect()
    }

    fn from_wide(buf: &[u16]) -> String {
        let len = buf.iter().position(|&c| c == 0).unwrap_or(buf.len());
        String::from_utf16_lossy(&buf[..len])
    }

    unsafe extern "system" fn privacy_wnd_proc(
        hwnd: HWND,
        msg: UINT,
        w_param: WPARAM,
        l_param: LPARAM,
    ) -> LRESULT {
        match msg {
            WM_PAINT => {
                let mut ps: PAINTSTRUCT = std::mem::zeroed();
                let hdc = BeginPaint(hwnd, &mut ps);
                let mut rc: RECT = std::mem::zeroed();
                GetClientRect(hwnd, &mut rc);
                SetBkMode(hdc, TRANSPARENT_BK);
                // Very subtle dark-gray notice so local user knows why the monitor is dark + exit shortcut
                SetTextColor(hdc, 0x003A_3A3A);
                let label = to_wide("NodeDeck Privacy Screen Active  |  Press Ctrl+Alt+Shift+P to Exit");
                DrawTextW(hdc, label.as_ptr(), -1, &mut rc, DT_CENTER | DT_VCENTER | DT_SINGLELINE);
                EndPaint(hwnd, &ps);
                0
            }
            WM_DISPLAYCHANGE => {
                let x = GetSystemMetrics(SM_XVIRTUALSCREEN);
                let y = GetSystemMetrics(SM_YVIRTUALSCREEN);
                let w = GetSystemMetrics(SM_CXVIRTUALSCREEN);
                let h = GetSystemMetrics(SM_CYVIRTUALSCREEN);
                SetWindowPos(hwnd, HWND_TOPMOST, x, y, w, h, SWP_NOACTIVATE | SWP_SHOWWINDOW);
                0
            }
            WM_HOTKEY => {
                if w_param as i32 == HOTKEY_ID_EXIT {
                    DestroyWindow(hwnd);
                }
                0
            }
            WM_CLOSE => {
                DestroyWindow(hwnd);
                0
            }
            WM_DESTROY => {
                UnregisterHotKey(hwnd, HOTKEY_ID_EXIT);
                ACTIVE_HWND.store(0, Ordering::SeqCst);
                if let Ok(mut g) = state().lock() {
                    g.privacy_active = false;
                    g.privacy_method.clear();
                }
                PostQuitMessage(0);
                0
            }
            _ => DefWindowProcW(hwnd, msg, w_param, l_param),
        }
    }

    pub fn is_overlay_active() -> bool {
        ACTIVE_HWND.load(Ordering::SeqCst) != 0
    }

    pub fn set_privacy_overlay(enabled: bool) -> Result<(), String> {
        let existing = ACTIVE_HWND.load(Ordering::SeqCst);
        if !enabled {
            if existing != 0 {
                unsafe {
                    PostMessageW(existing, WM_CLOSE, 0, 0);
                }
                for _ in 0..20 {
                    if ACTIVE_HWND.load(Ordering::SeqCst) == 0 {
                        break;
                    }
                    std::thread::sleep(std::time::Duration::from_millis(25));
                }
            }
            if let Ok(mut g) = state().lock() {
                g.privacy_active = false;
                g.privacy_method = "none".to_string();
            }
            return Ok(());
        }

        if existing != 0 {
            if let Ok(mut g) = state().lock() {
                g.privacy_active = true;
                g.privacy_method = "wda_overlay".to_string();
            }
            return Ok(());
        }

        let (tx, rx) = mpsc::channel::<Result<(), String>>();
        std::thread::spawn(move || unsafe {
            let hinst = GetModuleHandleW(std::ptr::null());
            let class_name = to_wide("NodeDeckPrivacyOverlayWnd");
            let title = to_wide("NodeDeck Privacy Screen");

            let wc = WNDCLASSEXW {
                cb_size: std::mem::size_of::<WNDCLASSEXW>() as UINT,
                style: 0,
                lpfn_wnd_proc: Some(privacy_wnd_proc),
                cb_cls_extra: 0,
                cb_wnd_extra: 0,
                h_instance: hinst,
                h_icon: 0,
                h_cursor: 0,
                hbr_background: GetStockObject(BLACK_BRUSH),
                lpsz_menu_name: std::ptr::null(),
                lpsz_class_name: class_name.as_ptr(),
                h_icon_sm: 0,
            };
            let _ = RegisterClassExW(&wc);

            let x = GetSystemMetrics(SM_XVIRTUALSCREEN);
            let y = GetSystemMetrics(SM_YVIRTUALSCREEN);
            let w = GetSystemMetrics(SM_CXVIRTUALSCREEN).max(1920);
            let h = GetSystemMetrics(SM_CYVIRTUALSCREEN).max(1080);

            let ex_style = WS_EX_TOPMOST
                | WS_EX_TOOLWINDOW
                | WS_EX_LAYERED
                | WS_EX_TRANSPARENT
                | WS_EX_NOACTIVATE;

            let hwnd = CreateWindowExW(
                ex_style,
                class_name.as_ptr(),
                title.as_ptr(),
                WS_POPUP | WS_VISIBLE,
                x,
                y,
                w,
                h,
                0,
                0,
                hinst,
                std::ptr::null_mut(),
            );
            if hwnd == 0 {
                let _ = tx.send(Err("创建 Windows 隐私屏窗口失败".to_string()));
                return;
            }

            SetLayeredWindowAttributes(hwnd, 0, 255, LWA_ALPHA);

            // CRITICAL: Exclude this overlay from DXGI Desktop Duplication / WGC!
            // If unsupported (older than Windows 10 2004), abort immediately so the stream is never blacked out.
            if SetWindowDisplayAffinity(hwnd, WDA_EXCLUDEFROMCAPTURE) == 0 {
                DestroyWindow(hwnd);
                let _ = tx.send(Err(
                    "当前 Windows 版本不支持 WDA_EXCLUDEFROMCAPTURE（需 Windows 10 2004 及以上）"
                        .to_string(),
                ));
                return;
            }

            SetWindowPos(hwnd, HWND_TOPMOST, x, y, w, h, SWP_NOACTIVATE | SWP_SHOWWINDOW);
            let _ = RegisterHotKey(hwnd, HOTKEY_ID_EXIT, MOD_CONTROL | MOD_ALT | MOD_SHIFT, VK_P);

            ACTIVE_HWND.store(hwnd, Ordering::SeqCst);
            if let Ok(mut g) = state().lock() {
                g.privacy_active = true;
                g.privacy_method = "wda_overlay".to_string();
            }
            let _ = tx.send(Ok(()));

            let mut msg: MSG = std::mem::zeroed();
            while GetMessageW(&mut msg, 0, 0, 0) > 0 {
                TranslateMessage(&msg);
                DispatchMessageW(&msg);
            }
        });

        match rx.recv_timeout(std::time::Duration::from_secs(3)) {
            Ok(res) => res,
            Err(_) => Err("Windows 隐私屏启动超时".to_string()),
        }
    }

    pub fn is_virtual_adapter_name(adapter: &str) -> bool {
        let low = adapter.to_ascii_lowercase();
        low.contains("virtual")
            || low.contains("sudovda")
            || low.contains("iddsample")
            || low.contains("mtt")
            || low.contains("parsec")
            || low.contains("gameviewer")
            || low.contains("indirect display")
            || low.contains("amyuni")
            || low.contains("spacedesk")
            || low.contains("usbmmidd")
    }

    pub fn enumerate_displays() -> Vec<HostDisplayInfo> {
        let mut out = Vec::new();
        unsafe {
            let mut idx: DWORD = 0;
            loop {
                let mut dd: DISPLAY_DEVICEW = std::mem::zeroed();
                dd.cb = std::mem::size_of::<DISPLAY_DEVICEW>() as DWORD;
                if EnumDisplayDevicesW(std::ptr::null(), idx, &mut dd, 0) == 0 {
                    break;
                }
                idx += 1;
                if (dd.state_flags & DISPLAY_DEVICE_ATTACHED_TO_DESKTOP) == 0 {
                    continue;
                }
                let dev_name = from_wide(&dd.device_name);
                let adapter_str = from_wide(&dd.device_string);
                let is_primary = (dd.state_flags & DISPLAY_DEVICE_PRIMARY_DEVICE) != 0;

                // Try fetching monitor friendly name (child device 0)
                let mut mon: DISPLAY_DEVICEW = std::mem::zeroed();
                mon.cb = std::mem::size_of::<DISPLAY_DEVICEW>() as DWORD;
                let mon_name = if EnumDisplayDevicesW(dd.device_name.as_ptr(), 0, &mut mon, 0) != 0 {
                    let s = from_wide(&mon.device_string);
                    if s.is_empty() { adapter_str.clone() } else { format!("{s} ({adapter_str})") }
                } else {
                    adapter_str.clone()
                };

                let mut dm: DEVMODEW = std::mem::zeroed();
                dm.dm_size = std::mem::size_of::<DEVMODEW>() as WORD;
                let (w, h) = if EnumDisplaySettingsW(dd.device_name.as_ptr(), ENUM_CURRENT_SETTINGS, &mut dm) != 0 {
                    (dm.dm_pels_width as i32, dm.dm_pels_height as i32)
                } else {
                    (0, 0)
                };

                let is_virtual = is_virtual_adapter_name(&adapter_str) || is_virtual_adapter_name(&mon_name);
                out.push(HostDisplayInfo {
                    id: dev_name,
                    name: mon_name,
                    width: w,
                    height: h,
                    is_virtual,
                    is_primary,
                    is_builtin: false,
                    supports_backlight: false,
                });
            }
        }
        out
    }
}

// =============================================================================
// Linux Implementation: :99 Isolated Virtual Desktop + Hardware Backlight / DDC
// =============================================================================

#[cfg(target_os = "linux")]
mod linux_impl {
    use super::*;
    use std::process::Command;

    pub fn is_isolated_x99_active() -> bool {
        if std::path::Path::new("/tmp/.X11-unix/X99").exists() {
            if let Ok(out) = Command::new("systemctl")
                .args(["--user", "show", "-p", "Environment", "nodedeck-host.service"])
                .output()
            {
                let s = String::from_utf8_lossy(&out.stdout);
                if s.contains("DISPLAY=:99") {
                    return true;
                }
            }
            if let Ok(out) = Command::new("pgrep").args(["-af", "Xorg.*:99|Xvfb.*:99"]).output() {
                if out.status.success() && !out.stdout.is_empty() {
                    return true;
                }
            }
        }
        false
    }

    pub fn list_displays() -> Vec<HostDisplayInfo> {
        let mut out = Vec::new();
        if is_isolated_x99_active() {
            out.push(HostDisplayInfo {
                id: ":99".to_string(),
                name: "NodeDeck Isolated Virtual Display (:99)".to_string(),
                width: 1920,
                height: 1080,
                is_virtual: true,
                is_primary: true,
                is_builtin: false,
                supports_backlight: false,
            });
        }
        let has_backlight = std::fs::read_dir("/sys/class/backlight")
            .map(|mut rd| rd.next().is_some())
            .unwrap_or(false);
        if let Ok(xout) = Command::new("sh")
            .args(["-c", "DISPLAY=${DISPLAY:-:0} xrandr --query 2>/dev/null"])
            .output()
        {
            let txt = String::from_utf8_lossy(&xout.stdout);
            for line in txt.lines() {
                if !line.contains(" connected") {
                    continue;
                }
                let parts: Vec<&str> = line.split_whitespace().collect();
                if parts.is_empty() {
                    continue;
                }
                let id = parts[0].to_string();
                let is_primary = line.contains(" primary ");
                let mut w = 0;
                let mut h = 0;
                for tok in &parts[1..] {
                    if let Some((wh, _)) = tok.split_once('+') {
                        if let Some((ws, hs)) = wh.split_once('x') {
                            if let (Ok(wi), Ok(hi)) = (ws.parse::<i32>(), hs.parse::<i32>()) {
                                w = wi;
                                h = hi;
                                break;
                            }
                        }
                    }
                }
                let is_builtin = id.starts_with("eDP") || id.starts_with("LVDS");
                out.push(HostDisplayInfo {
                    id: id.clone(),
                    name: id,
                    width: w,
                    height: h,
                    is_virtual: false,
                    is_primary,
                    is_builtin,
                    supports_backlight: is_builtin && has_backlight,
                });
            }
        }
        out
    }

    pub fn set_privacy(enabled: bool) -> (bool, String, String) {
        if is_isolated_x99_active() {
            let msg = if enabled {
                "当前主机已运行在独立虚拟显示器 (:99)，物理显示器天然隔离"
            } else {
                "独立虚拟显示器 (:99) 持续保持物理隔离"
            };
            return (true, "isolated_virtual_display".to_string(), msg.to_string());
        }

        if !enabled {
            let (saved_sysfs, used_bctl, saved_ddc) = {
                let mut g = state().lock().unwrap();
                g.privacy_active = false;
                g.privacy_method = "none".to_string();
                let s = std::mem::take(&mut g.saved_sysfs_backlight);
                let b = g.saved_brightnessctl;
                g.saved_brightnessctl = false;
                let d = g.saved_ddc_vcp10.take();
                (s, b, d)
            };
            if used_bctl {
                let _ = Command::new("brightnessctl").arg("-r").output();
            }
            for (path, val) in saved_sysfs {
                let _ = std::fs::write(&path, val);
            }
            if let Some(prev) = saved_ddc {
                let _ = Command::new("ddcutil")
                    .args(["setvcp", "10", &prev.to_string()])
                    .output();
            }
            return (true, "none".to_string(), "隐私屏已关闭，显示器亮度已恢复".to_string());
        }

        let mut methods: Vec<&str> = Vec::new();

        // 1. Hardware laptop backlight via brightnessctl (preserves full-brightness X11/Wayland capture!)
        if let Ok(st) = Command::new("brightnessctl").arg("-s").output() {
            if st.status.success() {
                if let Ok(z) = Command::new("brightnessctl").args(["set", "0"]).output() {
                    if z.status.success() {
                        state().lock().unwrap().saved_brightnessctl = true;
                        methods.push("backlight");
                    }
                }
            }
        }

        // 2. Fallback: direct /sys/class/backlight/*/brightness write
        if methods.is_empty() {
            if let Ok(entries) = std::fs::read_dir("/sys/class/backlight") {
                let mut saved = Vec::new();
                for entry in entries.flatten() {
                    let bpath = entry.path().join("brightness");
                    if let Ok(cur) = std::fs::read_to_string(&bpath) {
                        if std::fs::write(&bpath, "0").is_ok() {
                            saved.push((bpath.to_string_lossy().to_string(), cur.trim().to_string()));
                        }
                    }
                }
                if !saved.is_empty() {
                    state().lock().unwrap().saved_sysfs_backlight = saved;
                    methods.push("backlight");
                }
            }
        }

        // 3. External monitor hardware luminance via ddcutil (VCP 10 = Brightness)
        if let Ok(out) = Command::new("ddcutil").args(["getvcp", "10", "--brief"]).output() {
            if out.status.success() {
                let s = String::from_utf8_lossy(&out.stdout);
                // Format: "VCP 10 C 75 100"
                let cur_val = s
                    .split_whitespace()
                    .nth(3)
                    .and_then(|v| v.parse::<u32>().ok())
                    .unwrap_or(50);
                if let Ok(set_out) = Command::new("ddcutil").args(["setvcp", "10", "0"]).output() {
                    if set_out.status.success() {
                        state().lock().unwrap().saved_ddc_vcp10 = Some(cur_val.max(10));
                        methods.push("ddc_backlight");
                    }
                }
            }
        }

        if !methods.is_empty() {
            let method = methods.join("+");
            let mut g = state().lock().unwrap();
            g.privacy_active = true;
            g.privacy_method = method.clone();
            return (
                true,
                method,
                "隐私屏已开启（已调低物理显示器硬件背光，远程串流画质不受影响）".to_string(),
            );
        }

        (
            false,
            "none".to_string(),
            "当前 Linux 物理显示器未检测到可控硬件背光（brightnessctl/ddcutil）；建议在主机配置中启用「独立虚拟显示器 (:99)」实现物理彻底隔离。".to_string(),
        )
    }
}

// =============================================================================
// Unified Public API
// =============================================================================

pub fn current_status(state_dir: &Path, ok: bool, message: &str) -> DisplayPrivacyStatus {
    #[cfg(target_os = "windows")]
    {
        let displays = win_impl::enumerate_displays();
        let configured = read_configured_output_name(state_dir);
        let virtual_disp = displays.iter().find(|d| d.is_virtual);
        let virtual_active = match (&configured, virtual_disp) {
            (Some(cfg), Some(vd)) => cfg.eq_ignore_ascii_case(&vd.id),
            _ => false,
        };
        let privacy_active = win_impl::is_overlay_active();
        let mut g = state().lock().unwrap();
        g.privacy_active = privacy_active;
        return DisplayPrivacyStatus {
            ok,
            os: "windows".to_string(),
            privacy_active,
            privacy_method: if privacy_active { "wda_overlay".to_string() } else { "none".to_string() },
            virtual_display_active: virtual_active,
            virtual_display_supported: virtual_disp.is_some(),
            virtual_display_id: virtual_disp.map(|d| d.id.clone()).unwrap_or_default(),
            virtual_display_name: virtual_disp.map(|d| d.name.clone()).unwrap_or_default(),
            displays,
            message: message.to_string(),
        };
    }

    #[cfg(target_os = "linux")]
    {
        let _ = state_dir;
        let displays = linux_impl::list_displays();
        let x99 = linux_impl::is_isolated_x99_active();
        let g = state().lock().unwrap();
        return DisplayPrivacyStatus {
            ok,
            os: "linux".to_string(),
            privacy_active: g.privacy_active || x99,
            privacy_method: if x99 {
                "isolated_virtual_display".to_string()
            } else if g.privacy_active {
                g.privacy_method.clone()
            } else {
                "none".to_string()
            },
            virtual_display_active: x99,
            virtual_display_supported: true,
            virtual_display_id: if x99 { ":99".to_string() } else { String::new() },
            virtual_display_name: if x99 {
                "NodeDeck Isolated Virtual Display (:99)".to_string()
            } else {
                String::new()
            },
            displays,
            message: message.to_string(),
        };
    }

    #[cfg(not(any(target_os = "windows", target_os = "linux")))]
    {
        let _ = state_dir;
        DisplayPrivacyStatus {
            ok,
            os: std::env::consts::OS.to_string(),
            privacy_active: false,
            privacy_method: "none".to_string(),
            virtual_display_active: false,
            virtual_display_supported: false,
            virtual_display_id: String::new(),
            virtual_display_name: String::new(),
            displays: Vec::new(),
            message: message.to_string(),
        }
    }
}

pub fn set_privacy_screen(state_dir: &Path, enabled: bool) -> DisplayPrivacyStatus {
    #[cfg(target_os = "windows")]
    {
        return match win_impl::set_privacy_overlay(enabled) {
            Ok(()) => {
                let msg = if enabled {
                    "隐私屏已开启（WDA_EXCLUDEFROMCAPTURE 物理黑屏，远程画面正常，按 Ctrl+Alt+Shift+P 可本地退出）"
                } else {
                    "隐私屏已关闭，物理显示器已恢复"
                };
                current_status(state_dir, true, msg)
            }
            Err(e) => current_status(state_dir, false, &e),
        };
    }

    #[cfg(target_os = "linux")]
    {
        let (ok, _method, msg) = linux_impl::set_privacy(enabled);
        return current_status(state_dir, ok, &msg);
    }

    #[cfg(not(any(target_os = "windows", target_os = "linux")))]
    {
        let _ = enabled;
        current_status(state_dir, false, "Unsupported OS")
    }
}

pub fn set_virtual_display(state_dir: &Path, enabled: bool) -> DisplayPrivacyStatus {
    #[cfg(target_os = "windows")]
    {
        if !enabled {
            if let Ok(mut g) = state().lock() {
                g.virtual_display_pinned = false;
            }
            let _ = update_host_conf_output_name(state_dir, None);
            restart_sunshine_host(state_dir);
            return current_status(state_dir, true, "已切回默认主显示器");
        }
        let displays = win_impl::enumerate_displays();
        let Some(vd) = displays.iter().find(|d| d.is_virtual) else {
            return current_status(
                state_dir,
                false,
                "未检测到 Windows 虚拟显示驱动（支持 SudoVDA / Virtual-Display-Driver / Parsec VDD）；可直接开启零驱动隐私屏，或先安装开源虚拟显示驱动。",
            );
        };
        if let Err(e) = update_host_conf_output_name(state_dir, Some(&vd.id)) {
            return current_status(state_dir, false, &format!("写入 host.conf 失败: {e}"));
        }
        if let Ok(mut g) = state().lock() {
            g.virtual_display_pinned = true;
            g.watchdog_saw_stream = false;
            g.watchdog_idle_ticks = 0;
        }
        restart_sunshine_host(state_dir);
        return current_status(
            state_dir,
            true,
            &format!("已切换至独立虚拟显示器：{} ({})", vd.name, vd.id),
        );
    }

    #[cfg(target_os = "linux")]
    {
        let x99 = linux_impl::is_isolated_x99_active();
        if enabled {
            if x99 {
                return current_status(state_dir, true, "独立虚拟显示器 (:99) 已在运行中");
            }
            return current_status(
                state_dir,
                false,
                "请在该 Linux 主机的「主机配置」中将显示模式切换为「独立虚拟屏 (:99)」并应用。",
            );
        } else {
            let _ = update_host_conf_output_name(state_dir, None);
            return current_status(state_dir, true, "虚拟显示器设置已更新");
        }
    }

    #[cfg(not(any(target_os = "windows", target_os = "linux")))]
    {
        let _ = (state_dir, enabled);
        current_status(state_dir, false, "Unsupported OS")
    }
}

/// Host-side safety watchdog: if Privacy Screen or Virtual Display was enabled by a remote client
/// and that client crashes or disconnects abnormally, automatically restore physical displays
/// once Sunshine has no active streaming session for consecutive heartbeat ticks.
#[cfg_attr(not(any(target_os = "windows", target_os = "linux")), allow(dead_code))]
pub fn watchdog_tick(state_dir: &Path, has_active_stream: bool) {
    #[cfg(any(target_os = "windows", target_os = "linux"))]
    {
        let (should_restore_privacy, should_restore_vd) = {
            let mut g = state().lock().unwrap();
            let active = g.privacy_active || g.virtual_display_pinned;
            if !active {
                g.watchdog_saw_stream = false;
                g.watchdog_idle_ticks = 0;
                return;
            }
            if has_active_stream {
                g.watchdog_saw_stream = true;
                g.watchdog_idle_ticks = 0;
                return;
            }
            g.watchdog_idle_ticks = g.watchdog_idle_ticks.saturating_add(1);
            // Restore after 2 idle ticks (~16-24s) once a stream was seen, or after 5 ticks (~50s) if stream never attached.
            let threshold = if g.watchdog_saw_stream { 2 } else { 5 };
            if g.watchdog_idle_ticks >= threshold {
                let p = g.privacy_active;
                let v = g.virtual_display_pinned;
                g.watchdog_saw_stream = false;
                g.watchdog_idle_ticks = 0;
                (p, v)
            } else {
                (false, false)
            }
        };
        if should_restore_privacy {
            let _ = set_privacy_screen(state_dir, false);
        }
        if should_restore_vd {
            let _ = set_virtual_display(state_dir, false);
        }
    }
    #[cfg(not(any(target_os = "windows", target_os = "linux")))]
    {
        let _ = (state_dir, has_active_stream);
    }
}

/// Detects the primary local monitor's real pixel dimensions (aligned to 16, clamped to sane streaming range)
/// so `"native"` resolution reflects the real screen instead of a hardcoded 2560x1440 placeholder.
pub fn detect_primary_monitor_dims() -> (u32, u32) {
    #[cfg(target_os = "windows")]
    {
        let displays = win_impl::enumerate_displays();
        if let Some(d) = displays.iter().find(|x| x.is_primary && x.width > 0 && x.height > 0)
            .or_else(|| displays.iter().find(|x| x.width > 0 && x.height > 0))
        {
            let w = (d.width as u32).clamp(1280, 3840) & !15;
            let h = (d.height as u32).clamp(720, 2160) & !15;
            return (w.max(1280), h.max(720));
        }
        return (1920, 1080);
    }
    #[cfg(target_os = "linux")]
    {
        let displays = linux_impl::list_displays();
        if let Some(d) = displays.iter().find(|x| x.is_primary && x.width > 0 && x.height > 0)
            .or_else(|| displays.iter().find(|x| x.width > 0 && x.height > 0))
        {
            let w = (d.width as u32).clamp(1280, 3840) & !15;
            let h = (d.height as u32).clamp(720, 2160) & !15;
            return (w.max(1280), h.max(720));
        }
        return (1920, 1080);
    }
    #[cfg(not(any(target_os = "windows", target_os = "linux")))]
    {
        (1920, 1080)
    }
}

pub fn restore_all_on_exit(state_dir: &Path) {
    let _ = set_privacy_screen(state_dir, false);
    #[cfg(any(target_os = "windows", target_os = "linux"))]
    {
        let was_vd = state().lock().map(|g| g.virtual_display_pinned).unwrap_or(false);
        if was_vd {
            let _ = set_virtual_display(state_dir, false);
        }
    }
}
